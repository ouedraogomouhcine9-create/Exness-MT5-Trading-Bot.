//+------------------------------------------------------------------+
//| EA_AccountCoordination.mqh                                       |
//| v28 infrastructure: terminal-wide entry lock + setup persistence |
//| No order submission is performed by this module.                 |
//+------------------------------------------------------------------+
#ifndef V28_EA_ACCOUNT_COORDINATION_MQH
#define V28_EA_ACCOUNT_COORDINATION_MQH

enum V28_SetupDirection { V28_SETUP_NONE=0, V28_SETUP_BUY=1, V28_SETUP_SELL=-1 };
enum V28_SetupState
{
   V28_STATE_EMPTY=0, V28_STATE_WAITING_RETEST=1,
   V28_STATE_WAITING_M5=2, V28_STATE_SIGNAL_CONFIRMED=3,
   V28_STATE_CANCELLED=4, V28_STATE_EXPIRED=5,
   V28_STATE_POST_WICK=6
};
enum V28_EntryStatus
{
   V28_ENTRY_UNPROCESSED=0, V28_ENTRY_IN_PROGRESS=1,
   V28_ENTRY_EXECUTED=2, V28_ENTRY_REJECTED=3,
   V28_ENTRY_CANCELLED=4, V28_ENTRY_EXPIRED=5
};

struct V28_PersistedSetup
{
   string symbol;
   ulong setup_id;
   int direction;
   datetime created_at;
   datetime timer_start_time;
   datetime first_retest_at;
   datetime confirmation_time;
   datetime expires_at;
   datetime wick_time;
   double bos_level;
   double protected_level;
   double wick_extreme;
   double retest_zone_low;
   double retest_zone_high;
   int state;
   int retest_confirmation_mode;
   int entry_status;
   long revision;
};

// Terminal Global Variables coordinate instances in this MT5 terminal
// only. They do not coordinate separate terminals or separate VPSs.
string g_v28_lock_key="";
string g_v28_entry_block_key="";
double g_v28_lock_lease_value=0.0;
bool g_v28_lock_owned=false;

uint V28_SymbolHash(const string symbol)
{
   uint hash=2166136261;
   for(int i=0;i<StringLen(symbol);i++)
   {
      hash^=(uint)StringGetCharacter(symbol,i);
      hash*=16777619;
   }
   return hash;
}

string V28_SetupKey(const string symbol,const string field)
{
   return StringFormat("V28.%I64d.%u.%s",
      AccountInfoInteger(ACCOUNT_LOGIN),V28_SymbolHash(symbol),field);
}

bool V28_InitEntryLock(const ulong magic_number)
{
   const long login=AccountInfoInteger(ACCOUNT_LOGIN);
   if(login<=0 || magic_number==0) return false;

   g_v28_lock_key=StringFormat("V28.LOCK.%I64d.%I64u",login,magic_number);
   g_v28_entry_block_key=StringFormat("V28.BLOCK.%I64d.%I64u",login,magic_number);

   if(!GlobalVariableCheck(g_v28_entry_block_key))
   {
      ResetLastError();
      if(GlobalVariableSet(g_v28_entry_block_key,0.0)==0)
      {
         PrintFormat("V28 ENTRY BLOCK INIT FAILED | error=%d",GetLastError());
         return false;
      }
      GlobalVariableFlush();
   }

   if(!GlobalVariableCheck(g_v28_lock_key))
   {
      ResetLastError();
      if(GlobalVariableSet(g_v28_lock_key,0.0)==0)
      {
         PrintFormat("V28 LOCK INIT FAILED | error=%d",GetLastError());
         return false;
      }
      GlobalVariableFlush();
   }
   g_v28_lock_owned=false;
   g_v28_lock_lease_value=0.0;
   return true;
}

// A persistent terminal-wide circuit breaker. It remains set across
// EA instances and terminal restarts until an operator reconciles the
// account history and explicitly clears the corresponding MT5 Global Variable.
bool V28_SetGlobalEntryBlock(const string reason)
{
   if(g_v28_entry_block_key=="") return false;
   if(!GlobalVariableCheck(g_v28_entry_block_key) &&
      GlobalVariableSet(g_v28_entry_block_key,0.0)==0)
      return false;
   if(GlobalVariableGet(g_v28_entry_block_key)<=0.0)
   {
      if(GlobalVariableSet(g_v28_entry_block_key,
                           (double)MathMax(1,(int)TimeLocal()))==0)
         return false;
   }
   GlobalVariableFlush();
   Print("V28 GLOBAL ENTRY BLOCK SET: "+reason);
   return true;
}

bool V28_IsGlobalEntryBlocked()
{
   if(g_v28_entry_block_key=="" ||
      !GlobalVariableCheck(g_v28_entry_block_key))
      return true; // Missing gate state is not safe.
   return (GlobalVariableGet(g_v28_entry_block_key)>0.0);
}

// Atomic lease acquisition. False means no entry is permitted.
bool V28_TryAcquireEntryLock(const int lease_seconds)
{
   if(g_v28_lock_key=="" || lease_seconds<5 ||
      !GlobalVariableCheck(g_v28_lock_key) || g_v28_lock_owned)
      return false;

   const double now_value=(double)TimeLocal();
   const double current=GlobalVariableGet(g_v28_lock_key);
   if(current>now_value) return false;

   const double nonce=(double)(GetMicrosecondCount()%999983)/1000000.0;
   const double new_lease=now_value+(double)lease_seconds+nonce;

   ResetLastError();
   if(!GlobalVariableSetOnCondition(g_v28_lock_key,new_lease,current))
      return false;

   g_v28_lock_lease_value=new_lease;
   g_v28_lock_owned=true;
   GlobalVariableFlush();
   return true;
}

// Renew the lease while the caller is still inside the critical section.
// The caller must renew before expiry; a lost or expired lease blocks entry.
bool V28_RenewEntryLock(const int lease_seconds)
{
   if(!g_v28_lock_owned || g_v28_lock_key=="" || lease_seconds<5 ||
      !GlobalVariableCheck(g_v28_lock_key))
      return false;

   const double now_value=(double)TimeLocal();
   const double current=GlobalVariableGet(g_v28_lock_key);
   if(current!=g_v28_lock_lease_value || current<=now_value)
   {
      g_v28_lock_owned=false;
      g_v28_lock_lease_value=0.0;
      return false;
   }

   const double nonce=(double)(GetMicrosecondCount()%999983)/1000000.0;
   const double renewed_lease=now_value+(double)lease_seconds+nonce;
   if(!GlobalVariableSetOnCondition(g_v28_lock_key,renewed_lease,current))
   {
      g_v28_lock_owned=false;
      g_v28_lock_lease_value=0.0;
      return false;
   }

   g_v28_lock_lease_value=renewed_lease;
   GlobalVariableFlush();
   return true;
}

// A stale instance cannot release a newer instance's lease.
bool V28_ReleaseEntryLock()
{
   if(!g_v28_lock_owned || g_v28_lock_key=="") return false;

   const bool released=GlobalVariableSetOnCondition(
      g_v28_lock_key,0.0,g_v28_lock_lease_value);
   if(released) GlobalVariableFlush();

   g_v28_lock_owned=false;
   g_v28_lock_lease_value=0.0;
   return released;
}

bool V28_SaveSetup(const V28_PersistedSetup &setup)
{
   if(setup.symbol=="" || setup.setup_id==0 ||
      (double)setup.setup_id>9007199254740991.0 ||
      (setup.direction!=V28_SETUP_BUY && setup.direction!=V28_SETUP_SELL) ||
      setup.created_at<=0 || setup.timer_start_time<=0 ||
      setup.expires_at<=setup.timer_start_time ||
      setup.bos_level<=0.0 ||
      (setup.state!=V28_STATE_POST_WICK && setup.protected_level<=0.0) ||
      setup.retest_zone_low<=0.0 ||
      setup.retest_zone_high<setup.retest_zone_low ||
      setup.state<V28_STATE_EMPTY || setup.state>V28_STATE_POST_WICK ||
      setup.entry_status<V28_ENTRY_UNPROCESSED ||
      setup.entry_status>V28_ENTRY_EXPIRED)
      return false;

   const string base=V28_SetupKey(setup.symbol,"S");
   const string revision_key=base+".rev";
   // Use a sub-second revision token so two writes in the same second
   // cannot publish the same commit marker.
   const long next_revision=(long)TimeLocal()*1000000+
                            (long)(GetMicrosecondCount()%1000000);

   // Invalidate the old commit marker first. If the terminal stops
   // during this write sequence, the next load will fail closed.
   if(GlobalVariableSet(revision_key,0.0)==0) return false;

   if(GlobalVariableSet(base+".id",(double)setup.setup_id)==0) return false;
   if(GlobalVariableSet(base+".dir",(double)setup.direction)==0) return false;
   if(GlobalVariableSet(base+".created",(double)setup.created_at)==0) return false;
   if(GlobalVariableSet(base+".timer",(double)setup.timer_start_time)==0) return false;
   if(GlobalVariableSet(base+".retest",(double)setup.first_retest_at)==0) return false;
   if(GlobalVariableSet(base+".confirmed",(double)setup.confirmation_time)==0) return false;
   if(GlobalVariableSet(base+".expires",(double)setup.expires_at)==0) return false;
   if(GlobalVariableSet(base+".wicktime",(double)setup.wick_time)==0) return false;
   if(GlobalVariableSet(base+".bos",setup.bos_level)==0) return false;
   if(GlobalVariableSet(base+".level",setup.protected_level)==0) return false;
   if(GlobalVariableSet(base+".wick",setup.wick_extreme)==0) return false;
   if(GlobalVariableSet(base+".zonelow",setup.retest_zone_low)==0) return false;
   if(GlobalVariableSet(base+".zonehigh",setup.retest_zone_high)==0) return false;
   if(GlobalVariableSet(base+".state",(double)setup.state)==0) return false;
   if(GlobalVariableSet(base+".confirm",(double)setup.retest_confirmation_mode)==0) return false;
   if(GlobalVariableSet(base+".entry",(double)setup.entry_status)==0) return false;

   // Commit marker is made valid only after every field was written.
   if(GlobalVariableSet(revision_key,(double)next_revision)==0) return false;
   GlobalVariableFlush();
   return true;
}

bool V28_LoadSetup(const string symbol,V28_PersistedSetup &setup)
{
   if(symbol=="") return false;

   const string base=V28_SetupKey(symbol,"S");
   const string keys[17]=
   {
      base+".id",base+".dir",base+".created",base+".timer",
      base+".retest",base+".confirmed",base+".expires",base+".wicktime",
      base+".bos",base+".level",base+".wick",base+".zonelow",
      base+".zonehigh",base+".state",base+".confirm",base+".entry",base+".rev"
   };
   for(int i=0;i<ArraySize(keys);i++)
      if(!GlobalVariableCheck(keys[i])) return false;

   const double revision_before=GlobalVariableGet(base+".rev");
   if(revision_before<=0.0) return false;

   setup.symbol=symbol;
   setup.setup_id=(ulong)GlobalVariableGet(base+".id");
   setup.direction=(int)GlobalVariableGet(base+".dir");
   setup.created_at=(datetime)GlobalVariableGet(base+".created");
   setup.timer_start_time=(datetime)GlobalVariableGet(base+".timer");
   setup.first_retest_at=(datetime)GlobalVariableGet(base+".retest");
   setup.confirmation_time=(datetime)GlobalVariableGet(base+".confirmed");
   setup.expires_at=(datetime)GlobalVariableGet(base+".expires");
   setup.wick_time=(datetime)GlobalVariableGet(base+".wicktime");
   setup.bos_level=GlobalVariableGet(base+".bos");
   setup.protected_level=GlobalVariableGet(base+".level");
   setup.wick_extreme=GlobalVariableGet(base+".wick");
   setup.retest_zone_low=GlobalVariableGet(base+".zonelow");
   setup.retest_zone_high=GlobalVariableGet(base+".zonehigh");
   setup.state=(int)GlobalVariableGet(base+".state");
   setup.retest_confirmation_mode=(int)GlobalVariableGet(base+".confirm");
   setup.entry_status=(int)GlobalVariableGet(base+".entry");
   const double revision_after=GlobalVariableGet(base+".rev");
   setup.revision=(long)revision_after;

   // Reject a torn snapshot if another instance began/finished a write
   // while this record was being read.
   if(revision_after<=0.0 || revision_after!=revision_before)
      return false;

   if(setup.setup_id==0 || (double)setup.setup_id>9007199254740991.0 ||
      setup.revision<=0 ||
      (setup.direction!=V28_SETUP_BUY && setup.direction!=V28_SETUP_SELL) ||
      setup.created_at<=0 || setup.timer_start_time<=0 ||
      setup.expires_at<=setup.timer_start_time ||
      setup.bos_level<=0.0 ||
      (setup.state!=V28_STATE_POST_WICK && setup.protected_level<=0.0) ||
      setup.retest_zone_low<=0.0 ||
      setup.retest_zone_high<setup.retest_zone_low ||
      setup.state<V28_STATE_EMPTY || setup.state>V28_STATE_POST_WICK ||
      setup.entry_status<V28_ENTRY_UNPROCESSED ||
      setup.entry_status>V28_ENTRY_EXPIRED)
      return false;

   return true;
}

bool V28_UpdateSetupEntryStatus(const string symbol,const int new_status)
{
   if(symbol=="" || new_status<V28_ENTRY_UNPROCESSED ||
      new_status>V28_ENTRY_EXPIRED)
      return false;

   const string base=V28_SetupKey(symbol,"S");
   const string revision_key=base+".rev";
   if(!GlobalVariableCheck(revision_key) ||
      !GlobalVariableCheck(base+".id"))
      return false;

   // Fail closed if the terminal stops between the two writes.
   if(GlobalVariableSet(revision_key,0.0)==0) return false;
   if(GlobalVariableSet(base+".entry",(double)new_status)==0) return false;
   if(GlobalVariableSet(revision_key,(double)TimeLocal())==0) return false;
   GlobalVariableFlush();
   return true;
}

#endif // V28_EA_ACCOUNT_COORDINATION_MQH
