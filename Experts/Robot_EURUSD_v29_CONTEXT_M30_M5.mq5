#property strict
#property version "1.336"
#property description "v29 EURUSD autonomous M5 direct-break and liquidity-sweep engine; demo guard."

/*
SPECIFICATION CONTROL
Historical V28 rules are archival references only; they do not override the
current V29 specification below.
ACTIVE V29: H4/H1/M30 provide context only and never activate, delay, or veto
an M5 entry. M5 independently trades BUY/SELL using two paths: a confirmed
pivot close-break, or opposite-side liquidity sweep -> reclaim -> confirmed
HL/LH -> internal structure break. Default risk is 1.00% per trade, adjustable
from 0.01% to 20.00%; aggregate cap is automatic (risk x max positions) unless
manually configured. Lot sizing compounds with current ACCOUNT_EQUITY. V28 remains untouched.
*/
#define EA_MAGIC_NUMBER 2026120801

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
   datetime last_entry_signal_time;
   int entry_count;
   datetime pending_entry_signal_time;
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
   return StringFormat("V29.%I64d.%u.%s",
      AccountInfoInteger(ACCOUNT_LOGIN),V28_SymbolHash(symbol),field);
}

bool g_v29_persistence_corrupt=false;
string g_v29_persistence_reason="";
bool g_v29_reconciliation_resolved=false;
bool g_v29_unresolved_intent=false;
bool g_v29_reconciliation_deferred=false;

uint V29_TextChecksum(const string value)
{
   uint hash=2166136261;
   for(int i=0;i<StringLen(value);i++)
   {
      hash^=(uint)StringGetCharacter(value,i);
      hash*=16777619;
   }
   return hash;
}

string V29_StateFileName(const string kind,
                         const string symbol,
                         const string suffix)
{
   const long login=AccountInfoInteger(ACCOUNT_LOGIN);
   const string server=AccountInfoString(ACCOUNT_SERVER);
   if(login<=0 || server=="" || symbol=="" || kind=="")
      return "";
   return StringFormat("V29_%I64d_%u_%u_%I64u_%s_%s.dat",
      login,V28_SymbolHash(server),V28_SymbolHash(symbol),
      EA_MAGIC_NUMBER,kind,suffix);
}

// Returns 1 for a valid record, 0 when absent, and -1 when corrupt.
int V29_ReadAtomicRecord(const string file_name,string &body)
{
   body="";
   if(file_name=="") return -1;
   ResetLastError();
   const int handle=FileOpen(file_name,
      FILE_READ|FILE_TXT|FILE_ANSI|FILE_SHARE_READ|FILE_SHARE_WRITE);
   if(handle==INVALID_HANDLE)
   {
      if(FileIsExist(file_name))
      {
         g_v29_persistence_corrupt=true;
         g_v29_persistence_reason="Persistent state file exists but cannot be opened: "+file_name;
         return -1;
      }
      return 0;
   }

   const ulong size=FileSize(handle);
   if(size<10 || size>16384)
   {
      FileClose(handle);
      g_v29_persistence_corrupt=true;
      g_v29_persistence_reason="Persistent state file has an invalid size: "+file_name;
      return -1;
   }
   const string record=FileReadString(handle,(int)size);
   FileClose(handle);

   const int p1=StringFind(record,"|");
   const int p2=(p1>=0 ? StringFind(record,"|",p1+1) : -1);
   const int p3=(p2>=0 ? StringFind(record,"|",p2+1) : -1);
   if(p1<0 || p2<0 || p3<0 ||
      StringSubstr(record,0,p1)!="V29S" ||
      StringSubstr(record,p1+1,p2-p1-1)!="1")
   {
      g_v29_persistence_corrupt=true;
      g_v29_persistence_reason="Persistent state header/version is invalid: "+file_name;
      return -1;
   }

   const uint expected=(uint)StringToInteger(
      StringSubstr(record,p2+1,p3-p2-1));
   body=StringSubstr(record,p3+1);
   if(body=="" || V29_TextChecksum(body)!=expected)
   {
      body="";
      g_v29_persistence_corrupt=true;
      g_v29_persistence_reason="Persistent state checksum failed: "+file_name;
      return -1;
   }
   return 1;
}

bool V29_WriteAtomicRecord(const string file_name,const string body)
{
   if(file_name=="" || body=="") return false;
   const string temporary=file_name+".tmp";
   const string record=StringFormat("V29S|1|%u|%s",
                                    V29_TextChecksum(body),body);
   FileDelete(temporary);
   ResetLastError();
   const int handle=FileOpen(temporary,
      FILE_WRITE|FILE_TXT|FILE_ANSI|FILE_SHARE_READ);
   if(handle==INVALID_HANDLE)
   {
      PrintFormat("V29 persistence temp-file open failed | file=%s | error=%d",
                  temporary,GetLastError());
      return false;
   }
   const uint written=FileWriteString(handle,record);
   FileFlush(handle);
   FileClose(handle);
   if(written!=(uint)StringLen(record))
   {
      FileDelete(temporary);
      PrintFormat("V29 persistence write incomplete | file=%s | bytes=%u/%d",
                  temporary,written,StringLen(record));
      return false;
   }
   ResetLastError();
   if(!FileMove(temporary,0,file_name,FILE_REWRITE))
   {
      const int error=GetLastError();
      FileDelete(temporary);
      PrintFormat("V29 persistence atomic replace failed | file=%s | error=%d",
                  file_name,error);
      return false;
   }
   return true;
}

string V29_EventCsvFileName(const string symbol)
{
   const long login=AccountInfoInteger(ACCOUNT_LOGIN);
   const string server=AccountInfoString(ACCOUNT_SERVER);
   if(login<=0 || server=="" || symbol=="") return "";
   return StringFormat("V29_EVENTS_%I64d_%u_%u_%I64u.csv",
      login,V28_SymbolHash(server),V28_SymbolHash(symbol),EA_MAGIC_NUMBER);
}

bool V29_AppendEventCsv(const string file_name,
                         const string symbol,
                         const ulong setup_id,
                         const int direction,
                         const ENUM_TIMEFRAMES timeframe,
                         const string step,
                         const string status,
                         const string reason,
                         const string diagnostics)
{
   ResetLastError();
   const int handle=FileOpen(file_name,
      FILE_READ|FILE_WRITE|FILE_CSV|FILE_ANSI|
      FILE_SHARE_READ|FILE_SHARE_WRITE,';');
   if(handle==INVALID_HANDLE)
   {
      PrintFormat("V29 JOURNAL WARNING | cannot open CSV | file=%s | error=%d",
                  file_name,GetLastError());
      return false;
   }

   bool write_ok=true;
   const ulong previous_size=FileSize(handle);
   if(previous_size==0)
   {
      const uint header_bytes=FileWrite(handle,
         "server_time","symbol","setup_id","direction","timeframe",
         "step","status","reason","diagnostics");
      if(header_bytes==0) write_ok=false;
   }
   if(write_ok)
   {
      FileSeek(handle,0,SEEK_END);
      const datetime server_time=TimeCurrent();
      const uint bytes=FileWrite(handle,
         TimeToString(server_time,TIME_DATE|TIME_SECONDS),
         symbol,setup_id,
         (direction>0 ? "BUY" : (direction<0 ? "SELL" : "N/A")),
         EnumToString(timeframe),step,status,reason,diagnostics);
      if(bytes==0) write_ok=false;
   }
   FileFlush(handle);
   FileClose(handle);

   if(write_ok)
   {
      const int verify_handle=FileOpen(file_name,
         FILE_READ|FILE_BIN|FILE_SHARE_READ|FILE_SHARE_WRITE);
      if(verify_handle==INVALID_HANDLE)
         write_ok=false;
      else
      {
         const ulong verified_size=FileSize(verify_handle);
         FileClose(verify_handle);
         if(verified_size<=previous_size) write_ok=false;
      }
   }
   if(!write_ok)
      PrintFormat("V29 JOURNAL WARNING | CSV write/flush failed | file=%s | error=%d",
                  file_name,GetLastError());
   return write_ok;
}

bool V29_LogTradingEvent(const string symbol,
                         const ulong setup_id,
                         const int direction,
                         const ENUM_TIMEFRAMES timeframe,
                         const string step,
                         const string status,
                         const string reason,
                         const string diagnostics)
{
   if(symbol=="" || step=="" || status=="" || reason=="")
      return false;
   // WAIT events follow the caller's 60-second throttle. Include a
   // server-time minute bucket so permanent deduplication does not suppress
   // every later reminder for an unchanged, still-active block.
   const long wait_bucket=(status=="WAIT" ?
      (long)(TimeCurrent()/60) : 0);
   const string dedup_key=StringFormat("%I64u|%d|%d|%s|%s|%s|%I64d",
      setup_id,direction,(int)timeframe,step,status,reason,wait_bucket);
   const uint dedup_hash=V29_TextChecksum(dedup_key);
   const string account_hash=StringFormat("%u",
      V28_SymbolHash(StringFormat("%I64d",AccountInfoInteger(ACCOUNT_LOGIN))));
   const string server_hash=StringFormat("%u",
      V28_SymbolHash(AccountInfoString(ACCOUNT_SERVER)));
   const string symbol_hash=StringFormat("%u",V28_SymbolHash(symbol));
   const string magic_hash=StringFormat("%u",
      V28_SymbolHash(StringFormat("%I64u",EA_MAGIC_NUMBER)));
   const string dedup_variable=StringFormat("V29.L.%s.%s.%s.%s.%u",
      account_hash,server_hash,symbol_hash,magic_hash,dedup_hash);
   if(GlobalVariableCheck(dedup_variable))
      return true;

   const string file_name=V29_EventCsvFileName(symbol);
   const string lock_key=StringFormat("V29.JL.%s.%s.%s.%s",
      account_hash,server_hash,symbol_hash,magic_hash);
   if(file_name=="")
      return false;
   // Reuse an existing temporary lock; only create it on first use.
   if(!GlobalVariableCheck(lock_key))
   {
      GlobalVariableTemp(lock_key);
      if(!GlobalVariableCheck(lock_key))
         return false;
   }
   const double now=(double)TimeLocal();
   const double lease=now+5.0;
   const double expected=GlobalVariableGet(lock_key);
   if(expected>now || !GlobalVariableSetOnCondition(lock_key,lease,expected))
   {
      Print("V29 JOURNAL WARNING | journal lock unavailable; event deferred.");
      return false;
   }
   if(GlobalVariableCheck(dedup_variable))
   {
      GlobalVariableSetOnCondition(lock_key,0.0,lease);
      return true;
   }

   const bool written=V29_AppendEventCsv(file_name,symbol,setup_id,
      direction,timeframe,step,status,reason,diagnostics);
   if(written)
   {
      if(GlobalVariableSet(dedup_variable,
         (double)MathMax(1,(int)TimeLocal()))>0)
         GlobalVariablesFlush();
      else
         Print("V29 JOURNAL WARNING | event saved but dedup marker could not be written.");
   }
   GlobalVariableSetOnCondition(lock_key,0.0,lease);
   if(!written) return false;
   PrintFormat("V29 EVENT | %s | setup=%I64u | %s | %s | %s",
      status,setup_id,step,
      (direction>0 ? "BUY" : (direction<0 ? "SELL" : "N/A")),reason);
   return true;
}

string V29_SetupStateFile(const string symbol,const int direction)
{
   return V29_StateFileName("SETUP",symbol,
      (direction==V28_SETUP_BUY ? "BUY" : "SELL"));
}

string V29_CursorStateFile(const string symbol,
                           const ENUM_TIMEFRAMES timeframe,
                           const int direction)
{
   return V29_StateFileName("CURSOR",symbol,
      StringFormat("%d_%d",(int)timeframe,direction));
}

bool V29_SaveSetupSnapshot(const V28_PersistedSetup &setup)
{
   const string body=StringFormat(
      "%s|%I64u|%d|%I64d|%I64d|%I64d|%I64d|%I64d|%I64d|%.17g|%.17g|%.17g|%.17g|%.17g|%d|%d|%d|%I64d|%d|%I64d",
      setup.symbol,setup.setup_id,setup.direction,
      (long)setup.created_at,(long)setup.timer_start_time,
      (long)setup.first_retest_at,(long)setup.confirmation_time,
      (long)setup.expires_at,(long)setup.wick_time,
      setup.bos_level,setup.protected_level,setup.wick_extreme,
      setup.retest_zone_low,setup.retest_zone_high,
      setup.state,setup.retest_confirmation_mode,setup.entry_status,
      (long)setup.last_entry_signal_time,setup.entry_count,
      (long)setup.pending_entry_signal_time);
   return V29_WriteAtomicRecord(V29_SetupStateFile(
      setup.symbol,setup.direction),body);
}

// Returns 1 for a valid snapshot, 0 when absent, and -1 when corrupt.
int V29_LoadSetupSnapshot(const string symbol,const int direction,
                          V28_PersistedSetup &setup)
{
   string body;
   const int status=V29_ReadAtomicRecord(
      V29_SetupStateFile(symbol,direction),body);
   if(status!=1) return status;
   string fields[];
   if(StringSplit(body,'|',fields)!=20 || fields[0]!=symbol)
   {
      g_v29_persistence_corrupt=true;
      g_v29_persistence_reason="M30 setup snapshot fields are incomplete or mismatched";
      return -1;
   }
   setup.symbol=fields[0];
   setup.setup_id=(ulong)StringToInteger(fields[1]);
   setup.direction=(int)StringToInteger(fields[2]);
   setup.created_at=(datetime)StringToInteger(fields[3]);
   setup.timer_start_time=(datetime)StringToInteger(fields[4]);
   setup.first_retest_at=(datetime)StringToInteger(fields[5]);
   setup.confirmation_time=(datetime)StringToInteger(fields[6]);
   setup.expires_at=(datetime)StringToInteger(fields[7]);
   setup.wick_time=(datetime)StringToInteger(fields[8]);
   setup.bos_level=StringToDouble(fields[9]);
   setup.protected_level=StringToDouble(fields[10]);
   setup.wick_extreme=StringToDouble(fields[11]);
   setup.retest_zone_low=StringToDouble(fields[12]);
   setup.retest_zone_high=StringToDouble(fields[13]);
   setup.state=(int)StringToInteger(fields[14]);
   setup.retest_confirmation_mode=(int)StringToInteger(fields[15]);
   setup.entry_status=(int)StringToInteger(fields[16]);
   setup.last_entry_signal_time=(datetime)StringToInteger(fields[17]);
   setup.entry_count=(int)StringToInteger(fields[18]);
   setup.pending_entry_signal_time=(datetime)StringToInteger(fields[19]);
   setup.revision=(long)TimeLocal();
   if(setup.setup_id==0 || setup.direction!=direction ||
      setup.created_at<=0 || setup.timer_start_time<=0 ||
      setup.expires_at<=setup.timer_start_time ||
      setup.bos_level<=0.0 || setup.last_entry_signal_time<0 ||
      setup.entry_count<0 || setup.pending_entry_signal_time<0 ||
      (setup.state!=V28_STATE_POST_WICK && setup.protected_level<=0.0) ||
      setup.retest_zone_low<=0.0 ||
      setup.retest_zone_high<setup.retest_zone_low ||
      setup.state<V28_STATE_EMPTY || setup.state>V28_STATE_POST_WICK ||
      setup.entry_status<V28_ENTRY_UNPROCESSED ||
      setup.entry_status>V28_ENTRY_EXPIRED)
   {
      g_v29_persistence_corrupt=true;
      g_v29_persistence_reason="M30 setup snapshot failed semantic validation";
      return -1;
   }
   return 1;
}

bool V28_InitEntryLock(const ulong magic_number)
{
   const long login=AccountInfoInteger(ACCOUNT_LOGIN);
   if(login<=0 || magic_number==0) return false;

   g_v28_lock_key=StringFormat("V29.LOCK.%I64d.%I64u",login,magic_number);
   g_v28_entry_block_key=StringFormat("V29.BLOCK.%I64d.%I64u",login,magic_number);

   if(!GlobalVariableCheck(g_v28_entry_block_key))
   {
      ResetLastError();
      if(GlobalVariableSet(g_v28_entry_block_key,0.0)==0)
      {
         PrintFormat("V29 ENTRY BLOCK INIT FAILED | error=%d",GetLastError());
         return false;
      }
      GlobalVariablesFlush();
   }

   if(!GlobalVariableCheck(g_v28_lock_key))
   {
      ResetLastError();
      if(GlobalVariableSet(g_v28_lock_key,0.0)==0)
      {
         PrintFormat("V29 LOCK INIT FAILED | error=%d",GetLastError());
         return false;
      }
      GlobalVariablesFlush();
   }
   g_v28_lock_owned=false;
   g_v28_lock_lease_value=0.0;
   return true;
}

// A persistent terminal-wide circuit breaker. It remains set across
// EA instances and terminal restarts until an operator reconciles the
// account history and explicitly clears the corresponding MT5 Global Variable.
bool V29_AcquireBlockStateLock(double &lease_value)
{
   // Keep the established lock key so older running V29 instances
   // still coordinate during a rolling reload/recompile.
   const string lock_key=StringFormat("V29.BLOCK.LOCK.%u.%u",
      V28_SymbolHash(AccountInfoString(ACCOUNT_SERVER)),
      V28_SymbolHash(StringFormat("%I64u",EA_MAGIC_NUMBER)));
   // Create the temporary lock only when it does not yet exist.
   // A failed create is acceptable when another instance created it first.
   if(!GlobalVariableCheck(lock_key))
   {
      GlobalVariableTemp(lock_key);
      if(!GlobalVariableCheck(lock_key))
         return false;
   }
   const double now=(double)TimeLocal();
   const double current=GlobalVariableGet(lock_key);
   if(current>now)
      return false;
   lease_value=now+15.0;
   return GlobalVariableSetOnCondition(lock_key,lease_value,current);
}

void V29_ReleaseBlockStateLock(const double lease_value)
{
   // Keep the established lock key so older running V29 instances
   // still coordinate during a rolling reload/recompile.
   const string lock_key=StringFormat("V29.BLOCK.LOCK.%u.%u",
      V28_SymbolHash(AccountInfoString(ACCOUNT_SERVER)),
      V28_SymbolHash(StringFormat("%I64u",EA_MAGIC_NUMBER)));
   GlobalVariableSetOnCondition(lock_key,0.0,lease_value);
}

bool V28_SetGlobalEntryBlock(const string reason)
{
   if(g_v28_entry_block_key=="") return false;
   if(!GlobalVariableCheck(g_v28_entry_block_key) &&
      GlobalVariableSet(g_v28_entry_block_key,0.0)==0)
      return false;

   double block_lock_lease=0.0;
   const string reason_guard=StringFormat("V29.BLOCK.BAD.%I64d.%I64u",
      AccountInfoInteger(ACCOUNT_LOGIN),EA_MAGIC_NUMBER);
   if(!V29_AcquireBlockStateLock(block_lock_lease))
   {
      GlobalVariableSet(reason_guard,1.0);
      GlobalVariableSet(g_v28_entry_block_key,
                        (double)MathMax(1,(int)TimeLocal()));
      GlobalVariablesFlush();
      Print("V29 CRITICAL: block-state lock unavailable; fail-closed terminal gate activated.");
      return false;
   }

   const string reason_file=V29_StateFileName("BLOCK","ACCOUNT","GLOBAL");
   const string reason_body=StringFormat("%I64d|%s",
      (long)TimeCurrent(),reason);
   if(!V29_WriteAtomicRecord(reason_file,reason_body))
   {
      GlobalVariableSet(reason_guard,1.0);
      GlobalVariableSet(g_v28_entry_block_key,
                        (double)MathMax(1,(int)TimeLocal()));
      GlobalVariablesFlush();
      V29_ReleaseBlockStateLock(block_lock_lease);
      Print("V29 WARNING: global block reason could not be saved to durable diagnostics.");
      Print("V29 GLOBAL ENTRY BLOCK SET: "+reason);
      return true;
   }

   GlobalVariableSet(reason_guard,0.0);
   if(GlobalVariableSet(g_v28_entry_block_key,
                        (double)MathMax(1,(int)TimeLocal()))==0)
   {
      GlobalVariablesFlush();
      V29_ReleaseBlockStateLock(block_lock_lease);
      Print("V29 CRITICAL: durable block reason saved but terminal block flag could not be set.");
      return false;
   }
   GlobalVariablesFlush();
   V29_ReleaseBlockStateLock(block_lock_lease);
   Print("V29 GLOBAL ENTRY BLOCK SET: "+reason);
   return true;
}

bool V28_IsGlobalEntryBlocked()
{
   if(g_v28_entry_block_key=="")
      return true;
   const string reason_guard=StringFormat("V29.BLOCK.BAD.%I64d.%I64u",
      AccountInfoInteger(ACCOUNT_LOGIN),EA_MAGIC_NUMBER);
   if(GlobalVariableCheck(reason_guard) && GlobalVariableGet(reason_guard)>0.0)
   {
      double recovery_lock=0.0;
      if(V29_AcquireBlockStateLock(recovery_lock))
      {
         const string recovery_file=V29_StateFileName("BLOCK","ACCOUNT","GLOBAL");
         const string recovery_body=StringFormat("%I64d|BLOCK_REASON_PERSISTENCE_FAILURE_REQUIRES_MANUAL_RECONCILIATION",
            (long)TimeCurrent());
         if(V29_WriteAtomicRecord(recovery_file,recovery_body))
         {
            GlobalVariableSet(reason_guard,0.0);
            GlobalVariableSet(g_v28_entry_block_key,1.0);
            GlobalVariablesFlush();
         }
         V29_ReleaseBlockStateLock(recovery_lock);
      }
      return true;
   }

   // The durable reason record is authoritative if the cached terminal flag
   // is stale, expired, or left behind by an interrupted clear operation.
   const string reason_file=V29_StateFileName("BLOCK","ACCOUNT","GLOBAL");
   string body;
   const int record_status=V29_ReadAtomicRecord(reason_file,body);
   if(record_status==1)
   {
      const int separator=StringFind(body,"|");
      if(separator<0)
      {
         g_v29_persistence_corrupt=true;
         g_v29_persistence_reason="Durable global entry-block record is malformed";
         return true;
      }
      const string reason=StringSubstr(body,separator+1);
      if(reason=="CLEARED_AFTER_SERVER_RECONCILIATION")
      {
         // Revalidate the clear marker under the same lock used by block
         // writers. A stale read must never clear a newer safety block.
         double clear_lock_lease=0.0;
         if(!V29_AcquireBlockStateLock(clear_lock_lease))
            return true;

         string latest_body;
         const int latest_status=V29_ReadAtomicRecord(reason_file,latest_body);
         const int latest_separator=(latest_status==1 ?
            StringFind(latest_body,"|") : -1);
         const string latest_reason=(latest_separator>=0 ?
            StringSubstr(latest_body,latest_separator+1) : "");
         if(latest_status!=1 ||
            latest_reason!="CLEARED_AFTER_SERVER_RECONCILIATION" ||
            (GlobalVariableCheck(reason_guard) &&
             GlobalVariableGet(reason_guard)>0.0))
         {
            GlobalVariableSet(g_v28_entry_block_key,1.0);
            GlobalVariablesFlush();
            V29_ReleaseBlockStateLock(clear_lock_lease);
            return true;
         }

         if(GlobalVariableSet(g_v28_entry_block_key,0.0)==0)
         {
            V29_ReleaseBlockStateLock(clear_lock_lease);
            return true;
         }
         GlobalVariablesFlush();

         // A lock-contention fallback may set this guard without owning the
         // state lock. Recheck it before allowing the entry gate to open.
         if(GlobalVariableCheck(reason_guard) &&
            GlobalVariableGet(reason_guard)>0.0)
         {
            GlobalVariableSet(g_v28_entry_block_key,1.0);
            GlobalVariablesFlush();
            V29_ReleaseBlockStateLock(clear_lock_lease);
            return true;
         }

         V29_ReleaseBlockStateLock(clear_lock_lease);
         return false;
      }
      GlobalVariableSet(g_v28_entry_block_key,1.0);
      GlobalVariablesFlush();
      return true;
   }
   if(record_status<0)
   {
      g_v29_persistence_corrupt=true;
      if(g_v29_persistence_reason=="")
         g_v29_persistence_reason="Durable global entry-block record is corrupt";
      return true;
   }
   if(GlobalVariableCheck(g_v28_entry_block_key))
      return (GlobalVariableGet(g_v28_entry_block_key)>0.0);
   return true; // Missing gate state is not safe.
}

bool V28_ClearGlobalEntryBlockAfterReconciliation()
{
   const string reason_guard=StringFormat("V29.BLOCK.BAD.%I64d.%I64u",
      AccountInfoInteger(ACCOUNT_LOGIN),EA_MAGIC_NUMBER);
   if(g_v29_persistence_corrupt || !g_v29_reconciliation_resolved ||
      g_v29_unresolved_intent || g_v28_entry_block_key=="")
      return false;

   double block_lock_lease=0.0;
   if(!V29_AcquireBlockStateLock(block_lock_lease))
      return false;
   if(GlobalVariableCheck(reason_guard) && GlobalVariableGet(reason_guard)>0.0)
   {
      V29_ReleaseBlockStateLock(block_lock_lease);
      return false;
   }

   const string reason_file=V29_StateFileName("BLOCK","ACCOUNT","GLOBAL");
   string body;
   if(V29_ReadAtomicRecord(reason_file,body)!=1)
   {
      V29_ReleaseBlockStateLock(block_lock_lease);
      return false;
   }
   const int separator=StringFind(body,"|");
   if(separator<0)
   {
      V29_ReleaseBlockStateLock(block_lock_lease);
      return false;
   }
   const string reason=StringSubstr(body,separator+1);
   if(StringFind(reason,"Execution or account state uncertain")<0 &&
      StringFind(reason,"unresolved IN_PROGRESS")<0 &&
      StringFind(reason,"Another instance has an unresolved")<0)
   {
      V29_ReleaseBlockStateLock(block_lock_lease);
      return false;
   }
   if(!V29_WriteAtomicRecord(reason_file,
      StringFormat("%I64d|CLEARED_AFTER_SERVER_RECONCILIATION",
                   (long)TimeCurrent())))
   {
      V29_ReleaseBlockStateLock(block_lock_lease);
      return false;
   }
   if(GlobalVariableSet(g_v28_entry_block_key,0.0)==0)
   {
      GlobalVariablesFlush();
      V29_ReleaseBlockStateLock(block_lock_lease);
      return false;
   }
   GlobalVariablesFlush();
   V29_ReleaseBlockStateLock(block_lock_lease);
   Print("V29: previous execution-uncertainty block cleared after successful server reconciliation.");
   return true;
}

// Atomic lease acquisition. The 120-second lease tolerates slow VPS checks;
// if an instance disappears, another instance may take over after expiry.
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
   GlobalVariablesFlush();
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
   GlobalVariablesFlush();
   return true;
}

// A stale instance cannot release a newer instance's lease.
bool V28_ReleaseEntryLock()
{
   if(!g_v28_lock_owned || g_v28_lock_key=="") return false;

   const bool released=GlobalVariableSetOnCondition(
      g_v28_lock_key,0.0,g_v28_lock_lease_value);
   if(released) GlobalVariablesFlush();

   g_v28_lock_owned=false;
   g_v28_lock_lease_value=0.0;
   return released;
}

bool V28_AcquireSetupWriteLock(const string base,double &lease_value)
{
   lease_value=0.0;
   const string lock_key=base+".wlock";
   // Temporary terminal-global creation is non-destructive when another
   // instance has already created the same lock variable.
   if(!GlobalVariableCheck(lock_key))
   {
      GlobalVariableTemp(lock_key);
      if(!GlobalVariableCheck(lock_key))
         return false;
   }

   const double now_value=(double)TimeLocal();
   const double current=GlobalVariableGet(lock_key);
   if(current>now_value)
      return false;

   const double nonce=(double)(GetMicrosecondCount()%999983)/1000000.0;
   const double new_lease=now_value+60.0+nonce;
   if(!GlobalVariableSetOnCondition(lock_key,new_lease,current))
      return false;

   lease_value=new_lease;
   GlobalVariablesFlush();
   return true;
}

void V28_ReleaseSetupWriteLock(const string base,const double lease_value)
{
   if(lease_value<=0.0) return;
   const string lock_key=base+".wlock";
   if(GlobalVariableCheck(lock_key) &&
      GlobalVariableSetOnCondition(lock_key,0.0,lease_value))
      GlobalVariablesFlush();
}

bool V28_SaveSetupUnlocked(const V28_PersistedSetup &setup)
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
      setup.entry_status>V28_ENTRY_EXPIRED ||
      setup.last_entry_signal_time<0 || setup.entry_count<0 ||
      setup.pending_entry_signal_time<0)
      return false;

   const string base=V28_SetupKey(setup.symbol,(setup.direction==V28_SETUP_BUY ? "B" : "L"));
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
   if(GlobalVariableSet(base+".lastsignal",(double)setup.last_entry_signal_time)==0) return false;
   if(GlobalVariableSet(base+".entrycount",(double)setup.entry_count)==0) return false;
   if(GlobalVariableSet(base+".pending",(double)setup.pending_entry_signal_time)==0) return false;
   if(!V29_SaveSetupSnapshot(setup))
   {
      Print("V29 CRITICAL: atomic M30 setup snapshot write failed.");
      return false;
   }

   // Commit marker is made valid only after every field was written.
   if(GlobalVariableSet(revision_key,(double)next_revision)==0) return false;
   GlobalVariablesFlush();
   return true;
}

bool V28_SaveSetup(const V28_PersistedSetup &setup)
{
   if(setup.symbol=="" ||
      (setup.direction!=V28_SETUP_BUY && setup.direction!=V28_SETUP_SELL))
      return false;
   const string base=V28_SetupKey(
      setup.symbol,(setup.direction==V28_SETUP_BUY ? "B" : "L"));
   double lease_value=0.0;
   if(!V28_AcquireSetupWriteLock(base,lease_value))
      return false;

   // A stale EA instance must not replace a newer active setup or regress
   // a setup's durable execution state after another instance has advanced it.
   V28_PersistedSetup current;
   if(V28_LoadSetup(setup.symbol,setup.direction,current))
   {
      const bool current_active=(current.state!=V28_STATE_CANCELLED &&
                                 current.state!=V28_STATE_EXPIRED);
      const bool incoming_active=(setup.state!=V28_STATE_CANCELLED &&
                                  setup.state!=V28_STATE_EXPIRED);
      bool stale_write=false;
      if(current.setup_id!=setup.setup_id)
      {
         stale_write=(current.entry_status==V28_ENTRY_IN_PROGRESS ||
            (current_active && current.created_at>=setup.created_at));
      }
      else
      {
         const int current_phase_rank=(current.state==V28_STATE_POST_WICK ? 0 :
            (current.state==V28_STATE_WAITING_RETEST ? 1 :
             (current.state==V28_STATE_WAITING_M5 ? 2 : 3)));
         const int incoming_phase_rank=(setup.state==V28_STATE_POST_WICK ? 0 :
            (setup.state==V28_STATE_WAITING_RETEST ? 1 :
             (setup.state==V28_STATE_WAITING_M5 ? 2 : 3)));
         stale_write=((current.entry_status!=V28_ENTRY_UNPROCESSED &&
                       current.entry_status!=V28_ENTRY_IN_PROGRESS &&
                       setup.entry_status!=current.entry_status &&
                       !(setup.last_entry_signal_time>current.last_entry_signal_time &&
                         setup.pending_entry_signal_time==0 &&
                         setup.entry_status==V28_ENTRY_UNPROCESSED)) ||
            (current.entry_status==V28_ENTRY_IN_PROGRESS &&
             setup.entry_status!=V28_ENTRY_IN_PROGRESS &&
             setup.entry_status!=V28_ENTRY_EXECUTED &&
             setup.entry_status!=V28_ENTRY_REJECTED &&
             !(setup.entry_status==V28_ENTRY_UNPROCESSED &&
               setup.pending_entry_signal_time==0 &&
               setup.last_entry_signal_time>current.last_entry_signal_time)) ||
            (setup.last_entry_signal_time<current.last_entry_signal_time) ||
            (incoming_phase_rank<current_phase_rank) ||
            ((current.state==V28_STATE_CANCELLED ||
              current.state==V28_STATE_EXPIRED) && incoming_active));
      }

      if(stale_write)
      {
         PrintFormat("V29 setup write rejected as stale | direction=%s | current_id=%I64u | incoming_id=%I64u | current_status=%d | incoming_status=%d",
            (setup.direction==V28_SETUP_BUY ? "BUY" : "SELL"),
            current.setup_id,setup.setup_id,
            current.entry_status,setup.entry_status);
         V28_ReleaseSetupWriteLock(base,lease_value);
         return false;
      }
   }

   const bool saved=V28_SaveSetupUnlocked(setup);
   V28_ReleaseSetupWriteLock(base,lease_value);
   return saved;
}

bool V28_LoadSetup(const string symbol,const int direction,V28_PersistedSetup &setup)
{
   if(symbol=="" || (direction!=V28_SETUP_BUY && direction!=V28_SETUP_SELL)) return false;

   const int snapshot_status=V29_LoadSetupSnapshot(symbol,direction,setup);
   if(snapshot_status==1) return true;
   if(snapshot_status<0) return false;

   const string base=V28_SetupKey(symbol,(direction==V28_SETUP_BUY ? "B" : "L"));
   const string keys[17]=
   {
      base+".id",base+".dir",base+".created",base+".timer",
      base+".retest",base+".confirmed",base+".expires",base+".wicktime",
      base+".bos",base+".level",base+".wick",base+".zonelow",
      base+".zonehigh",base+".state",base+".confirm",base+".entry",base+".rev"
   };
   int legacy_fields=0;
   for(int i=0;i<ArraySize(keys);i++)
      if(GlobalVariableCheck(keys[i])) legacy_fields++;
   if(legacy_fields==0) return false;
   if(legacy_fields!=ArraySize(keys))
   {
      g_v29_persistence_corrupt=true;
      g_v29_persistence_reason="Legacy M30 setup snapshot is incomplete";
      return false;
   }

   const double revision_before=GlobalVariableGet(base+".rev");
   if(revision_before<=0.0)
   {
      g_v29_persistence_corrupt=true;
      g_v29_persistence_reason="Legacy M30 setup snapshot has an invalid commit marker";
      return false;
   }

   setup.symbol=symbol;
   setup.setup_id=(ulong)GlobalVariableGet(base+".id");
   setup.direction=(int)GlobalVariableGet(base+".dir");
   if(setup.direction!=direction)
   {
      g_v29_persistence_corrupt=true;
      g_v29_persistence_reason="Legacy M30 setup direction does not match its storage key";
      return false;
   }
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
   // Backward compatibility: older valid setup snapshots have no multi-entry fields.
   // Preserve their terminal entry status; never silently reopen an old execution.
   const bool has_last_signal=GlobalVariableCheck(base+".lastsignal");
   const bool has_entry_count=GlobalVariableCheck(base+".entrycount");
   const bool has_pending_signal=GlobalVariableCheck(base+".pending");
   if(has_last_signal!=has_entry_count ||
      (has_pending_signal && (!has_last_signal || !has_entry_count)))
   {
      g_v29_persistence_corrupt=true;
      g_v29_persistence_reason="Legacy M30 multi-entry metadata is incomplete";
      return false;
   }
   if(has_last_signal && has_entry_count)
   {
      setup.last_entry_signal_time=(datetime)GlobalVariableGet(base+".lastsignal");
      setup.entry_count=(int)GlobalVariableGet(base+".entrycount");
      setup.pending_entry_signal_time=(datetime)(has_pending_signal ? GlobalVariableGet(base+".pending") : 0.0);
   }
   else
   {
      setup.last_entry_signal_time=0;
      setup.entry_count=(setup.entry_status==V28_ENTRY_EXECUTED ? 1 : 0);
      setup.pending_entry_signal_time=0;
   }
   const double revision_after=GlobalVariableGet(base+".rev");
   setup.revision=(long)revision_after;

   // Reject a torn snapshot if another instance began/finished a write
   // while this record was being read.
   if(revision_after<=0.0 || revision_after!=revision_before)
   {
      g_v29_persistence_corrupt=true;
      g_v29_persistence_reason="Legacy M30 setup snapshot changed during read";
      return false;
   }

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
      setup.entry_status>V28_ENTRY_EXPIRED ||
      setup.last_entry_signal_time<0 || setup.entry_count<0 ||
      setup.pending_entry_signal_time<0)
   {
      g_v29_persistence_corrupt=true;
      g_v29_persistence_reason="Legacy M30 setup snapshot failed semantic validation";
      return false;
   }

   // This is a read path and may run without the per-setup write lock.
   // Do not publish a migrated snapshot here: another instance could commit
   // a newer setup after the revision check above and before this file write.
   // The next V28_SaveSetup call performs the migration while holding the
   // per-setup write lock, so the legacy record remains safe until then.
   return true;
}

bool V28_UpdateSetupEntryStatus(const string symbol,const int direction,const int new_status)
{
   if(symbol=="" || (direction!=V28_SETUP_BUY && direction!=V28_SETUP_SELL) ||
      new_status<V28_ENTRY_UNPROCESSED ||
      new_status>V28_ENTRY_EXPIRED)
      return false;

   // Update through the same locked, versioned snapshot path as every other
   // setup mutation. Directly editing only legacy Global Variables would
   // leave an existing atomic snapshot stale and it would win on next load.
   V28_PersistedSetup setup;
   if(!V28_LoadSetup(symbol,direction,setup))
      return false;
   setup.entry_status=new_status;
   return V28_SaveSetup(setup);
}

#endif // V28_EA_ACCOUNT_COORDINATION_MQH


//+------------------------------------------------------------------+
//| EA_TradeReconciliation.mqh                                       |
//| v28: reconcile server orders, deals and live positions           |
//| A request result alone is never treated as proof of execution.   |
//+------------------------------------------------------------------+
#ifndef V28_EA_TRADE_RECONCILIATION_MQH
#define V28_EA_TRADE_RECONCILIATION_MQH

enum V28_ExecutionState
{
   V28_EXEC_UNKNOWN = 0,
   V28_EXEC_PENDING = 1,
   V28_EXEC_REJECTED = 2,
   V28_EXEC_CANCELLED = 3,
   V28_EXEC_FILLED = 4,
   V28_EXEC_PARTIAL = 5
};

struct V28_ExecutionSnapshot
{
   ulong order_ticket;
   ulong first_deal_ticket;
   ulong position_identifier;
   ulong live_position_ticket;
   ENUM_POSITION_TYPE live_position_type;
   double live_position_volume;
   double live_position_sl;
   string symbol;
   long magic;
   ENUM_ORDER_TYPE order_type;
   ENUM_ORDER_STATE server_order_state;
   double requested_volume;
   double filled_volume;
   double remaining_volume;
   double average_fill_price;
   V28_ExecutionState state;
   bool order_found;
   bool deal_found;
   bool position_found;
   bool reliable;
   string reason;
};

//+------------------------------------------------------------------+
//| Find a live position by its stable POSITION_IDENTIFIER.          |
//+------------------------------------------------------------------+
bool V28_FindPositionByIdentifier(const ulong identifier,
                                  ulong &ticket_out,
                                  bool &scan_reliable)
{
   ticket_out=0;
   scan_reliable=true;
   if(identifier==0)
   {
      scan_reliable=false;
      return false;
   }
   const int total=PositionsTotal();
   for(int i=0;i<total;i++)
   {
      const ulong ticket=PositionGetTicket(i);
      if(ticket==0)
      {
         scan_reliable=false;
         return false;
      }

      const ulong current_id=(ulong)PositionGetInteger(POSITION_IDENTIFIER);
      if(current_id==identifier)
      {
         ticket_out=ticket;
         return true;
      }
   }
   return false;
}

//+------------------------------------------------------------------+
//| Read and validate a live position found by POSITION_IDENTIFIER.  |
//| A matching identifier alone is not enough: symbol and Magic must |
//| also match the request before the position is trusted.           |
//+------------------------------------------------------------------+
bool V28_ReadLivePosition(const ulong identifier,
                          const string expected_symbol,
                          const ulong expected_magic,
                          ulong &ticket_out,
                          ENUM_POSITION_TYPE &type_out,
                          double &volume_out,
                          double &sl_out,
                          bool &scan_reliable)
{
   ticket_out=0;
   volume_out=0.0;
   sl_out=0.0;
   type_out=(ENUM_POSITION_TYPE)-1;
   scan_reliable=true;
   if(identifier==0 || expected_symbol=="" || expected_magic==0)
   {
      scan_reliable=false;
      return false;
   }
   ulong ticket=0;
   if(!V28_FindPositionByIdentifier(identifier,ticket,scan_reliable))
      return false;
   if(!PositionSelectByTicket(ticket))
   {
      scan_reliable=false;
      return false;
   }

   if((ulong)PositionGetInteger(POSITION_IDENTIFIER)!=identifier ||
      PositionGetString(POSITION_SYMBOL)!=expected_symbol ||
      (ulong)PositionGetInteger(POSITION_MAGIC)!=expected_magic)
   {
      scan_reliable=false;
      return false;
   }

   type_out=(ENUM_POSITION_TYPE)PositionGetInteger(POSITION_TYPE);
   volume_out=PositionGetDouble(POSITION_VOLUME);
   sl_out=PositionGetDouble(POSITION_SL);
   if(volume_out<=0.0 ||
      (type_out!=POSITION_TYPE_BUY && type_out!=POSITION_TYPE_SELL))
   {
      scan_reliable=false;
      return false;
   }

   ticket_out=ticket;
   return true;
}

//+------------------------------------------------------------------+
//| Rebuild execution facts from server history and live positions.  |
//| Call after a trade request and again on transaction callbacks.   |
//+------------------------------------------------------------------+
bool V28_ReconcileOrder(const ulong order_ticket,
                        const ulong fallback_deal_ticket,
                        const string expected_symbol,
                        const ulong expected_magic,
                        V28_ExecutionSnapshot &snapshot)
{
   ZeroMemory(snapshot);
   snapshot.order_ticket=order_ticket;
   snapshot.symbol=expected_symbol;
   snapshot.magic=(long)expected_magic;
   snapshot.state=V28_EXEC_UNKNOWN;
   snapshot.reliable=false;
   snapshot.reason="No conclusive server evidence";

   if(expected_symbol=="" || expected_magic==0)
   {
      snapshot.reason="Invalid expected symbol or Magic Number";
      return false;
   }

   const datetime now=TimeCurrent();
   if(now<=0 || !HistorySelect(now-86400*30,now+60))
   {
      snapshot.reason="HistorySelect failed; execution state unknown";
      return false;
   }

   ulong effective_order=order_ticket;
   if(effective_order==0 && fallback_deal_ticket>0)
   {
      // Resolve the fallback deal from the already selected history list.
      // Do not call HistoryDealSelect here: it replaces the selected deal
      // list and could hide sibling deals from a partial execution.
      const int initial_deals=HistoryDealsTotal();
      for(int i=0;i<initial_deals;i++)
      {
         const ulong candidate=HistoryDealGetTicket(i);
         if(candidate==fallback_deal_ticket)
         {
            effective_order=(ulong)HistoryDealGetInteger(
               candidate,DEAL_ORDER);
            break;
         }
      }
   }

   // First inspect active orders; market requests may still be live.
   if(effective_order>0)
   {
      const int active_total=OrdersTotal();
      for(int i=0;i<active_total;i++)
      {
         const ulong active_ticket=OrderGetTicket(i);
         if(active_ticket!=effective_order) continue;

         snapshot.order_found=true;
         snapshot.order_ticket=active_ticket;
         snapshot.symbol=OrderGetString(ORDER_SYMBOL);
         snapshot.magic=OrderGetInteger(ORDER_MAGIC);
         snapshot.order_type=(ENUM_ORDER_TYPE)OrderGetInteger(ORDER_TYPE);
         snapshot.server_order_state=(ENUM_ORDER_STATE)OrderGetInteger(ORDER_STATE);
         snapshot.requested_volume=OrderGetDouble(ORDER_VOLUME_INITIAL);
         snapshot.remaining_volume=OrderGetDouble(ORDER_VOLUME_CURRENT);
         break;
      }
   }

   // If not active, inspect the server's historical order record.
   if(effective_order>0 && !snapshot.order_found &&
      HistoryOrderSelect(effective_order))
   {
      snapshot.order_found=true;
      snapshot.order_ticket=effective_order;
      snapshot.symbol=HistoryOrderGetString(effective_order,ORDER_SYMBOL);
      snapshot.magic=HistoryOrderGetInteger(effective_order,ORDER_MAGIC);
      snapshot.order_type=(ENUM_ORDER_TYPE)HistoryOrderGetInteger(
         effective_order,ORDER_TYPE);
      snapshot.server_order_state=(ENUM_ORDER_STATE)HistoryOrderGetInteger(
         effective_order,ORDER_STATE);
      snapshot.requested_volume=HistoryOrderGetDouble(
         effective_order,ORDER_VOLUME_INITIAL);
      snapshot.remaining_volume=HistoryOrderGetDouble(
         effective_order,ORDER_VOLUME_CURRENT);
   }

   if(snapshot.order_found &&
      (snapshot.symbol!=expected_symbol ||
       (ulong)snapshot.magic!=expected_magic ||
       snapshot.requested_volume<=0.0 ||
       snapshot.remaining_volume<0.0))
   {
      snapshot.reason="Order identity or volume does not match request";
      return false;
   }

   // Sum actual entry deals attached to this order. A placed order or
   // a successful OrderSend return is not counted as a fill.
   double filled=0.0;
   double weighted_price=0.0;
   ulong first_deal=0;
   ulong position_id=0;
   const int deals_total=HistoryDealsTotal();

   for(int i=0;i<deals_total;i++)
   {
      const ulong deal_ticket=HistoryDealGetTicket(i);
      if(deal_ticket==0) continue;

      const ulong deal_order=(ulong)HistoryDealGetInteger(
         deal_ticket,DEAL_ORDER);
      if(effective_order==0 || deal_order!=effective_order)
         continue;

      const string deal_symbol=HistoryDealGetString(
         deal_ticket,DEAL_SYMBOL);
      const long deal_magic=HistoryDealGetInteger(
         deal_ticket,DEAL_MAGIC);
      const ENUM_DEAL_ENTRY deal_entry=(ENUM_DEAL_ENTRY)
         HistoryDealGetInteger(deal_ticket,DEAL_ENTRY);

      if(deal_symbol!=expected_symbol ||
         (ulong)deal_magic!=expected_magic)
      {
         snapshot.reason="Deal identity does not match request";
         return false;
      }

      if(deal_entry!=DEAL_ENTRY_IN && deal_entry!=DEAL_ENTRY_INOUT)
         continue;

      const ENUM_DEAL_TYPE deal_type=(ENUM_DEAL_TYPE)
         HistoryDealGetInteger(deal_ticket,DEAL_TYPE);
      if(deal_type!=DEAL_TYPE_BUY && deal_type!=DEAL_TYPE_SELL)
      {
         snapshot.reason="Entry deal has an unsupported deal direction";
         return false;
      }
      if(snapshot.order_found &&
         ((snapshot.order_type==ORDER_TYPE_BUY && deal_type!=DEAL_TYPE_BUY) ||
          (snapshot.order_type==ORDER_TYPE_SELL && deal_type!=DEAL_TYPE_SELL)))
      {
         snapshot.reason="Entry deal direction conflicts with the server order";
         return false;
      }

      const double deal_volume=HistoryDealGetDouble(
         deal_ticket,DEAL_VOLUME);
      const double deal_price=HistoryDealGetDouble(
         deal_ticket,DEAL_PRICE);
      if(deal_volume<=0.0 || deal_price<=0.0)
      {
         snapshot.reason="Invalid fill volume or price in deal history";
         return false;
      }

      filled+=deal_volume;
      weighted_price+=deal_volume*deal_price;
      if(first_deal==0) first_deal=deal_ticket;
      const ulong deal_position_id=(ulong)HistoryDealGetInteger(
         deal_ticket,DEAL_POSITION_ID);
      if(deal_position_id==0 ||
         (position_id>0 && position_id!=deal_position_id))
      {
         snapshot.reason="Entry deals refer to missing or conflicting position identifiers";
         return false;
      }
      position_id=deal_position_id;
   }

   snapshot.filled_volume=filled;
   snapshot.first_deal_ticket=first_deal;
   snapshot.position_identifier=position_id;
   snapshot.deal_found=(filled>0.0 && first_deal>0);

   if(filled>0.0)
      snapshot.average_fill_price=weighted_price/filled;

   if(position_id>0)
   {
      bool position_scan_reliable=true;
      snapshot.position_found=V28_ReadLivePosition(
         position_id,
         expected_symbol,
         expected_magic,
         snapshot.live_position_ticket,
         snapshot.live_position_type,
         snapshot.live_position_volume,
         snapshot.live_position_sl,
         position_scan_reliable
      );
      if(!position_scan_reliable)
      {
         snapshot.reason="Live position inventory could not be read reliably during execution reconciliation";
         return false;
      }
      // A filled deal can belong to a position that has already been
      // closed. Absence is accepted only after a complete reliable scan.
   }

   if(!snapshot.order_found && !snapshot.deal_found)
   {
      snapshot.state=V28_EXEC_UNKNOWN;
      snapshot.reason="No matching order or entry deal found";
      return false;
   }

   if(snapshot.order_found)
   {
      if(snapshot.server_order_state==ORDER_STATE_REJECTED)
      {
         snapshot.state=V28_EXEC_REJECTED;
         snapshot.reliable=true;
         snapshot.reason="Server confirms order rejected";
         return true;
      }

      if(snapshot.server_order_state==ORDER_STATE_CANCELED ||
         snapshot.server_order_state==ORDER_STATE_EXPIRED)
      {
         snapshot.state=(filled>0.0 ? V28_EXEC_PARTIAL : V28_EXEC_CANCELLED);
         snapshot.reliable=true;
         snapshot.reason=(filled>0.0 ?
            "Order ended after a partial fill" :
            "Server confirms order cancelled or expired");
         return true;
      }

      if(snapshot.server_order_state==ORDER_STATE_STARTED ||
         snapshot.server_order_state==ORDER_STATE_PLACED ||
         snapshot.server_order_state==ORDER_STATE_REQUEST_ADD ||
         snapshot.server_order_state==ORDER_STATE_REQUEST_MODIFY ||
         snapshot.server_order_state==ORDER_STATE_REQUEST_CANCEL)
      {
         snapshot.state=(filled>0.0 ? V28_EXEC_PARTIAL : V28_EXEC_PENDING);
         snapshot.reliable=true;
         snapshot.reason="Order remains active or pending";
         return true;
      }

      if(snapshot.server_order_state==ORDER_STATE_FILLED)
      {
         const double volume_step=SymbolInfoDouble(
            expected_symbol,SYMBOL_VOLUME_STEP);
         const double tolerance=MathMax(volume_step*0.5,0.0000001);

         if(filled<=0.0 || MathAbs(filled-snapshot.requested_volume)>tolerance)
         {
            snapshot.state=V28_EXEC_UNKNOWN;
            snapshot.reason="Order says filled but deal volume is inconsistent";
            return false;
         }

         snapshot.state=V28_EXEC_FILLED;
         snapshot.reliable=true;
         snapshot.reason="Server order and entry deals confirm full fill";
         return true;
      }

      if(snapshot.server_order_state==ORDER_STATE_PARTIAL)
      {
         if(filled<=0.0 || filled>=snapshot.requested_volume)
         {
            snapshot.state=V28_EXEC_UNKNOWN;
            snapshot.reason="Partial order state conflicts with deal volume";
            return false;
         }
         snapshot.state=V28_EXEC_PARTIAL;
         snapshot.reliable=true;
         snapshot.reason="Server confirms partial fill";
         return true;
      }
   }

   // Deal evidence without an order record can occur during history
   // synchronization. Do not infer full execution from that alone.
   if(snapshot.deal_found && !snapshot.order_found)
   {
      snapshot.state=V28_EXEC_UNKNOWN;
      snapshot.reason="Entry deal found but order record is unavailable";
      return false;
   }

   snapshot.state=V28_EXEC_UNKNOWN;
   snapshot.reason="Unrecognized or inconsistent server state";
   return false;
}

//+------------------------------------------------------------------+
//| Check that a live EA position has a valid server-side stop loss. |
//+------------------------------------------------------------------+
bool V28_CheckPositionProtection(const ulong position_ticket,
                                 const string expected_symbol,
                                 const ulong expected_magic,
                                 double &stop_loss_out)
{
   stop_loss_out=0.0;
   if(position_ticket==0 || !PositionSelectByTicket(position_ticket))
      return false;

   if(PositionGetString(POSITION_SYMBOL)!=expected_symbol ||
      (ulong)PositionGetInteger(POSITION_MAGIC)!=expected_magic)
      return false;

   stop_loss_out=PositionGetDouble(POSITION_SL);
   if(stop_loss_out<=0.0)
      return false;

   const ENUM_POSITION_TYPE type=(ENUM_POSITION_TYPE)
      PositionGetInteger(POSITION_TYPE);
   const double bid=SymbolInfoDouble(expected_symbol,SYMBOL_BID);
   const double ask=SymbolInfoDouble(expected_symbol,SYMBOL_ASK);

   if(bid<=0.0 || ask<=0.0)
      return false;

   if(type==POSITION_TYPE_BUY && stop_loss_out>=bid)
      return false;
   if(type==POSITION_TYPE_SELL && stop_loss_out<=ask)
      return false;

   return true;
}

#endif // V28_EA_TRADE_RECONCILIATION_MQH


//+------------------------------------------------------------------+
//| EA_StructureAnalysis.mqh                                         |
//| v28: confirmed pivots and multi-timeframe market structure       |
//| No indicators or order execution are included in this module.    |
//+------------------------------------------------------------------+
#ifndef V28_EA_STRUCTURE_ANALYSIS_MQH
#define V28_EA_STRUCTURE_ANALYSIS_MQH

enum V28_MarketBias
{
   V28_BIAS_BEARISH=-1,
   V28_BIAS_NEUTRAL=0,
   V28_BIAS_BULLISH=1
};

struct V28_SwingPoint
{
   bool is_high;
   int shift;
   datetime pivot_time;
   datetime confirmation_time;
   double price;
};

struct V28_StructureSnapshot
{
   V28_MarketBias bias;
   V28_SwingPoint latest_high;
   V28_SwingPoint previous_high;
   V28_SwingPoint latest_low;
   V28_SwingPoint previous_low;
   bool highs_valid;
   bool lows_valid;
   bool reliable;
   string reason;
};

// Historical analysis cutoff: zero means live/current analysis.
datetime g_v29_analysis_cutoff=0;

int V29_GetAnalysisShift(const string symbol,const ENUM_TIMEFRAMES timeframe)
{
   if(g_v29_analysis_cutoff<=0) return 1;
   const datetime lookup_time=g_v29_analysis_cutoff-1;
   const int shift=iBarShift(symbol,timeframe,lookup_time,false);
   if(shift<0) return -1;
   const datetime bar_open=iTime(symbol,timeframe,shift);
   if(bar_open<=0 || bar_open>lookup_time)
      return -1;
   return shift;
}

//+------------------------------------------------------------------+
//| Read rates as a series: index 0 is the bar after the analysis    |
//| cutoff; no candle after the cutoff is used for pivot confirmation.|
//+------------------------------------------------------------------+
bool V28_LoadRates(const string symbol,
                   const ENUM_TIMEFRAMES timeframe,
                   const int requested_bars,
                   MqlRates &rates[])
{
   if(symbol=="" || requested_bars<3)
      return false;

   ArraySetAsSeries(rates,true);
   int start_shift=0;
   if(g_v29_analysis_cutoff>0)
   {
      const int target_shift=V29_GetAnalysisShift(symbol,timeframe);
      if(target_shift<0) return false;
      const datetime target_open=iTime(symbol,timeframe,target_shift);
      if(target_open<=0) return false;
      // If the target timeframe candle had not closed by the cutoff
      // (e.g. H4 context evaluated at an H1 close), exclude it from
      // confirmed-pivot data. Otherwise align rates[1] to that candle.
      const bool target_was_closed=
         (target_open+PeriodSeconds(timeframe)<=g_v29_analysis_cutoff);
      start_shift=(target_was_closed ?
         MathMax(0,target_shift-1) : target_shift);
   }
   ResetLastError();
   const int copied=CopyRates(symbol,timeframe,start_shift,requested_bars,rates);
   if(copied<requested_bars)
   {
      PrintFormat("V29 DATA ERROR | %s | TF=%d | copied=%d/%d | error=%d",
                  symbol,(int)timeframe,copied,requested_bars,GetLastError());
      return false;
   }
   return true;
}

//+------------------------------------------------------------------+
//| A strict 3/3 (or configurable N/N) pivot.                        |
//| The pivot is returned only after all right-side bars have closed.|
//+------------------------------------------------------------------+
bool V28_IsPivotHigh(const MqlRates &rates[],
                     const int shift,
                     const int left_bars,
                     const int right_bars)
{
   const int total=ArraySize(rates);
   if(left_bars<1 || right_bars<1 ||
      shift<right_bars+1 || shift+left_bars>=total)
      return false;

   const double candidate=rates[shift].high;
   for(int i=1;i<=right_bars;i++)
      if(candidate<=rates[shift-i].high) return false;
   for(int i=1;i<=left_bars;i++)
      if(candidate<=rates[shift+i].high) return false;
   return true;
}

bool V28_IsPivotLow(const MqlRates &rates[],
                    const int shift,
                    const int left_bars,
                    const int right_bars)
{
   const int total=ArraySize(rates);
   if(left_bars<1 || right_bars<1 ||
      shift<right_bars+1 || shift+left_bars>=total)
      return false;

   const double candidate=rates[shift].low;
   for(int i=1;i<=right_bars;i++)
      if(candidate>=rates[shift-i].low) return false;
   for(int i=1;i<=left_bars;i++)
      if(candidate>=rates[shift+i].low) return false;
   return true;
}

//+------------------------------------------------------------------+
//| Return the two most recent confirmed pivots of one kind.         |
//+------------------------------------------------------------------+
bool V28_GetLastTwoPivots(const string symbol,
                          const ENUM_TIMEFRAMES timeframe,
                          const bool want_high,
                          const int left_bars,
                          const int right_bars,
                          const int lookback,
                          V28_SwingPoint &latest,
                          V28_SwingPoint &previous)
{
   MqlRates rates[];
   if(!V28_LoadRates(symbol,timeframe,lookback,rates))
      return false;

   int found=0;
   const int last_shift=ArraySize(rates)-left_bars-1;
   for(int shift=right_bars+1;shift<=last_shift;shift++)
   {
      const bool is_pivot=(want_high ?
         V28_IsPivotHigh(rates,shift,left_bars,right_bars) :
         V28_IsPivotLow(rates,shift,left_bars,right_bars));
      if(!is_pivot) continue;

      V28_SwingPoint point;
      point.is_high=want_high;
      point.shift=shift;
      point.pivot_time=rates[shift].time;
      point.confirmation_time=rates[shift-right_bars].time+
         PeriodSeconds(timeframe);
      point.price=(want_high ? rates[shift].high : rates[shift].low);

      if(found==0)
      {
         latest=point;
         found=1;
      }
      else
      {
         previous=point;
         found=2;
         break;
      }
   }
   return (found==2);
}

//+------------------------------------------------------------------+
//| H4 direction: both last highs and lows must rise/fall.           |
//| Mixed or insufficient structure is neutral.                     |
//+------------------------------------------------------------------+
bool V28_GetH4Bias(const string symbol,
                   const int pivot_left,
                   const int pivot_right,
                   const int lookback,
                   V28_StructureSnapshot &snapshot)
{
   snapshot.bias=V28_BIAS_NEUTRAL;
   snapshot.highs_valid=false;
   snapshot.lows_valid=false;
   snapshot.reliable=false;
   snapshot.reason="Insufficient confirmed H4 structure";

   snapshot.highs_valid=V28_GetLastTwoPivots(
      symbol,PERIOD_H4,true,pivot_left,pivot_right,lookback,
      snapshot.latest_high,snapshot.previous_high);
   snapshot.lows_valid=V28_GetLastTwoPivots(
      symbol,PERIOD_H4,false,pivot_left,pivot_right,lookback,
      snapshot.latest_low,snapshot.previous_low);

   if(!snapshot.highs_valid || !snapshot.lows_valid)
      return false;

   const bool higher_high=
      snapshot.latest_high.price>snapshot.previous_high.price;
   const bool higher_low=
      snapshot.latest_low.price>snapshot.previous_low.price;
   const bool lower_high=
      snapshot.latest_high.price<snapshot.previous_high.price;
   const bool lower_low=
      snapshot.latest_low.price<snapshot.previous_low.price;

   if(higher_high && higher_low)
   {
      snapshot.bias=V28_BIAS_BULLISH;
      snapshot.reason="H4 confirms HH and HL";
   }
   else if(lower_high && lower_low)
   {
      snapshot.bias=V28_BIAS_BEARISH;
      snapshot.reason="H4 confirms LH and LL";
   }
   else
   {
      snapshot.bias=V28_BIAS_NEUTRAL;
      snapshot.reason="H4 structure is mixed or neutral";
   }

   snapshot.reliable=true;
   return true;
}

//+------------------------------------------------------------------+
//| Read the most recent CLOSED candle close for a timeframe.        |
//+------------------------------------------------------------------+
bool V28_GetClosedBarClose(const string symbol,
                           const ENUM_TIMEFRAMES timeframe,
                           double &close_price,
                           datetime &bar_time)
{
   MqlRates rates[];
   if(!V28_LoadRates(symbol,timeframe,3,rates))
      return false;

   close_price=rates[1].close;
   bar_time=rates[1].time;
   return (close_price>0.0 && bar_time>0);
}

//+------------------------------------------------------------------+
//| Close-only break of a confirmed level; wick-only is not a BOS.   |
//+------------------------------------------------------------------+
bool V28_IsBullishCloseBreak(const string symbol,
                             const ENUM_TIMEFRAMES timeframe,
                             const double level,
                             const double atr_buffer_multiple,
                             const int atr_period,
                             bool &wick_only)
{
   wick_only=false;
   if(level<=0.0 || atr_buffer_multiple<0.0)
      return false;

   MqlRates rates[];
   if(!V28_LoadRates(symbol,timeframe,3,rates))
      return false;

   const double close_price=rates[1].close;
   const double high_price=rates[1].high;
   double threshold=level;

   if(atr_buffer_multiple>0.0)
   {
      const int handle=iATR(symbol,timeframe,atr_period);
      if(handle==INVALID_HANDLE) return false;
      const int atr_shift=(g_v29_analysis_cutoff>0 ?
         V29_GetAnalysisShift(symbol,timeframe) : 1);
      if(atr_shift<0)
      {
         IndicatorRelease(handle);
         return false;
      }
      double atr[];
      ArraySetAsSeries(atr,true);
      const int copied=CopyBuffer(handle,0,atr_shift,1,atr);
      IndicatorRelease(handle);
      if(copied!=1 || atr[0]<=0.0) return false;
      threshold+=atr_buffer_multiple*atr[0];
   }

   if(high_price>level && close_price<=level)
      wick_only=true;

   return (close_price>threshold);
}

bool V28_IsBearishCloseBreak(const string symbol,
                             const ENUM_TIMEFRAMES timeframe,
                             const double level,
                             const double atr_buffer_multiple,
                             const int atr_period,
                             bool &wick_only)
{
   wick_only=false;
   if(level<=0.0 || atr_buffer_multiple<0.0)
      return false;

   MqlRates rates[];
   if(!V28_LoadRates(symbol,timeframe,3,rates))
      return false;

   const double close_price=rates[1].close;
   const double low_price=rates[1].low;
   double threshold=level;

   if(atr_buffer_multiple>0.0)
   {
      const int handle=iATR(symbol,timeframe,atr_period);
      if(handle==INVALID_HANDLE) return false;
      const int atr_shift=(g_v29_analysis_cutoff>0 ?
         V29_GetAnalysisShift(symbol,timeframe) : 1);
      if(atr_shift<0)
      {
         IndicatorRelease(handle);
         return false;
      }
      double atr[];
      ArraySetAsSeries(atr,true);
      const int copied=CopyBuffer(handle,0,atr_shift,1,atr);
      IndicatorRelease(handle);
      if(copied!=1 || atr[0]<=0.0) return false;
      threshold-=atr_buffer_multiple*atr[0];
   }

   if(low_price<level && close_price>=level)
      wick_only=true;

   return (close_price<threshold);
}

#endif // V28_EA_STRUCTURE_ANALYSIS_MQH


//+------------------------------------------------------------------+
//| EA_H1CorrectionEngine.mqh                                        |
//| v28: H1 correction detection and end-confirmation variants A/B   |
//| Depends on EA_StructureAnalysis.mqh.                              |
//+------------------------------------------------------------------+
#ifndef V28_EA_H1_CORRECTION_ENGINE_MQH
#define V28_EA_H1_CORRECTION_ENGINE_MQH
enum V28_H1Phase
{
   V28_H1_WAIT_CORRECTION=0,
   V28_H1_WAIT_SMALL_PIVOT=1,
   V28_H1_CORRECTION_CONFIRMED=2,
   V28_H1_WAIT_B_METHOD_PIVOT=3,
   V28_H1_CORRECTION_ENDED=4,
   V28_H1_PAUSED=5
};

struct V28_H1Correction
{
   string symbol;
   V28_MarketBias reference_bias;
   V28_H1Phase phase;
   datetime wick_time;
   double wick_extreme;
   datetime correction_start_time;
   datetime choch_time;
   double choch_extreme;
   datetime correction_end_time;
   string reason;
};

void V28_ResetH1Correction(V28_H1Correction &state,
                           const string symbol,
                           const V28_MarketBias reference_bias)
{
   state.symbol=symbol;
   state.reference_bias=reference_bias;
   state.phase=V28_H1_WAIT_CORRECTION;
   state.wick_time=0;
   state.wick_extreme=0.0;
   state.correction_start_time=0;
   state.choch_time=0;
   state.choch_extreme=0.0;
   state.correction_end_time=0;
   state.reason="Waiting for H1 correction relative to its own structure";
}

// Process one CLOSED H1 candle. correction_end_method:
// 1 = close beyond latest opposing swing; 2 = CHoCH + confirmed HL/LH
bool V28_ProcessH1Correction(const string symbol,
                             const V28_MarketBias reference_bias,
                             const MqlRates &closed_bar,
                             const int pivot_size,
                             const int lookback,
                             const int correction_end_method,
                             const double end_buffer_atr,
                             const double atr_h1,
                             V28_H1Correction &state)
{
   if(symbol=="" || closed_bar.time<=0 || pivot_size<1 ||
      lookback<30 || (correction_end_method!=1 &&
      correction_end_method!=2) || end_buffer_atr<0.0 || atr_h1<=0.0)
      return false;

   if(reference_bias==V28_BIAS_NEUTRAL)
   {
      state.phase=V28_H1_PAUSED;
      state.reason="H1 structure is mixed or neutral; context only";
      return false;
   }

   if(state.symbol!=symbol || state.reference_bias!=reference_bias)
      V28_ResetH1Correction(state,symbol,reference_bias);

   if(state.phase==V28_H1_PAUSED)
      state.phase=V28_H1_WAIT_CORRECTION;

   if(state.phase==V28_H1_CORRECTION_ENDED)
      return true;

   V28_SwingPoint latest_high,previous_high,latest_low,previous_low;
   const bool have_highs=V28_GetLastTwoPivots(
      symbol,PERIOD_H1,true,pivot_size,pivot_size,lookback,
      latest_high,previous_high);
   const bool have_lows=V28_GetLastTwoPivots(
      symbol,PERIOD_H1,false,pivot_size,pivot_size,lookback,
      latest_low,previous_low);
   if(!have_highs || !have_lows)
   {
      state.reason="Insufficient confirmed H1 pivots";
      return false;
   }

   const bool bullish=(reference_bias==V28_BIAS_BULLISH);
   const double end_buffer=end_buffer_atr*atr_h1;

   if(state.phase==V28_H1_WAIT_CORRECTION)
   {
      const double opposing_level=(bullish ? latest_low.price : latest_high.price);
      const bool wick_beyond=(bullish ?
         closed_bar.low<opposing_level : closed_bar.high>opposing_level);
      const bool close_beyond=(bullish ?
         closed_bar.close<opposing_level : closed_bar.close>opposing_level);

      if(wick_beyond && close_beyond)
      {
         state.phase=V28_H1_CORRECTION_CONFIRMED;
         state.correction_start_time=closed_bar.time;
         state.reason="H1 correction confirmed by close beyond prior swing";
      }
      else if(wick_beyond)
      {
         state.phase=V28_H1_WAIT_SMALL_PIVOT;
         state.wick_time=closed_bar.time;
         state.wick_extreme=(bullish ? closed_bar.low : closed_bar.high);
         state.reason="H1 wick-only break; waiting for a new corrective pivot";
      }
      else
      {
         state.reason="No H1 correction trigger";
         return false;
      }
   }

   if(state.phase==V28_H1_WAIT_SMALL_PIVOT)
   {
      V28_SwingPoint small_pivot;
      const bool found=V28_GetLastTwoPivots(
         symbol,PERIOD_H1,!bullish,pivot_size,pivot_size,lookback,
         small_pivot,previous_low);
      if(!found || small_pivot.pivot_time<=state.wick_time ||
         small_pivot.confirmation_time>closed_bar.time)
      {
         state.reason="Waiting for confirmed small H1 corrective pivot";
         return false;
      }

      const bool broke=(bullish ?
         closed_bar.close<small_pivot.price :
         closed_bar.close>small_pivot.price);
      if(!broke)
      {
         state.reason="Corrective pivot confirmed; waiting for close through it";
         return false;
      }

      state.phase=V28_H1_CORRECTION_CONFIRMED;
      state.correction_start_time=closed_bar.time;
      state.reason="H1 correction confirmed after wick-only break";
   }

   if(state.phase==V28_H1_CORRECTION_CONFIRMED)
   {
      if(correction_end_method==1)
      {
         const double threshold=(bullish ?
            latest_high.price+end_buffer :
            latest_low.price-end_buffer);
         const bool ended=(bullish ?
            closed_bar.close>threshold :
            closed_bar.close<threshold);

         if(ended)
         {
            state.phase=V28_H1_CORRECTION_ENDED;
            state.correction_end_time=closed_bar.time;
            state.reason="H1 correction ended by method A close confirmation";
            return true;
         }
         state.reason="Correction confirmed; waiting for method A end";
         return false;
      }

      const double choch_level=(bullish ? latest_high.price : latest_low.price);
      const bool choch=(bullish ?
         closed_bar.close>choch_level+end_buffer :
         closed_bar.close<choch_level-end_buffer);

      if(choch)
      {
         state.phase=V28_H1_WAIT_B_METHOD_PIVOT;
         state.choch_time=closed_bar.time;
         state.choch_extreme=(bullish ? closed_bar.high : closed_bar.low);
         state.reason="H1 CHoCH recorded; waiting for confirmed HL/LH";
      }
      else
      {
         state.reason="Correction confirmed; waiting for method B CHoCH";
      }
      return false;
   }

   if(state.phase==V28_H1_WAIT_B_METHOD_PIVOT)
   {
      V28_SwingPoint corrective_pivot,previous_opposing_pivot;
      const bool found=V28_GetLastTwoPivots(
         symbol,PERIOD_H1,!bullish,pivot_size,pivot_size,lookback,
         corrective_pivot,previous_opposing_pivot);

      if(!found || corrective_pivot.pivot_time<=state.choch_time ||
         corrective_pivot.confirmation_time>closed_bar.time)
      {
         state.reason="Method B: waiting for confirmed HL/LH after CHoCH";
         return false;
      }

      // Method B requires a genuine higher low in bullish context or
      // lower high in bearish context, not merely any new pivot.
      const bool valid_corrective_structure=(bullish ?
         corrective_pivot.price>previous_opposing_pivot.price :
         corrective_pivot.price<previous_opposing_pivot.price);
      if(!valid_corrective_structure)
      {
         state.reason="Method B pivot is not a valid HL/LH";
         return false;
      }

      // The pivot must remain intact until a later close breaks the
      // extreme reached on the CHoCH candle.
      const bool ended=(bullish ?
         closed_bar.close>state.choch_extreme :
         closed_bar.close<state.choch_extreme);

      if(ended && closed_bar.time>corrective_pivot.confirmation_time)
      {
         state.phase=V28_H1_CORRECTION_ENDED;
         state.correction_end_time=closed_bar.time;
         state.reason="H1 correction ended by method B CHoCH + HL/LH";
         return true;
      }

      state.reason="Method B pivot confirmed; waiting for CHoCH extreme break";
      return false;
   }

   return false;
}

#endif // V28_EA_H1_CORRECTION_ENGINE_MQH


//+------------------------------------------------------------------+
//| EA_M30SetupEngine.mqh                                            |
//| v28: M30 BOS, post-wick confirmation, retest and invalidation    |
//| Depends on EA_StructureAnalysis.mqh.                              |
//+------------------------------------------------------------------+
#ifndef V28_EA_M30_SETUP_ENGINE_MQH
#define V28_EA_M30_SETUP_ENGINE_MQH
enum V28_M30Phase
{
   V28_M30_IDLE=0,
   V28_M30_POST_WICK=1,
   V28_M30_WAIT_RETEST=2,
   V28_M30_WAIT_RETEST_CONFIRM=3,
   V28_M30_CONFIRMED=4,
   V28_M30_INVALID=5,
   V28_M30_EXPIRED=6,
   V28_M30_WAIT_M5_OPTIONAL_RETEST=7
};

struct V28_M30Setup
{
   string symbol;
   ulong setup_id;
   int direction;
   V28_M30Phase phase;
   datetime bos_confirmation_time;
   datetime timer_start_time;
   datetime first_retest_time;
   datetime confirmation_time;
   datetime expiry_time;
   datetime wick_time;
   double bos_level;
   double protected_swing;
   double wick_extreme;
   double retest_zone_low;
   double retest_zone_high;
   int retest_confirmation_mode;
   bool first_contact_on_time;
   string reason;
};

// Find the newest confirmed pivot of a given type after a time.
bool V28_FindPivotAfter(const string symbol,
                        const ENUM_TIMEFRAMES timeframe,
                        const bool want_high,
                        const datetime after_time,
                        const int left_bars,
                        const int right_bars,
                        const int lookback,
                        V28_SwingPoint &point)
{
   MqlRates rates[];
   if(!V28_LoadRates(symbol,timeframe,lookback,rates))
      return false;

   for(int shift=right_bars+1;
       shift<=ArraySize(rates)-left_bars-1;shift++)
   {
      const bool pivot=(want_high ?
         V28_IsPivotHigh(rates,shift,left_bars,right_bars) :
         V28_IsPivotLow(rates,shift,left_bars,right_bars));
      if(!pivot) continue;

      if(rates[shift].time<=after_time)
         continue;

      point.is_high=want_high;
      point.shift=shift;
      point.pivot_time=rates[shift].time;
      point.confirmation_time=
         rates[shift-right_bars].time+PeriodSeconds(timeframe);
      point.price=(want_high ? rates[shift].high : rates[shift].low);
      return true;
   }
   return false;
}

// Find the newest confirmed pivot of one type strictly before a time.
bool V28_FindPivotBefore(const string symbol,
                         const ENUM_TIMEFRAMES timeframe,
                         const bool want_high,
                         const datetime before_time,
                         const int left_bars,
                         const int right_bars,
                         const int lookback,
                         V28_SwingPoint &point)
{
   MqlRates rates[];
   if(!V28_LoadRates(symbol,timeframe,lookback,rates))
      return false;

   for(int shift=right_bars+1;
       shift<=ArraySize(rates)-left_bars-1;shift++)
   {
      const bool pivot=(want_high ?
         V28_IsPivotHigh(rates,shift,left_bars,right_bars) :
         V28_IsPivotLow(rates,shift,left_bars,right_bars));
      if(!pivot) continue;

      if(rates[shift].time>=before_time)
         continue;

      point.is_high=want_high;
      point.shift=shift;
      point.pivot_time=rates[shift].time;
      point.confirmation_time=
         rates[shift-right_bars].time+PeriodSeconds(timeframe);
      point.price=(want_high ? rates[shift].high : rates[shift].low);
      return true;
   }
   return false;
}

void V28_ResetM30Setup(V28_M30Setup &setup,const string symbol)
{
   setup.symbol=symbol;
   setup.setup_id=0;
   setup.direction=0;
   setup.phase=V28_M30_IDLE;
   setup.bos_confirmation_time=0;
   setup.timer_start_time=0;
   setup.first_retest_time=0;
   setup.confirmation_time=0;
   setup.expiry_time=0;
   setup.wick_time=0;
   setup.bos_level=0.0;
   setup.protected_swing=0.0;
   setup.wick_extreme=0.0;
   setup.retest_zone_low=0.0;
   setup.retest_zone_high=0.0;
   setup.retest_confirmation_mode=1;
   setup.first_contact_on_time=false;
   setup.reason="No active M30 setup";
}

uint V28_M30SymbolHash(const string symbol)
{
   uint hash=2166136261;
   for(int i=0;i<StringLen(symbol);i++)
   {
      hash^=(uint)StringGetCharacter(symbol,i);
      hash*=16777619;
   }
   return hash;
}

ulong V28_MakeSetupId(const string symbol,const datetime confirmation_time)
{
   // Timestamp seconds plus a stable symbol hash; stays exactly
   // representable as a double for persistence during this era.
   return (ulong)confirmation_time*1000+
          (ulong)(V28_M30SymbolHash(symbol)%1000);
}

// Start a new M30 setup after a direct close BOS.
bool V28_StartDirectM30Setup(const string symbol,
                             const int direction,
                             const double bos_level,
                             const double protected_swing,
                             const datetime confirmation_time,
                             const int retest_expiry_bars,
                             const double retest_tolerance_price,
                             const int retest_confirmation_mode,
                             V28_M30Setup &setup)
{
   if(symbol=="" || (direction!=1 && direction!=-1) ||
      bos_level<=0.0 || protected_swing<=0.0 ||
      confirmation_time<=0 || retest_expiry_bars<1 ||
      retest_tolerance_price<0.0)
      return false;

   setup.symbol=symbol;
   setup.setup_id=V28_MakeSetupId(symbol,confirmation_time)+(direction>0 ? 1 : 2);
   setup.direction=direction;
   setup.phase=V28_M30_WAIT_M5_OPTIONAL_RETEST;
   setup.bos_confirmation_time=confirmation_time;
   setup.timer_start_time=confirmation_time;
   setup.first_retest_time=0;
   setup.confirmation_time=0;
   setup.expiry_time=confirmation_time+
      (datetime)(retest_expiry_bars*PeriodSeconds(PERIOD_M30));
   setup.wick_time=0;
   setup.bos_level=bos_level;
   setup.protected_swing=protected_swing;
   setup.wick_extreme=0.0;
   setup.retest_zone_low=bos_level-retest_tolerance_price;
   setup.retest_zone_high=bos_level+retest_tolerance_price;
   setup.retest_confirmation_mode=retest_confirmation_mode;
   setup.first_contact_on_time=false;
   setup.reason="M30 close BOS confirmed; M5 active, retest optional";
   return true;
}

// Record a wick-only break. It is not a BOS and cannot create an entry.
bool V28_StartM30PostWick(const string symbol,
                          const int direction,
                          const double broken_level,
                          const double wick_extreme,
                          const datetime wick_close_time,
                          const int post_wick_expiry_bars,
                          V28_M30Setup &setup)
{
   if(symbol=="" || (direction!=1 && direction!=-1) ||
      broken_level<=0.0 || wick_extreme<=0.0 ||
      wick_close_time<=0 || post_wick_expiry_bars<1)
      return false;

   V28_ResetM30Setup(setup,symbol);
   setup.direction=direction;
   setup.phase=V28_M30_POST_WICK;
   setup.wick_time=wick_close_time;
   setup.timer_start_time=wick_close_time;
   setup.expiry_time=wick_close_time+
      (datetime)(post_wick_expiry_bars*PeriodSeconds(PERIOD_M30));
   setup.bos_level=broken_level;
   setup.wick_extreme=wick_extreme;
   setup.reason="Wick-only break; waiting for confirmed corrective pivot";
   return true;
}

// Confirm a post-wick branch only after a corrective pivot and a
// subsequent close through the intervening confirmed swing.
bool V28_TryConfirmPostWick(const string symbol,
                            const int pivot_left,
                            const int pivot_right,
                            const int lookback,
                            const int retest_expiry_bars,
                            const double retest_tolerance_price,
                            const int retest_confirmation_mode,
                            const datetime closed_bar_time,
                            const double closed_bar_close,
                            V28_M30Setup &setup)
{
   if(setup.phase!=V28_M30_POST_WICK ||
      closed_bar_time<=setup.wick_time)
      return false;

   if(closed_bar_time>setup.expiry_time)
   {
      setup.phase=V28_M30_EXPIRED;
      setup.reason="Post-wick confirmation window expired";
      return false;
   }

   V28_SwingPoint corrective_pivot;
   V28_SwingPoint intervening_pivot;

   if(setup.direction==1)
   {
      if(!V28_FindPivotAfter(symbol,PERIOD_M30,false,setup.wick_time,
                             pivot_left,pivot_right,lookback,
                             corrective_pivot))
         return false;
      if(corrective_pivot.confirmation_time>closed_bar_time)
         return false;
      if(!V28_FindPivotBefore(symbol,PERIOD_M30,true,
                              corrective_pivot.pivot_time,
                              pivot_left,pivot_right,lookback,
                              intervening_pivot))
         return false;
      if(intervening_pivot.pivot_time<=setup.wick_time ||
         closed_bar_close<=intervening_pivot.price)
         return false;

      return V28_StartDirectM30Setup(
         symbol,1,intervening_pivot.price,corrective_pivot.price,
         closed_bar_time,retest_expiry_bars,retest_tolerance_price,
         retest_confirmation_mode,setup);
   }
   else
   {
      if(!V28_FindPivotAfter(symbol,PERIOD_M30,true,setup.wick_time,
                             pivot_left,pivot_right,lookback,
                             corrective_pivot))
         return false;
      if(corrective_pivot.confirmation_time>closed_bar_time)
         return false;
      if(!V28_FindPivotBefore(symbol,PERIOD_M30,false,
                              corrective_pivot.pivot_time,
                              pivot_left,pivot_right,lookback,
                              intervening_pivot))
         return false;
      if(intervening_pivot.pivot_time<=setup.wick_time ||
         closed_bar_close>=intervening_pivot.price)
         return false;

      return V28_StartDirectM30Setup(
         symbol,-1,intervening_pivot.price,corrective_pivot.price,
         closed_bar_time,retest_expiry_bars,retest_tolerance_price,
         retest_confirmation_mode,setup);
   }
}

// Process one CLOSED M30 candle against the active setup.
bool V28_ProcessM30Retest(const string symbol,
                          const MqlRates &closed_bar,
                          const double atr_value,
                          const double protected_invalidation_buffer,
                          V28_M30Setup &setup)
{
   if(setup.symbol!=symbol ||
      (setup.phase!=V28_M30_WAIT_RETEST &&
       setup.phase!=V28_M30_WAIT_RETEST_CONFIRM &&
       setup.phase!=V28_M30_WAIT_M5_OPTIONAL_RETEST))
      return false;

   if(atr_value<=0.0 || protected_invalidation_buffer<0.0 ||
      setup.retest_zone_low<=0.0 ||
      setup.retest_zone_high<setup.retest_zone_low)
   {
      setup.reason="Invalid ATR or retest parameters";
      return false;
   }

   // Invalidation is a CLOSE beyond the protected opposite swing.
   const double invalidation_distance=
      protected_invalidation_buffer*atr_value;
   if(setup.direction==1 &&
      closed_bar.close<setup.protected_swing-invalidation_distance)
   {
      setup.phase=V28_M30_INVALID;
      setup.reason="M30 close invalidated protected bullish swing";
      return false;
   }
   if(setup.direction==-1 &&
      closed_bar.close>setup.protected_swing+invalidation_distance)
   {
      setup.phase=V28_M30_INVALID;
      setup.reason="M30 close invalidated protected bearish swing";
      return false;
   }

   if(setup.first_retest_time==0)
   {
      // Once the optional retest window expires, a late touch is ignored;
      // the confirmed M30 BOS remains eligible for a fresh M5 trigger.
      if(setup.phase==V28_M30_WAIT_M5_OPTIONAL_RETEST &&
         closed_bar.time+PeriodSeconds(PERIOD_M30)>setup.expiry_time)
      {
         setup.reason="Optional retest window elapsed; M5 monitoring remains active";
         return false;
      }

      // The retest zone is frozen when BOS is confirmed. The caller
      // supplies exact-touch / 0.10 ATR / 0.20 ATR tolerance then.
      const bool touched=(closed_bar.low<=setup.retest_zone_high &&
                          closed_bar.high>=setup.retest_zone_low);
      if(touched)
      {
         setup.first_retest_time=closed_bar.time;
         setup.first_contact_on_time=
            (closed_bar.time+PeriodSeconds(PERIOD_M30)<=setup.expiry_time);
         if(!setup.first_contact_on_time)
         {
            setup.phase=V28_M30_EXPIRED;
            setup.reason="First retest occurred after expiry";
            return false;
         }
         if(setup.phase!=V28_M30_WAIT_M5_OPTIONAL_RETEST)
            setup.phase=V28_M30_WAIT_RETEST_CONFIRM;
         setup.reason="On-time first retest recorded; awaiting M30 confirmation while M5 remains active";
      }
      else if(closed_bar.time+PeriodSeconds(PERIOD_M30)>setup.expiry_time)
      {
         if(setup.phase==V28_M30_WAIT_M5_OPTIONAL_RETEST)
         {
            setup.reason="Optional retest window elapsed; M5 monitoring remains active";
            return false;
         }
         setup.phase=V28_M30_EXPIRED;
         setup.reason="No retest before configured expiry";
         return false;
      }
      return false;
   }

   // Once first contact occurred on time, confirmation may complete
   // after the timer expiry, provided protected structure remains valid.
   // Mode 1: rejection candle closes back in BOS direction.
   if(setup.retest_confirmation_mode==1)
   {
      if(setup.direction==1 &&
         closed_bar.close>setup.bos_level &&
         closed_bar.close>closed_bar.open)
      {
         setup.phase=V28_M30_CONFIRMED;
         setup.confirmation_time=closed_bar.time+PeriodSeconds(PERIOD_M30);
         setup.reason="Bullish retest rejection confirmed by M30 close";
         return true;
      }
      if(setup.direction==-1 &&
         closed_bar.close<setup.bos_level &&
         closed_bar.close<closed_bar.open)
      {
         setup.phase=V28_M30_CONFIRMED;
         setup.confirmation_time=closed_bar.time+PeriodSeconds(PERIOD_M30);
         setup.reason="Bearish retest rejection confirmed by M30 close";
         return true;
      }
   }
   // Mode 2: after first retest, require a newly confirmed small swing
   // and then a later M30 close beyond that swing. No retroactive break.
   else if(setup.retest_confirmation_mode==2)
   {
      V28_SwingPoint small_swing;
      const bool want_high=(setup.direction==1);
      if(V28_FindPivotAfter(symbol,PERIOD_M30,want_high,
                            setup.first_retest_time,2,2,120,small_swing) &&
         small_swing.confirmation_time<=closed_bar.time &&
         closed_bar.time>small_swing.confirmation_time)
      {
         const bool broken=(setup.direction==1 ?
            closed_bar.close>small_swing.price :
            closed_bar.close<small_swing.price);
         if(broken)
         {
            setup.phase=V28_M30_CONFIRMED;
            setup.confirmation_time=closed_bar.time+PeriodSeconds(PERIOD_M30);
            setup.reason=(setup.direction==1 ?
               "Bullish retest confirmed by close beyond new M30 swing high" :
               "Bearish retest confirmed by close beyond new M30 swing low");
            return true;
         }
      }
   }
   else
   {
      setup.reason="Unsupported M30 retest confirmation mode";
      return false;
   }

   return false;
}

#endif // V28_EA_M30_SETUP_ENGINE_MQH


//+------------------------------------------------------------------+
//| EA_M5TriggerEngine.mqh                                           |
//| v28: strict 3/3 M5 trigger state and structural stop calculation |
//| Depends on EA_StructureAnalysis.mqh.                              |
//+------------------------------------------------------------------+
#ifndef V28_EA_M5_TRIGGER_ENGINE_MQH
#define V28_EA_M5_TRIGGER_ENGINE_MQH
enum V28_M5State
{
   V28_M5_INACTIVE=0,
   V28_M5_WAIT_STRUCTURE=1,
   V28_M5_WATCH_BREAK=2,
   V28_M5_POST_WICK=3,
   V28_M5_SIGNAL_CONFIRMED=4,
   V28_M5_CANCELLED=5
};

struct V28_M5Trigger
{
   string symbol;
   ulong m5_setup_id;
   int direction;
   V28_M5State state;
   datetime activation_time;
   datetime last_processed_bar;
   datetime pivot_reference_time;
   double pivot_reference_price;
   int pivot_reference_type;
   datetime wick_time;
   double wick_extreme;
   double wick_range_ratio;
   double reclaim_atr;
   datetime corrective_pivot_time;
   double corrective_pivot_price;
   datetime signal_time;
   double signal_close;
   double trigger_level;
   string reason;
};

// Independent durable M5 lifecycle. This record is deliberately separate
// from V28_PersistedSetup: M5 identifiers and execution progress must not
// depend on an M30 setup identifier or M30 persistence namespace.
struct V29_M5PersistentState
{
   string symbol;
   ulong m5_setup_id;
   int direction;
   int trigger_state;
   datetime created_at;
   datetime activation_time;
   datetime expires_at;
   datetime pivot_reference_time;
   double pivot_reference_price;
   int pivot_reference_type;
   datetime sweep_time;
   double sweep_extreme;
   double wick_range_ratio;
   double reclaim_atr;
   datetime corrective_pivot_time;
   double corrective_pivot_price;
   datetime last_processed_bar;
   datetime signal_time;
   double signal_close;
   double trigger_level;
   datetime consumed_signal_time;
   int entry_status;
   int entry_count;
   datetime pending_entry_signal_time;
   long revision;
};

// M5 state storage uses a dedicated filename and lock namespace per
// symbol/direction. The generic atomic-record envelope supplies checksum,
// temporary-file write, flush, verification and atomic replacement.
string V29_M5StateFileName(const string symbol,const int direction)
{
   if(direction!=V28_SETUP_BUY && direction!=V28_SETUP_SELL) return "";
   return V29_StateFileName("M5STATE",symbol,
      (direction==V28_SETUP_BUY ? "BUY_V1" : "SELL_V1"));
}

string V29_M5StateLockBase(const string symbol,const int direction)
{
   return V28_SetupKey(symbol,
      StringFormat("M5STATE.V1.%d",direction));
}

bool V29_SaveM5PersistentState(V29_M5PersistentState &state)
{
   if(state.symbol=="" || state.m5_setup_id==0 ||
      (double)state.m5_setup_id>9007199254740991.0 ||
      (state.direction!=V28_SETUP_BUY && state.direction!=V28_SETUP_SELL) ||
      state.trigger_state<V28_M5_INACTIVE ||
      state.trigger_state>V28_M5_CANCELLED ||
      state.created_at<=0 || state.activation_time<=0 ||
      state.expires_at<=state.activation_time ||
      state.pivot_reference_time<0 || state.pivot_reference_price<0.0 ||
      (state.pivot_reference_type!=-1 && state.pivot_reference_type!=0 &&
       state.pivot_reference_type!=1 && state.pivot_reference_type!=2) ||
      state.sweep_time<0 || state.sweep_extreme<0.0 ||
      state.wick_range_ratio<0.0 || state.reclaim_atr<0.0 ||
      state.corrective_pivot_time<0 || state.corrective_pivot_price<0.0 ||
      state.last_processed_bar<0 || state.signal_time<0 ||
      state.signal_close<0.0 || state.trigger_level<0.0 ||
      state.consumed_signal_time<0 ||
      state.entry_status<V28_ENTRY_UNPROCESSED ||
      state.entry_status>V28_ENTRY_EXPIRED ||
      state.entry_count<0 || state.pending_entry_signal_time<0)
      return false;

   const string lock_base=V29_M5StateLockBase(state.symbol,state.direction);
   double lease_value=0.0;
   if(!V28_AcquireSetupWriteLock(lock_base,lease_value))
      return false;

   V29_M5PersistentState current;
   const int current_status=V29_LoadM5PersistentState(
      state.symbol,state.direction,current);
   if(current_status<0)
   {
      V28_ReleaseSetupWriteLock(lock_base,lease_value);
      return false;
   }
   if(current_status==1)
   {
      const bool current_terminal=
         (current.trigger_state==V28_M5_CANCELLED);
      const bool incoming_terminal=
         (state.trigger_state==V28_M5_CANCELLED);
      const bool setup_id_regression=
         (current.m5_setup_id!=state.m5_setup_id &&
          current.created_at>=state.created_at);
      const bool unresolved_entry_regression=
         (current.entry_status==V28_ENTRY_IN_PROGRESS &&
          state.entry_status!=V28_ENTRY_IN_PROGRESS &&
          state.consumed_signal_time<=current.consumed_signal_time &&
          state.entry_status!=V28_ENTRY_REJECTED &&
          state.entry_status!=V28_ENTRY_CANCELLED &&
          state.entry_status!=V28_ENTRY_EXPIRED);
      const bool signal_state_regression=
         (current.signal_time>0 &&
          state.signal_time<current.signal_time &&
          state.consumed_signal_time<=current.consumed_signal_time);
      if(setup_id_regression ||
         (current.m5_setup_id==state.m5_setup_id &&
          (state.last_processed_bar<current.last_processed_bar ||
           state.consumed_signal_time<current.consumed_signal_time ||
           state.entry_count<current.entry_count ||
           unresolved_entry_regression ||
           signal_state_regression ||
           (current_terminal && !incoming_terminal))))
      {
         V28_ReleaseSetupWriteLock(lock_base,lease_value);
         PrintFormat("V29 M5 state write rejected as stale/regressive | direction=%d | current_id=%I64u | incoming_id=%I64u | current_bar=%I64d | incoming_bar=%I64d | current_status=%d | incoming_status=%d",
            state.direction,current.m5_setup_id,state.m5_setup_id,
            (long)current.last_processed_bar,(long)state.last_processed_bar,
            current.entry_status,state.entry_status);
         return false;
      }
   }

   state.revision=(long)TimeLocal()*1000000+
                  (long)(GetMicrosecondCount()%1000000);
   const string body=StringFormat(
      "%s|%I64u|%d|%d|%I64d|%I64d|%I64d|%I64d|%.17g|%d|%I64d|%.17g|%.17g|%.17g|%I64d|%.17g|%I64d|%I64d|%.17g|%.17g|%I64d|%d|%d|%I64d|%I64d",
      state.symbol,state.m5_setup_id,state.direction,state.trigger_state,
      (long)state.created_at,(long)state.activation_time,(long)state.expires_at,
      (long)state.pivot_reference_time,state.pivot_reference_price,
      state.pivot_reference_type,(long)state.sweep_time,state.sweep_extreme,
      state.wick_range_ratio,state.reclaim_atr,
      (long)state.corrective_pivot_time,state.corrective_pivot_price,
      (long)state.last_processed_bar,(long)state.signal_time,
      state.signal_close,state.trigger_level,(long)state.consumed_signal_time,
      state.entry_status,state.entry_count,
      (long)state.pending_entry_signal_time,state.revision);
   const bool saved=V29_WriteAtomicRecord(
      V29_M5StateFileName(state.symbol,state.direction),body);
   V28_ReleaseSetupWriteLock(lock_base,lease_value);
   return saved;
}

// Return 1=loaded, 0=absent, -1=corrupt or identity mismatch.
int V29_LoadM5PersistentState(const string symbol,
                              const int direction,
                              V29_M5PersistentState &state)
{
   if(symbol=="" ||
      (direction!=V28_SETUP_BUY && direction!=V28_SETUP_SELL))
      return -1;
   string body;
   const int status=V29_ReadAtomicRecord(
      V29_M5StateFileName(symbol,direction),body);
   if(status!=1) return status;

   string f[];
   if(StringSplit(body,'|',f)!=25 || f[0]!=symbol ||
      (int)StringToInteger(f[2])!=direction)
   {
      g_v29_persistence_corrupt=true;
      g_v29_persistence_reason="M5 persistent state identity/schema mismatch";
      return -1;
   }
   state.symbol=f[0];
   state.m5_setup_id=(ulong)StringToInteger(f[1]);
   state.direction=(int)StringToInteger(f[2]);
   state.trigger_state=(int)StringToInteger(f[3]);
   state.created_at=(datetime)StringToInteger(f[4]);
   state.activation_time=(datetime)StringToInteger(f[5]);
   state.expires_at=(datetime)StringToInteger(f[6]);
   state.pivot_reference_time=(datetime)StringToInteger(f[7]);
   state.pivot_reference_price=StringToDouble(f[8]);
   state.pivot_reference_type=(int)StringToInteger(f[9]);
   state.sweep_time=(datetime)StringToInteger(f[10]);
   state.sweep_extreme=StringToDouble(f[11]);
   state.wick_range_ratio=StringToDouble(f[12]);
   state.reclaim_atr=StringToDouble(f[13]);
   state.corrective_pivot_time=(datetime)StringToInteger(f[14]);
   state.corrective_pivot_price=StringToDouble(f[15]);
   state.last_processed_bar=(datetime)StringToInteger(f[16]);
   state.signal_time=(datetime)StringToInteger(f[17]);
   state.signal_close=StringToDouble(f[18]);
   state.trigger_level=StringToDouble(f[19]);
   state.consumed_signal_time=(datetime)StringToInteger(f[20]);
   state.entry_status=(int)StringToInteger(f[21]);
   state.entry_count=(int)StringToInteger(f[22]);
   state.pending_entry_signal_time=(datetime)StringToInteger(f[23]);
   state.revision=(long)StringToInteger(f[24]);

   if(state.m5_setup_id==0 ||
      (double)state.m5_setup_id>9007199254740991.0 ||
      state.trigger_state<V28_M5_INACTIVE ||
      state.trigger_state>V28_M5_CANCELLED ||
      state.created_at<=0 || state.activation_time<=0 ||
      state.expires_at<=state.activation_time ||
      state.pivot_reference_time<0 || state.pivot_reference_price<0.0 ||
      (state.pivot_reference_type!=-1 && state.pivot_reference_type!=0 &&
       state.pivot_reference_type!=1 && state.pivot_reference_type!=2) ||
      state.sweep_time<0 || state.sweep_extreme<0.0 ||
      state.wick_range_ratio<0.0 || state.reclaim_atr<0.0 ||
      state.corrective_pivot_time<0 || state.corrective_pivot_price<0.0 ||
      state.last_processed_bar<0 || state.signal_time<0 ||
      state.signal_close<0.0 || state.trigger_level<0.0 ||
      state.consumed_signal_time<0 ||
      state.entry_status<V28_ENTRY_UNPROCESSED ||
      state.entry_status>V28_ENTRY_EXPIRED ||
      state.entry_count<0 || state.pending_entry_signal_time<0 ||
      state.revision<=0)
   {
      g_v29_persistence_corrupt=true;
      g_v29_persistence_reason="M5 persistent state failed semantic validation";
      return -1;
   }
   return 1;
}

ulong V29_CreateM5SetupId(const datetime activation_time,const int direction)
{
   if(activation_time<=0 ||
      (direction!=V28_SETUP_BUY && direction!=V28_SETUP_SELL))
      return 0;
   const ulong base=(ulong)activation_time*1000000;
   return base+(direction==V28_SETUP_BUY ? 1 : 2);
}

void V29_M5TriggerToPersistent(const V28_M5Trigger &trigger,
                               const int entry_status,
                               const int entry_count,
                               const datetime consumed_signal_time,
                               const datetime pending_signal_time,
                               V29_M5PersistentState &state)
{
   state.symbol=trigger.symbol;
   state.m5_setup_id=trigger.m5_setup_id;
   state.direction=trigger.direction;
   state.trigger_state=(int)trigger.state;
   state.created_at=trigger.activation_time;
   state.activation_time=trigger.activation_time;
   const int expiry_bars=(InpM5TriggerExpiryMode==V29_M5_EXPIRY_012_BARS ?
      InpM5TriggerExpiryBars_012 :
      (InpM5TriggerExpiryMode==V29_M5_EXPIRY_036_BARS ?
       InpM5TriggerExpiryBars_036 : InpM5TriggerExpiryBars_024));
   state.expires_at=trigger.activation_time+
      (datetime)(expiry_bars*PeriodSeconds(PERIOD_M5));
   state.pivot_reference_time=trigger.pivot_reference_time;
   state.pivot_reference_price=trigger.pivot_reference_price;
   state.pivot_reference_type=trigger.pivot_reference_type;
   state.sweep_time=trigger.wick_time;
   state.sweep_extreme=trigger.wick_extreme;
   state.wick_range_ratio=trigger.wick_range_ratio;
   state.reclaim_atr=trigger.reclaim_atr;
   state.corrective_pivot_time=trigger.corrective_pivot_time;
   state.corrective_pivot_price=trigger.corrective_pivot_price;
   state.last_processed_bar=trigger.last_processed_bar;
   state.signal_time=trigger.signal_time;
   state.signal_close=trigger.signal_close;
   state.trigger_level=trigger.trigger_level;
   state.consumed_signal_time=consumed_signal_time;
   state.entry_status=entry_status;
   state.entry_count=entry_count;
   state.pending_entry_signal_time=pending_signal_time;
}

void V29_PersistentToM5Trigger(const V29_M5PersistentState &state,
                               V28_M5Trigger &trigger)
{
   trigger.symbol=state.symbol;
   trigger.m5_setup_id=state.m5_setup_id;
   trigger.direction=state.direction;
   trigger.state=(V28_M5State)state.trigger_state;
   trigger.activation_time=state.activation_time;
   trigger.last_processed_bar=state.last_processed_bar;
   trigger.pivot_reference_time=state.pivot_reference_time;
   trigger.pivot_reference_price=state.pivot_reference_price;
   trigger.pivot_reference_type=state.pivot_reference_type;
   trigger.wick_time=state.sweep_time;
   trigger.wick_extreme=state.sweep_extreme;
   trigger.wick_range_ratio=state.wick_range_ratio;
   trigger.reclaim_atr=state.reclaim_atr;
   trigger.corrective_pivot_time=state.corrective_pivot_time;
   trigger.corrective_pivot_price=state.corrective_pivot_price;
   trigger.signal_time=state.signal_time;
   trigger.signal_close=state.signal_close;
   trigger.trigger_level=state.trigger_level;
   trigger.reason="Restored independent M5 state";
}

bool V29_SaveM5TriggerSnapshot(const V28_M5Trigger &trigger,
                               const int entry_status,
                               const int entry_count,
                               const datetime consumed_signal_time,
                               const datetime pending_signal_time)
{
   if(trigger.m5_setup_id==0 || trigger.activation_time<=0)
      return false;
   V29_M5PersistentState state;
   V29_M5TriggerToPersistent(trigger,entry_status,entry_count,
      consumed_signal_time,pending_signal_time,state);
   return V29_SaveM5PersistentState(state);
}

int V29_RestoreM5TriggerSnapshot(const string symbol,
                                 const int direction,
                                 V28_M5Trigger &trigger,
                                 int &entry_status,
                                 int &entry_count,
                                 datetime &consumed_signal_time,
                                 datetime &pending_signal_time)
{
   V29_M5PersistentState state;
   const int status=V29_LoadM5PersistentState(symbol,direction,state);
   if(status!=1) return status;
   V29_PersistentToM5Trigger(state,trigger);
   entry_status=state.entry_status;
   entry_count=state.entry_count;
   consumed_signal_time=state.consumed_signal_time;
   pending_signal_time=state.pending_entry_signal_time;
   return 1;
}


void V28_ResetM5Trigger(V28_M5Trigger &trigger,
                        const string symbol,
                        const ulong m5_setup_id,
                        const int direction,
                        const datetime activation_time)
{
   trigger.symbol=symbol;
   trigger.m5_setup_id=m5_setup_id;
   trigger.direction=direction;
   trigger.state=V28_M5_WAIT_STRUCTURE;
   trigger.activation_time=activation_time;
   trigger.last_processed_bar=0;
   trigger.pivot_reference_time=0;
   trigger.pivot_reference_price=0.0;
   trigger.pivot_reference_type=0;
   trigger.wick_time=0;
   trigger.wick_range_ratio=0.0;
   trigger.reclaim_atr=0.0;
   trigger.wick_extreme=0.0;
   trigger.corrective_pivot_time=0;
   trigger.corrective_pivot_price=0.0;
   trigger.signal_time=0;
   trigger.signal_close=0.0;
   trigger.trigger_level=0.0;
   trigger.reason="Waiting for a fresh confirmed M5 structure";
}

// Confirm whether a newly confirmed pivot was already broken during
// its right-side confirmation bars. Such a pivot is consumed.
bool V28_M5_PivotConsumed(const string symbol,
                          const bool pivot_is_high,
                          const double pivot_price,
                          const int pivot_shift,
                          const int right_bars,
                          const int lookback)
{
   MqlRates rates[];
   if(!V28_LoadRates(symbol,PERIOD_M5,lookback,rates))
      return true;

   // Only inspect the right-side candles that confirmed this pivot.
   // Later candles are allowed to generate the actual breakout signal.
   for(int shift=pivot_shift-right_bars;
       shift<=pivot_shift-1;shift++)
   {
      if(shift<1 || shift>=ArraySize(rates))
         return true;
      if(pivot_is_high && rates[shift].close>pivot_price)
         return true;
      if(!pivot_is_high && rates[shift].close<pivot_price)
         return true;
   }
   return false;
}

// Return the latest M5 pivot that was fully confirmed by a specified
// time. A single pivot is sufficient for a breakout/sweep reference; do not
// unnecessarily require two pivots or reject an older valid pivot because a
// newer candidate is not yet confirmed.
bool V28_M5_GetLatestPivot(const string symbol,
                           const bool want_high,
                           const int pivot_size,
                           const int lookback,
                           const datetime known_by,
                           V28_SwingPoint &pivot)
{
   if(symbol=="" || pivot_size<1 || lookback<30 || known_by<=0)
      return false;

   MqlRates rates[];
   if(!V28_LoadRates(symbol,PERIOD_M5,lookback,rates))
      return false;

   const int last_shift=ArraySize(rates)-pivot_size-1;
   for(int shift=pivot_size+1;shift<=last_shift;shift++)
   {
      const bool is_pivot=(want_high ?
         V28_IsPivotHigh(rates,shift,pivot_size,pivot_size) :
         V28_IsPivotLow(rates,shift,pivot_size,pivot_size));
      if(!is_pivot)
         continue;

      const datetime confirmation_time=
         rates[shift-pivot_size].time+PeriodSeconds(PERIOD_M5);
      if(confirmation_time<=0 || confirmation_time>known_by)
         continue;

      pivot.is_high=want_high;
      pivot.shift=shift;
      pivot.pivot_time=rates[shift].time;
      pivot.confirmation_time=confirmation_time;
      pivot.price=(want_high ? rates[shift].high : rates[shift].low);
      return true;
   }
   return false;
}

// Return the latest two pivots that were both confirmed by known_by.
// Used by the post-sweep HL/LH test to avoid treating an unconfirmed newest
// candidate as if no earlier confirmed structure existed.
bool V28_M5_GetLastTwoPivotsConfirmedAt(const string symbol,
                                        const bool want_high,
                                        const int pivot_size,
                                        const int lookback,
                                        const datetime known_by,
                                        V28_SwingPoint &latest,
                                        V28_SwingPoint &previous)
{
   if(symbol=="" || pivot_size<1 || lookback<30 || known_by<=0)
      return false;

   MqlRates rates[];
   if(!V28_LoadRates(symbol,PERIOD_M5,lookback,rates))
      return false;

   int found=0;
   const int last_shift=ArraySize(rates)-pivot_size-1;
   for(int shift=pivot_size+1;shift<=last_shift;shift++)
   {
      const bool is_pivot=(want_high ?
         V28_IsPivotHigh(rates,shift,pivot_size,pivot_size) :
         V28_IsPivotLow(rates,shift,pivot_size,pivot_size));
      if(!is_pivot)
         continue;

      const datetime confirmation_time=
         rates[shift-pivot_size].time+PeriodSeconds(PERIOD_M5);
      if(confirmation_time<=0 || confirmation_time>known_by)
         continue;

      V28_SwingPoint point;
      point.is_high=want_high;
      point.shift=shift;
      point.pivot_time=rates[shift].time;
      point.confirmation_time=confirmation_time;
      point.price=(want_high ? rates[shift].high : rates[shift].low);

      if(found==0)
      {
         latest=point;
         found=1;
      }
      else
      {
         previous=point;
         return true;
      }
   }
   return false;
}

// Find the latest confirmed internal pivot formed after the liquidity sweep
// and before the corrective HL/LH. It must already be confirmed before the
// current M5 candle opens, so the same candle cannot both confirm and break it.
bool V28_M5_GetLatestPivotBefore(const string symbol,
                                 const bool want_high,
                                 const int pivot_size,
                                 const int lookback,
                                 const datetime after_time,
                                 const datetime before_time,
                                 const datetime known_by,
                                 V28_SwingPoint &pivot)
{
   if(symbol=="" || pivot_size<1 || lookback<30 ||
      after_time<=0 || before_time<=after_time || known_by<=0)
      return false;

   MqlRates rates[];
   if(!V28_LoadRates(symbol,PERIOD_M5,lookback,rates))
      return false;

   const int last_shift=ArraySize(rates)-pivot_size-1;
   for(int shift=pivot_size+1;shift<=last_shift;shift++)
   {
      const datetime pivot_time=rates[shift].time;
      if(pivot_time<=after_time || pivot_time>=before_time)
         continue;

      const bool is_pivot=(want_high ?
         V28_IsPivotHigh(rates,shift,pivot_size,pivot_size) :
         V28_IsPivotLow(rates,shift,pivot_size,pivot_size));
      if(!is_pivot)
         continue;

      const datetime confirmation_time=
         rates[shift-pivot_size].time+PeriodSeconds(PERIOD_M5);
      if(confirmation_time<=0 || confirmation_time>known_by)
         continue;

      pivot.is_high=want_high;
      pivot.shift=shift;
      pivot.pivot_time=pivot_time;
      pivot.confirmation_time=confirmation_time;
      pivot.price=(want_high ? rates[shift].high : rates[shift].low);
      return true;
   }
   return false;
}

// Process exactly one CLOSED M5 bar per call.
bool V28_ProcessM5Trigger(const string symbol,
                          const ulong active_m5_setup_id,
                          const int direction,
                          const datetime m5_activation_time,
                          const datetime fresh_pivot_after,
                          const MqlRates &closed_bar,
                          const int pivot_size,
                          const int lookback,
                          const double atr_m5,
                          const double break_buffer_atr,
                          const double min_sweep_atr,
                          const double min_wick_range_ratio,
                          const double min_reclaim_atr,
                          const int expiry_bars,
                          V28_M5Trigger &trigger)
{
   if(symbol=="" || active_m5_setup_id==0 ||
      (direction!=1 && direction!=-1) ||
      pivot_size<1 || lookback<30 || atr_m5<=0.0 ||
      break_buffer_atr<0.0 || min_sweep_atr<0.0 ||
      min_wick_range_ratio<0.0 || min_wick_range_ratio>1.0 ||
      min_reclaim_atr<0.0 || expiry_bars<1)
      return false;

   if(trigger.m5_setup_id!=active_m5_setup_id ||
      trigger.symbol!=symbol || trigger.direction!=direction)
   {
      V28_ResetM5Trigger(trigger,symbol,active_m5_setup_id,
                         direction,m5_activation_time);
   }

   if(trigger.state==V28_M5_SIGNAL_CONFIRMED ||
      trigger.state==V28_M5_CANCELLED)
      return false;

   if(closed_bar.time<=0 ||
      closed_bar.time<=trigger.last_processed_bar)
      return false;
   trigger.last_processed_bar=closed_bar.time;
   trigger.reason="";

   // Expiry is a maximum waiting window, never a minimum candle count.
   // A valid M5 signal may trigger on any closed candle before this limit.
   const datetime expiry_time=trigger.activation_time+
      (datetime)(expiry_bars*PeriodSeconds(PERIOD_M5));
   if(trigger.activation_time>0 && closed_bar.time>=expiry_time)
   {
      trigger.state=V28_M5_CANCELLED;
      trigger.reason="M5 trigger expired before a valid entry signal";
      return false;
   }

   const double buffer=break_buffer_atr*atr_m5;

   // POST-WICK branch: buy setups sweep sell-side liquidity (a low);
   // sell setups sweep buy-side liquidity (a high). A more extreme sweep
   // resets the corrective structure and its internal break level.
   if(trigger.state==V28_M5_POST_WICK)
   {
      // Marker 2 identifies the corrected opposite-side sweep semantics.
      // Older POST_WICK snapshots used the opposite pivot and are safely
      // re-armed rather than interpreted under the new rules.
      if(trigger.pivot_reference_type!=2)
      {
         const datetime rearm_time=TimeCurrent();
         const ulong rearm_id=V29_CreateM5SetupId(rearm_time,direction);
         if(rearm_id==0 || rearm_id==active_m5_setup_id)
         {
            trigger.reason="Legacy post-wick state could not be safely re-armed";
            return false;
         }
         V28_ResetM5Trigger(trigger,symbol,rearm_id,direction,rearm_time);
         trigger.state=V28_M5_WAIT_STRUCTURE;
         trigger.last_processed_bar=closed_bar.time;
         trigger.reason="Legacy post-wick state reset after sweep-logic correction";
         return false;
      }

      const bool reclaim_lost=(direction==1 ?
         closed_bar.close<trigger.pivot_reference_price :
         closed_bar.close>trigger.pivot_reference_price);
      if(reclaim_lost)
      {
         trigger.state=V28_M5_CANCELLED;
         trigger.reason="Post-sweep reclaim lost before corrective structure confirmation; setup cancelled";
         return false;
      }

      const bool new_extreme=(direction==1 ?
         closed_bar.low<trigger.wick_extreme :
         closed_bar.high>trigger.wick_extreme);
      if(new_extreme)
      {
         // A new extreme invalidates the previous sweep/reclaim. The new
         // extreme must itself reclaim the reference and pass the same quality
         // filters before the setup can continue.
         const double new_range=closed_bar.high-closed_bar.low;
         const double new_sweep_distance=(direction==1 ?
            trigger.pivot_reference_price-closed_bar.low :
            closed_bar.high-trigger.pivot_reference_price);
         const double new_wick_size=(direction==1 ?
            MathMin(closed_bar.open,closed_bar.close)-closed_bar.low :
            closed_bar.high-MathMax(closed_bar.open,closed_bar.close));
         const double new_wick_ratio=(new_range>0.0 ?
            new_wick_size/new_range : 0.0);
         const double new_reclaim_distance=(direction==1 ?
            closed_bar.close-trigger.pivot_reference_price :
            trigger.pivot_reference_price-closed_bar.close);
         const bool reclaimed=(direction==1 ?
            closed_bar.close>=trigger.pivot_reference_price :
            closed_bar.close<=trigger.pivot_reference_price);
         const bool new_sweep_qualified=(reclaimed &&
            new_sweep_distance>=min_sweep_atr*atr_m5 &&
            new_wick_ratio>=min_wick_range_ratio &&
            new_reclaim_distance>=min_reclaim_atr*atr_m5);
         if(!new_sweep_qualified)
         {
            trigger.state=V28_M5_CANCELLED;
            trigger.reason="New liquidity extreme invalidated prior reclaim and failed requalification; old sweep cancelled";
            return false;
         }
         trigger.wick_extreme=(direction==1 ? closed_bar.low : closed_bar.high);
         trigger.wick_time=closed_bar.time;
         trigger.wick_range_ratio=new_wick_ratio;
         trigger.reclaim_atr=new_reclaim_distance/atr_m5;
         trigger.corrective_pivot_time=0;
         trigger.corrective_pivot_price=0.0;
         trigger.trigger_level=0.0;
         trigger.reason="New extreme independently reclaimed and passed sweep filters; corrective structure wait reset";
         return false;
      }

      V28_SwingPoint corrective,previous_corrective;
      if(trigger.corrective_pivot_time==0)
      {
         // Buy: wait for a confirmed higher low. Sell: wait for a lower high.
         const bool have_corrective=V28_M5_GetLastTwoPivotsConfirmedAt(
            symbol,(direction==-1),pivot_size,lookback,
            closed_bar.time,corrective,previous_corrective);
         const bool is_valid_hl_lh=(have_corrective ?
            (direction==1 ?
               corrective.price>previous_corrective.price :
               corrective.price<previous_corrective.price) : false);

         if(have_corrective && is_valid_hl_lh &&
            corrective.pivot_time>trigger.wick_time &&
            corrective.confirmation_time<=closed_bar.time)
         {
            // The next trigger is the last confirmed internal high before
            // the HL (buy), or internal low before the LH (sell).
            V28_SwingPoint internal_pivot;
            const bool have_internal=V28_M5_GetLatestPivotBefore(
               symbol,(direction==1),pivot_size,lookback,
               trigger.wick_time,corrective.pivot_time,
               closed_bar.time,internal_pivot);
            if(have_internal)
            {
               trigger.corrective_pivot_time=corrective.pivot_time;
               trigger.corrective_pivot_price=corrective.price;
               trigger.trigger_level=internal_pivot.price;
               trigger.reason=(direction==1 ?
                  "Confirmed HL recorded; waiting for close above internal M5 high" :
                  "Confirmed LH recorded; waiting for close below internal M5 low");
               return false;
            }
         }
         trigger.reason="Waiting for confirmed corrective HL/LH and its internal break level";
         return false;
      }

      // If the corrective HL/LH is invalidated, discard both it and the
      // associated internal break level before looking for a new structure.
      if((direction==1 && closed_bar.close<trigger.corrective_pivot_price) ||
         (direction==-1 && closed_bar.close>trigger.corrective_pivot_price))
      {
         trigger.corrective_pivot_time=0;
         trigger.corrective_pivot_price=0.0;
         trigger.trigger_level=0.0;
         trigger.reason="Corrective HL/LH invalidated; waiting for a new pivot";
         return false;
      }

      // Require a later closed candle to break the internal structure level.
      if(trigger.trigger_level>0.0 &&
         ((direction==1 && closed_bar.close>trigger.trigger_level+buffer) ||
          (direction==-1 && closed_bar.close<trigger.trigger_level-buffer)))
      {
         trigger.state=V28_M5_SIGNAL_CONFIRMED;
         trigger.signal_time=closed_bar.time+PeriodSeconds(PERIOD_M5);
         trigger.signal_close=closed_bar.close;
         trigger.reason=(direction==1 ?
            "Bullish sweep -> reclaim -> HL -> internal high break confirmed" :
            "Bearish sweep -> reclaim -> LH -> internal low break confirmed");
         return true;
      }

      trigger.reason="Corrective structure valid; waiting for a closed M5 break of its internal level";
      return false;
   }

   const bool want_direct_high=(direction==1);
   V28_SwingPoint direct_pivot;
   const bool have_direct_pivot=V28_M5_GetLatestPivot(
      symbol,want_direct_high,pivot_size,lookback,
      closed_bar.time,direct_pivot);
   bool direct_pivot_usable=false;

   if(have_direct_pivot &&
      direct_pivot.confirmation_time>fresh_pivot_after &&
      direct_pivot.confirmation_time<=closed_bar.time &&
      !V28_M5_PivotConsumed(symbol,want_direct_high,direct_pivot.price,
                            direct_pivot.shift,pivot_size,lookback))
   {
      direct_pivot_usable=true;
      trigger.trigger_level=direct_pivot.price;
      trigger.pivot_reference_time=direct_pivot.pivot_time;
      trigger.pivot_reference_price=direct_pivot.price;
      trigger.pivot_reference_type=(want_direct_high ? 1 : -1);
      trigger.state=V28_M5_WATCH_BREAK;

      // Direct path: a closed candle must break the latest confirmed pivot.
      if((direction==1 && closed_bar.close>direct_pivot.price+buffer) ||
         (direction==-1 && closed_bar.close<direct_pivot.price-buffer))
      {
         trigger.state=V28_M5_SIGNAL_CONFIRMED;
         trigger.signal_time=closed_bar.time+PeriodSeconds(PERIOD_M5);
         trigger.signal_close=closed_bar.close;
         trigger.reason=(direction==1 ?
            "Bullish direct M5 close-break confirmed" :
            "Bearish direct M5 close-break confirmed");
         return true;
      }
   }

   // Independent liquidity-sweep path. A BUY sweeps a confirmed low and
   // reclaims above it; a SELL sweeps a confirmed high and reclaims below it.
   // A wick alone is never an entry: HL/LH plus a later internal break are
   // mandatory. This path does not depend on the direct breakout pivot.
   const bool want_sweep_high=(direction==-1);
   V28_SwingPoint sweep_pivot;
   const bool have_sweep_pivot=V28_M5_GetLatestPivot(
      symbol,want_sweep_high,pivot_size,lookback,
      closed_bar.time,sweep_pivot);
   if(have_sweep_pivot &&
      sweep_pivot.confirmation_time>fresh_pivot_after &&
      sweep_pivot.confirmation_time<=closed_bar.time &&
      !V28_M5_PivotConsumed(symbol,want_sweep_high,sweep_pivot.price,
                            sweep_pivot.shift,pivot_size,lookback))
   {
      const double candle_range=closed_bar.high-closed_bar.low;
      if(candle_range>0.0 && direction==1 &&
         closed_bar.low<sweep_pivot.price &&
         closed_bar.close>=sweep_pivot.price)
      {
         const double sweep_distance=sweep_pivot.price-closed_bar.low;
         const double lower_wick=MathMin(closed_bar.open,closed_bar.close)-
            closed_bar.low;
         const double wick_ratio=lower_wick/candle_range;
         const double reclaim_distance=closed_bar.close-sweep_pivot.price;
         trigger.wick_range_ratio=wick_ratio;
         trigger.reclaim_atr=reclaim_distance/atr_m5;
         if(sweep_distance>=min_sweep_atr*atr_m5 &&
            wick_ratio>=min_wick_range_ratio &&
            reclaim_distance>=min_reclaim_atr*atr_m5)
         {
            trigger.state=V28_M5_POST_WICK;
            trigger.pivot_reference_time=sweep_pivot.pivot_time;
            trigger.pivot_reference_price=sweep_pivot.price;
            trigger.pivot_reference_type=2;
            trigger.wick_time=closed_bar.time;
            trigger.wick_extreme=closed_bar.low;
            trigger.corrective_pivot_time=0;
            trigger.corrective_pivot_price=0.0;
            trigger.trigger_level=0.0;
            trigger.reason="Qualified sell-side liquidity sweep; waiting for HL then internal high break";
            return false;
         }
         trigger.reason=StringFormat(
            "BUY sweep rejected by filters (sweep=%.3f ATR, lower_wick=%.2f, reclaim=%.3f ATR)",
            sweep_distance/atr_m5,wick_ratio,reclaim_distance/atr_m5);
      }
      if(candle_range>0.0 && direction==-1 &&
         closed_bar.high>sweep_pivot.price &&
         closed_bar.close<=sweep_pivot.price)
      {
         const double sweep_distance=closed_bar.high-sweep_pivot.price;
         const double upper_wick=closed_bar.high-
            MathMax(closed_bar.open,closed_bar.close);
         const double wick_ratio=upper_wick/candle_range;
         const double reclaim_distance=sweep_pivot.price-closed_bar.close;
         trigger.wick_range_ratio=wick_ratio;
         trigger.reclaim_atr=reclaim_distance/atr_m5;
         if(sweep_distance>=min_sweep_atr*atr_m5 &&
            wick_ratio>=min_wick_range_ratio &&
            reclaim_distance>=min_reclaim_atr*atr_m5)
         {
            trigger.state=V28_M5_POST_WICK;
            trigger.pivot_reference_time=sweep_pivot.pivot_time;
            trigger.pivot_reference_price=sweep_pivot.price;
            trigger.pivot_reference_type=2;
            trigger.wick_time=closed_bar.time;
            trigger.wick_extreme=closed_bar.high;
            trigger.corrective_pivot_time=0;
            trigger.corrective_pivot_price=0.0;
            trigger.trigger_level=0.0;
            trigger.reason="Qualified buy-side liquidity sweep; waiting for LH then internal low break";
            return false;
         }
         trigger.reason=StringFormat(
            "SELL sweep rejected by filters (sweep=%.3f ATR, upper_wick=%.2f, reclaim=%.3f ATR)",
            sweep_distance/atr_m5,wick_ratio,reclaim_distance/atr_m5);
      }
   }

   if(trigger.reason=="")
      trigger.reason=(direct_pivot_usable ?
         "Waiting for M5 close beyond the latest confirmed direct pivot" :
         "Waiting for a fresh confirmed M5 breakout pivot or opposite-side liquidity sweep");
   return false;
}

// Structural stop: latest M5 pivot confirmed by signal time +/- configured ATR margin.
// The caller freezes the returned value at signal confirmation.
bool V28_BuildStructuralStop(const string symbol,
                             const int direction,
                             const datetime signal_time,
                             const int pivot_size,
                             const int lookback,
                             const double atr_m5,
                             const double atr_margin,
                             double &stop_loss)
{
   stop_loss=0.0;
   if(symbol=="" || (direction!=1 && direction!=-1) ||
      signal_time<=0 || pivot_size<1 || atr_m5<=0.0 ||
      atr_margin<0.0)
      return false;

   V28_SwingPoint swing;
   if(!V28_M5_GetLatestPivot(symbol,(direction==-1),
                             pivot_size,lookback,signal_time,swing))
      return false;

   const double tick_size=SymbolInfoDouble(symbol,SYMBOL_TRADE_TICK_SIZE);
   const int digits=(int)SymbolInfoInteger(symbol,SYMBOL_DIGITS);
   if(tick_size<=0.0 || digits<0)
      return false;

   double raw_stop=(direction==1 ?
      swing.price-atr_margin*atr_m5 :
      swing.price+atr_margin*atr_m5);

   // Round outward, never inward toward the market.
   if(direction==1)
      raw_stop=MathFloor(raw_stop/tick_size)*tick_size;
   else
      raw_stop=MathCeil(raw_stop/tick_size)*tick_size;

   stop_loss=NormalizeDouble(raw_stop,digits);
   return (stop_loss>0.0);
}

#endif // V28_EA_M5_TRIGGER_ENGINE_MQH


//+------------------------------------------------------------------+
//| EA_RiskManagement.mqh                                            |
//| v28: position sizing, aggregate risk and broker-entry guards     |
//| Inputs are explicit; this module never sends an order.           |
//+------------------------------------------------------------------+
#ifndef V28_EA_RISK_MANAGEMENT_MQH
#define V28_EA_RISK_MANAGEMENT_MQH

struct V28_RiskDecision
{
   bool allowed;
   double equity;
   double trade_risk_budget;
   double aggregate_risk_before;
   double aggregate_risk_after;
   double risk_per_lot;
   double volume;
   double estimated_risk_money;
   double required_margin;
   string reason;
};

//+------------------------------------------------------------------+
//| Count only positions owned by this EA across all symbols.        |
//+------------------------------------------------------------------+
bool V28_CountOwnedPositions(const ulong magic_number,
                             int &count_out)
{
   count_out=0;
   if(magic_number==0) return false;

   const int total=PositionsTotal();
   for(int i=0;i<total;i++)
   {
      const ulong ticket=PositionGetTicket(i);
      if(ticket==0) return false;
      if((ulong)PositionGetInteger(POSITION_MAGIC)==magic_number)
         count_out++;
   }
   return true;
}

//+------------------------------------------------------------------+
//| Validate fresh quotes, symbol trade mode and spread.             |
//+------------------------------------------------------------------+
bool V28_CheckMarketConditions(const string symbol,
                               const ENUM_ORDER_TYPE order_type,
                               const double max_allowed_spread_points,
                               const int max_quote_age_seconds,
                               string &reason)
{
   reason="";
   if(symbol=="" || max_allowed_spread_points<=0.0 ||
      max_quote_age_seconds<=0)
   {
      reason="Invalid market-condition parameters";
      return false;
   }

   if(!SymbolSelect(symbol,true))
   {
      reason="SymbolSelect failed";
      return false;
   }

   MqlTick tick;
   if(!SymbolInfoTick(symbol,tick) || tick.bid<=0.0 ||
      tick.ask<=0.0 || tick.ask<tick.bid || tick.time<=0)
   {
      reason="Quote is missing or invalid";
      return false;
   }

   const datetime now=TimeCurrent();
   const long quote_age_seconds=(long)(now-(datetime)tick.time);
   if(now<=0 || quote_age_seconds<0 ||
      quote_age_seconds>max_quote_age_seconds)
   {
      reason=StringFormat("Quote is stale or clock-inconsistent (%I64d s; max %d s)",
                          quote_age_seconds,max_quote_age_seconds);
      return false;
   }

   const double point=SymbolInfoDouble(symbol,SYMBOL_POINT);
   if(point<=0.0)
   {
      reason="Symbol point size unavailable";
      return false;
   }

   const double spread_points=(tick.ask-tick.bid)/point;
   if(spread_points>max_allowed_spread_points)
   {
      reason=StringFormat("Spread %.1f points exceeds the active mode ceiling %.1f",
                          spread_points,max_allowed_spread_points);
      return false;
   }

   const ENUM_SYMBOL_TRADE_MODE trade_mode=(ENUM_SYMBOL_TRADE_MODE)
      SymbolInfoInteger(symbol,SYMBOL_TRADE_MODE);
   if(trade_mode==SYMBOL_TRADE_MODE_DISABLED ||
      trade_mode==SYMBOL_TRADE_MODE_CLOSEONLY)
   {
      reason="Symbol does not allow new positions";
      return false;
   }

   if(order_type==ORDER_TYPE_BUY && trade_mode==SYMBOL_TRADE_MODE_SHORTONLY)
   {
      reason="Symbol is short-only";
      return false;
   }
   if(order_type==ORDER_TYPE_SELL && trade_mode==SYMBOL_TRADE_MODE_LONGONLY)
   {
      reason="Symbol is long-only";
      return false;
   }

   reason="Market conditions acceptable";
   return true;
}

//+------------------------------------------------------------------+
//| Structural SL must respect the broker's minimum stop distance.   |
//+------------------------------------------------------------------+
bool V28_CheckBrokerStopDistance(const string symbol,
                                 const ENUM_ORDER_TYPE order_type,
                                 const double stop_loss,
                                 string &reason)
{
   reason="";
   if(symbol=="" || stop_loss<=0.0 ||
      (order_type!=ORDER_TYPE_BUY && order_type!=ORDER_TYPE_SELL))
   {
      reason="Invalid symbol, order type or stop loss";
      return false;
   }

   MqlTick tick;
   if(!SymbolInfoTick(symbol,tick) || tick.bid<=0.0 || tick.ask<=0.0)
   {
      reason="No valid quote for stop-distance check";
      return false;
   }

   const double point=SymbolInfoDouble(symbol,SYMBOL_POINT);
   const long stops_level=SymbolInfoInteger(symbol,SYMBOL_TRADE_STOPS_LEVEL);
   if(point<=0.0 || stops_level<0)
   {
      reason="Broker minimum stop-level information unavailable";
      return false;
   }

   // FREEZE_LEVEL restricts operations on existing orders/positions;
   // it is not the minimum distance for attaching the initial SL.
   const double min_distance=(double)stops_level*point;
   if(order_type==ORDER_TYPE_BUY)
   {
      if(stop_loss>=tick.bid || tick.bid-stop_loss+point*1e-8<min_distance)
      {
         reason=StringFormat("BUY structural SL violates STOPS_LEVEL (%d points)",
                             (int)stops_level);
         return false;
      }
   }
   else
   {
      if(stop_loss<=tick.ask || stop_loss-tick.ask+point*1e-8<min_distance)
      {
         reason=StringFormat("SELL structural SL violates STOPS_LEVEL (%d points)",
                             (int)stops_level);
         return false;
      }
   }

   reason="Initial SL side and broker STOPS_LEVEL acceptable";
   return true;
}

//+------------------------------------------------------------------+
//| Size a position from equity risk and the exact proposed SL.      |
//| Unknown existing risk or unreliable inventory blocks the trade. |
//+------------------------------------------------------------------+
bool V28_CalculateRiskVolume(const string symbol,
                             const ENUM_ORDER_TYPE order_type,
                             const double entry_price,
                             const double stop_loss,
                             const double risk_percent,
                             const double aggregate_risk_before,
                             const double aggregate_cap_percent,
                             const bool inventory_reliable,
                             const double max_margin_fraction,
                             V28_RiskDecision &decision)
{
   decision.allowed=false;
   decision.equity=AccountInfoDouble(ACCOUNT_EQUITY);
   decision.trade_risk_budget=0.0;
   decision.aggregate_risk_before=aggregate_risk_before;
   decision.aggregate_risk_after=aggregate_risk_before;
   decision.risk_per_lot=0.0;
   decision.volume=0.0;
   decision.estimated_risk_money=0.0;
   decision.required_margin=0.0;
   decision.reason="Risk sizing not completed";

   if(!inventory_reliable)
   {
      decision.reason="EA position inventory is unreliable";
      return false;
   }

   if(decision.equity<=0.0 || risk_percent<=0.0 ||
      aggregate_cap_percent<=0.0 || aggregate_risk_before<0.0 ||
      max_margin_fraction<=0.0 || max_margin_fraction>1.0 ||
      entry_price<=0.0 || stop_loss<=0.0 ||
      (order_type!=ORDER_TYPE_BUY && order_type!=ORDER_TYPE_SELL))
   {
      decision.reason="Invalid risk inputs or account equity";
      return false;
   }

   // Reject a structurally inverted SL before OrderCalcProfit: otherwise
   // a profitable stop can be clamped to zero loss and corrupt sizing.
   if((order_type==ORDER_TYPE_BUY && stop_loss>=entry_price) ||
      (order_type==ORDER_TYPE_SELL && stop_loss<=entry_price))
   {
      decision.reason="Stop loss is on the wrong side of the risk-sized entry";
      return false;
   }

   decision.trade_risk_budget=decision.equity*risk_percent/100.0;
   const double aggregate_cap=decision.equity*aggregate_cap_percent/100.0;
   const double remaining_aggregate=aggregate_cap-aggregate_risk_before;
   if(remaining_aggregate<=0.0)
   {
      decision.reason="Aggregate EA risk cap already reached";
      return false;
   }

   double one_lot_result=0.0;
   if(!OrderCalcProfit(order_type,symbol,1.0,entry_price,stop_loss,
                       one_lot_result))
   {
      decision.reason="OrderCalcProfit failed for one lot";
      return false;
   }

   const double one_lot_loss=MathMax(0.0,-one_lot_result);
   if(one_lot_loss<=0.0)
   {
      decision.reason="SL does not represent a positive loss";
      return false;
   }

   decision.risk_per_lot=one_lot_loss;
   const double permitted_risk=MathMin(
      decision.trade_risk_budget,remaining_aggregate);
   double raw_volume=permitted_risk/one_lot_loss;

   const double min_volume=SymbolInfoDouble(symbol,SYMBOL_VOLUME_MIN);
   const double max_volume=SymbolInfoDouble(symbol,SYMBOL_VOLUME_MAX);
   const double volume_step=SymbolInfoDouble(symbol,SYMBOL_VOLUME_STEP);
   if(min_volume<=0.0 || max_volume<min_volume || volume_step<=0.0)
   {
      decision.reason="Broker volume constraints unavailable";
      return false;
   }

   raw_volume=MathMin(raw_volume,max_volume);
   double volume=MathFloor(raw_volume/volume_step+1e-10)*volume_step;

   // Derive decimal precision from the broker's volume step.
   int volume_digits=0;
   double step_probe=volume_step;
   while(volume_digits<8 &&
         MathAbs(step_probe-MathRound(step_probe))>1e-8)
   {
      step_probe*=10.0;
      volume_digits++;
   }
   volume=NormalizeDouble(volume,volume_digits);

   if(volume<min_volume)
   {
      double minimum_volume_profit=0.0;
      if(!OrderCalcProfit(order_type,symbol,min_volume,entry_price,stop_loss,
                          minimum_volume_profit))
      {
         decision.reason="OrderCalcProfit failed for broker minimum volume";
         return false;
      }
      const double minimum_volume_risk=MathMax(0.0,-minimum_volume_profit);
      if(minimum_volume_risk<=0.0)
      {
         decision.reason="Broker minimum volume does not produce a valid positive SL loss";
         return false;
      }
      const double point=SymbolInfoDouble(symbol,SYMBOL_POINT);
      const double stop_points=(point>0.0 ?
         MathAbs(entry_price-stop_loss)/point : 0.0);
      const double minimum_required_equity=(risk_percent>0.0 ?
         minimum_volume_risk/(risk_percent/100.0) : 0.0);
      const bool exceeds_trade_budget=
         minimum_volume_risk>decision.trade_risk_budget+
            V29_RiskMoneyTolerance(decision.trade_risk_budget);
      const bool exceeds_aggregate_budget=
         minimum_volume_risk>remaining_aggregate+
            V29_RiskMoneyTolerance(remaining_aggregate);
      const string rejection_class=(exceeds_trade_budget ?
         "PERMANENT: minimum volume exceeds per-trade risk budget" :
         (exceeds_aggregate_budget ?
          "TEMPORARY: minimum volume exceeds remaining aggregate risk" :
          "PERMANENT: broker minimum volume/step is inconsistent with calculated risk sizing"));
      decision.reason=StringFormat(
         "%s | equity=%.2f | risk_budget=%.2f | aggregate_remaining=%.2f | permitted=%.2f | min_volume=%.4f | min_volume_risk=%.2f | min_equity_for_trade_risk=%.2f | raw_volume=%.6f | volume_step=%.4f | SL_points=%.1f",
         rejection_class,decision.equity,decision.trade_risk_budget,
         remaining_aggregate,permitted_risk,min_volume,minimum_volume_risk,
         minimum_required_equity,raw_volume,volume_step,stop_points);
      return false;
   }

   double final_profit=0.0;
   if(!OrderCalcProfit(order_type,symbol,volume,entry_price,stop_loss,
                       final_profit))
   {
      decision.reason="OrderCalcProfit failed for final volume";
      return false;
   }

   const double final_risk=MathMax(0.0,-final_profit);
   if(final_risk<=0.0 || final_risk>permitted_risk+V29_RiskMoneyTolerance(permitted_risk))
   {
      decision.reason="Rounded volume exceeds permitted risk";
      return false;
   }

   double margin=0.0;
   if(!OrderCalcMargin(order_type,symbol,volume,entry_price,margin) ||
      margin<=0.0)
   {
      decision.reason="OrderCalcMargin failed";
      return false;
   }

   const double free_margin=AccountInfoDouble(ACCOUNT_MARGIN_FREE);
   if(free_margin<=0.0 || margin>free_margin*max_margin_fraction)
   {
      decision.reason="Required margin exceeds configured free-margin limit";
      return false;
   }

   decision.volume=volume;
   decision.estimated_risk_money=final_risk;
   decision.aggregate_risk_after=aggregate_risk_before+final_risk;
   decision.required_margin=margin;
   decision.allowed=true;
   decision.reason="Risk and margin checks passed";
   return true;
}

#endif // V28_EA_RISK_MANAGEMENT_MQH


//+------------------------------------------------------------------+
//| EA_AccountGuard.mqh                                              |
//| v28: account identity, Magic Number and hedge/netting safeguards |
//+------------------------------------------------------------------+
#ifndef V28_EA_ACCOUNT_GUARD_MQH
#define V28_EA_ACCOUNT_GUARD_MQH

struct V28_AccountIdentity
{
   long login;
   string server;
   string currency;
   ENUM_ACCOUNT_MARGIN_MODE margin_mode;
   bool hedging;
   bool reliable;
   string reason;
};

// Capture the account identity expected by this EA instance.
bool V28_ReadAccountIdentity(V28_AccountIdentity &identity)
{
   identity.login=AccountInfoInteger(ACCOUNT_LOGIN);
   identity.server=AccountInfoString(ACCOUNT_SERVER);
   identity.currency=AccountInfoString(ACCOUNT_CURRENCY);
   identity.margin_mode=(ENUM_ACCOUNT_MARGIN_MODE)
      AccountInfoInteger(ACCOUNT_MARGIN_MODE);
   identity.hedging=(identity.margin_mode==ACCOUNT_MARGIN_MODE_RETAIL_HEDGING);
   identity.reliable=(identity.login>0 && identity.server!="" &&
                      identity.currency!="");
   identity.reason=(identity.reliable ?
      "Account identity read successfully" :
      "Account identity unavailable");
   return identity.reliable;
}

// Check the permanent Magic Number against active account history.
// Any prior use is treated as a possible collision and blocks trading
// until the owner has explicitly reviewed it.
bool V28_CheckMagicNumberAvailable(const ulong magic_number,
                                   string &reason)
{
   reason="";
   if(magic_number==0)
   {
      reason="Magic Number cannot be zero";
      return false;
   }

   const long login=AccountInfoInteger(ACCOUNT_LOGIN);
   if(login<=0)
   {
      reason="Account login unavailable for Magic Number validation";
      return false;
   }
   const string approval_key=StringFormat(
      "V29.MAGIC.OK.%I64d.%I64u",login,magic_number);
   if(GlobalVariableCheck(approval_key))
   {
      if(GlobalVariableGet(approval_key)==1.0)
      {
         reason="Magic Number was previously checked and approved on this terminal";
         return true;
      }
      reason="Magic Number approval record is invalid";
      return false;
   }

   const datetime now=TimeCurrent();
   if(now<=0 || !HistorySelect(0,now))
   {
      reason="Cannot inspect account history for Magic Number collision";
      return false;
   }

   for(int i=0;i<HistoryDealsTotal();i++)
   {
      const ulong deal=HistoryDealGetTicket(i);
      if(deal==0)
      {
         reason="History deal unreadable during Magic Number check";
         return false;
      }
      if((ulong)HistoryDealGetInteger(deal,DEAL_MAGIC)==magic_number)
      {
         reason=StringFormat(
            "Potential Magic Number collision found in deal %I64u",deal);
         return false;
      }
   }

   for(int i=0;i<OrdersTotal();i++)
   {
      const ulong order=OrderGetTicket(i);
      if(order==0)
      {
         reason="Active order unreadable during Magic Number check";
         return false;
      }
      if((ulong)OrderGetInteger(ORDER_MAGIC)==magic_number)
      {
         reason=StringFormat(
            "Potential Magic Number collision found in active order %I64u",
            order);
         return false;
      }
   }

   for(int i=0;i<PositionsTotal();i++)
   {
      const ulong ticket=PositionGetTicket(i);
      if(ticket==0)
      {
         reason="Position unreadable during Magic Number check";
         return false;
      }
      if((ulong)PositionGetInteger(POSITION_MAGIC)==magic_number)
      {
         reason=StringFormat(
            "Potential Magic Number collision found in position %I64u",
            ticket);
         return false;
      }
   }

   // Persist the initial clean check so the EA can restart after its
   // own first trades without mistaking its historical deals for a
   // collision. The key is scoped to account login + Magic Number.
   if(GlobalVariableSet(approval_key,1.0)==0)
   {
      reason="Could not persist Magic Number approval";
      return false;
   }
   GlobalVariablesFlush();
   reason="No prior or active use found; Magic Number approved on this terminal";
   return true;
}

// Netting accounts can merge manual/other-EA trades into the same
// symbol position. Until fully tested, any existing position or order
// on that symbol blocks a new EA entry in netting mode.
bool V28_CheckAccountModeForEntry(const V28_AccountIdentity &identity,
                                  const string symbol,
                                  const int direction,
                                  string &reason)
{
   reason="";
   if(!identity.reliable || symbol=="" ||
      (direction!=1 && direction!=-1))
   {
      reason="Invalid account-mode check inputs";
      return false;
   }

   if(identity.hedging)
   {
      reason="Hedging account: independent positions are supported";
      return true;
   }

   if(identity.margin_mode!=ACCOUNT_MARGIN_MODE_RETAIL_NETTING &&
      identity.margin_mode!=ACCOUNT_MARGIN_MODE_EXCHANGE)
   {
      reason="Unknown account margin mode; block new entries";
      return false;
   }

   for(int i=0;i<PositionsTotal();i++)
   {
      const ulong ticket=PositionGetTicket(i);
      if(ticket==0)
      {
         reason="Cannot read positions on netting account";
         return false;
      }
      if(PositionGetString(POSITION_SYMBOL)==symbol)
      {
         reason="Netting mode: existing position on symbol blocks new entry";
         return false;
      }
   }

   for(int i=0;i<OrdersTotal();i++)
   {
      const ulong ticket=OrderGetTicket(i);
      if(ticket==0)
      {
         reason="Cannot read active orders on netting account";
         return false;
      }
      if(OrderGetString(ORDER_SYMBOL)==symbol)
      {
         reason="Netting mode: active order on symbol blocks new entry";
         return false;
      }
   }

   reason="Netting account clear for this symbol";
   return true;
}

#endif // V28_EA_ACCOUNT_GUARD_MQH


//+------------------------------------------------------------------+
//| EA_NewsFilter.mqh                                                |
//| v28: MT5 economic-calendar filter for EUR and USD events         |
//| This module blocks entries; it never closes existing positions.  |
//+------------------------------------------------------------------+
#ifndef V28_EA_NEWS_FILTER_MQH
#define V28_EA_NEWS_FILTER_MQH

enum V28_NewsMode
{
   V28_NEWS_NORMAL=0,
   V28_NEWS_MODE_NEWS=1,
   V28_NEWS_DANGER=2
};

struct V28_NewsDecision
{
   V28_NewsMode mode;
   bool calendar_reliable;
   bool allow_new_entry;
   int high_impact_event_count;
   double risk_multiplier;
   datetime next_event_time;
   string next_event_name;
   string next_event_currency;
   int next_event_importance;
   string reason;
};

//+------------------------------------------------------------------+
//| Read high and medium importance events for the EURUSD currencies|
//| Calendar timestamps use trade-server time.                       |
//+------------------------------------------------------------------+
bool V28_GetNewsDecision(const int lead_minutes,
                         const int post_minutes,
                         V28_NewsDecision &decision)
{
   decision.mode=V28_NEWS_DANGER;
   decision.calendar_reliable=false;
   decision.allow_new_entry=false;
   decision.high_impact_event_count=0;
   decision.risk_multiplier=1.0;
   decision.next_event_time=0;
   decision.next_event_name="";
   decision.next_event_currency="";
   decision.next_event_importance=-1;
   decision.reason="Calendar unavailable; new entries blocked";

   if(lead_minutes<0 || post_minutes<0)
   {
      decision.allow_new_entry=false;
      decision.reason="Invalid news-window configuration";
      return false;
   }

   const datetime now=TimeTradeServer();
   if(now<=0)
   {
      decision.mode=V28_NEWS_DANGER;
      decision.allow_new_entry=false;
      decision.reason="Trade-server time unavailable; new entries blocked";
      Print("V29 "+decision.reason);
      return true;
   }

   MqlCalendarValue values[];
   const datetime from_time=now-post_minutes*60;
   const datetime to_time=now+lead_minutes*60;

   ResetLastError();
   const int count=CalendarValueHistory(values,from_time,to_time,NULL,"EUR");
   if(count<0)
   {
      decision.mode=V28_NEWS_DANGER;
      decision.allow_new_entry=false;
      decision.reason=StringFormat(
         "EUR calendar unavailable (error %d); new entries blocked",GetLastError());
      Print("V29 "+decision.reason);
      return true;
   }

   MqlCalendarValue usd_values[];
   ResetLastError();
   const int usd_count=CalendarValueHistory(
      usd_values,from_time,to_time,NULL,"USD");
   if(usd_count<0)
   {
      decision.mode=V28_NEWS_DANGER;
      decision.allow_new_entry=false;
      decision.reason=StringFormat(
         "USD calendar unavailable (error %d); new entries blocked",GetLastError());
      Print("V29 "+decision.reason);
      return true;
   }

   decision.calendar_reliable=true;
   decision.mode=V28_NEWS_NORMAL;
   decision.allow_new_entry=true;
   decision.reason="No medium/high-impact EUR/USD event in configured window";

   for(int pass=0;pass<2;pass++)
   {
      const int total=(pass==0 ? count : usd_count);
      for(int i=0;i<total;i++)
      {
         const ulong event_id=(pass==0 ? values[i].event_id : usd_values[i].event_id);
         const datetime event_time=(pass==0 ? values[i].time : usd_values[i].time);
         if(event_time<=0)
         {
            decision.calendar_reliable=false;
            decision.mode=V28_NEWS_DANGER;
            decision.allow_new_entry=false;
            decision.reason="Calendar returned an event without a usable timestamp; new entries blocked";
            Print("V29 "+decision.reason);
            continue;
         }

         MqlCalendarEvent event;
         if(!CalendarEventById(event_id,event))
         {
            decision.calendar_reliable=false;
            decision.mode=V28_NEWS_DANGER;
            decision.allow_new_entry=false;
            decision.reason="Calendar event details unavailable; new entries blocked";
            Print("V29 "+decision.reason);
            return true;
         }

         // Low-impact events do not block trading. Medium/high-impact events
         // require an exact scheduled time; otherwise their risk window cannot
         // be evaluated reliably and new entries fail closed.
         if(event.importance==CALENDAR_IMPORTANCE_LOW)
            continue;

         if(event.time_mode!=CALENDAR_TIMEMODE_DATETIME)
         {
            decision.calendar_reliable=false;
            decision.mode=V28_NEWS_DANGER;
            decision.allow_new_entry=false;
            decision.reason="EUR/USD medium/high-impact event has no exact scheduled time; new entries blocked";
            static string last_ignored_event_key="";
            const string ignored_key=StringFormat("%I64u|%d|%s",
               event_id,(int)event.time_mode,event.name);
            if(ignored_key!=last_ignored_event_key)
            {
               PrintFormat("V29 NEWS EVENT IGNORED | currency=%s | name=%s | time_mode=%s | reason=no exact scheduled time",
                  (pass==0 ? "EUR" : "USD"),event.name,
                  EnumToString(event.time_mode));
               last_ignored_event_key=ignored_key;
            }
            continue;
         }

         if(event.importance!=CALENDAR_IMPORTANCE_HIGH &&
            event.importance!=CALENDAR_IMPORTANCE_MODERATE)
         {
            decision.calendar_reliable=false;
            decision.mode=V28_NEWS_DANGER;
            decision.allow_new_entry=false;
            decision.reason="Calendar returned an unknown event-importance value; new entries blocked";
            Print("V29 "+decision.reason);
            continue;
         }

         if(decision.next_event_time==0 ||
            MathAbs((double)(event_time-now))<
            MathAbs((double)(decision.next_event_time-now)))
         {
            decision.next_event_time=event_time;
            decision.next_event_name=event.name;
            decision.next_event_currency=(pass==0 ? "EUR" : "USD");
            decision.next_event_importance=(int)event.importance;
         }

         if(event.importance==CALENDAR_IMPORTANCE_HIGH)
         {
            decision.high_impact_event_count++;
            if(decision.mode==V28_NEWS_NORMAL)
            {
               decision.mode=V28_NEWS_MODE_NEWS;
               decision.allow_new_entry=true;
               decision.reason="High-impact EUR/USD event: NEWS mode";
            }
         }
         else if(event.importance==CALENDAR_IMPORTANCE_MODERATE)
         {
            decision.mode=V28_NEWS_DANGER;
            decision.allow_new_entry=false;
            decision.reason="Medium-impact EUR/USD event: DANGER mode; new entries blocked";
         }
      }
   }

   // Reduce per-position risk by half when multiple high-impact events fall
   // inside the active News window. A medium-impact event remains DANGER and
   // takes priority over News.
   if(decision.mode==V28_NEWS_MODE_NEWS &&
      decision.high_impact_event_count>1)
      decision.risk_multiplier=0.50;

   // Log only when the effective calendar decision changes, not on every
   // tick. This records the event and its distance from server time for demo
   // diagnostics without flooding the Experts log.
   static string last_logged_news_state="";
   const string news_state=StringFormat("%d|%d|%.2f|%d|%s|%I64d|%s",
      (int)decision.mode,(int)decision.allow_new_entry,
      decision.risk_multiplier,decision.high_impact_event_count,
      decision.next_event_name,(long)decision.next_event_time,
      decision.reason);
   if(news_state!=last_logged_news_state)
   {
      if(decision.next_event_time>0)
      {
         const long seconds_to_event=(long)(decision.next_event_time-now);
         PrintFormat("V29 NEWS DECISION | mode=%s | allow_entry=%s | risk_multiplier=%.2f | high_impact_count=%d | currency=%s | importance=%d | event=%s | server_time=%s | minutes_to_event=%.1f | window=-%d/+%d min | reason=%s",
            EnumToString(decision.mode),
            (decision.allow_new_entry ? "YES" : "NO"),
            decision.risk_multiplier,decision.high_impact_event_count,
            decision.next_event_currency,decision.next_event_importance,
            decision.next_event_name,
            TimeToString(decision.next_event_time,TIME_DATE|TIME_MINUTES),
            (double)seconds_to_event/60.0,post_minutes,lead_minutes,
            decision.reason);
      }
      else
      {
         PrintFormat("V29 NEWS DECISION | mode=%s | allow_entry=%s | risk_multiplier=%.2f | event=none | window=-%d/+%d min | reason=%s",
            EnumToString(decision.mode),
            (decision.allow_new_entry ? "YES" : "NO"),
            decision.risk_multiplier,post_minutes,lead_minutes,decision.reason);
      }
      last_logged_news_state=news_state;
   }

   return true;
}

bool V28_ApplySpreadDanger(const string symbol,
                              const double spread_ceiling,
                              V28_NewsDecision &decision,
                              string &reason)
{
   MqlTick tick;
   const double point=SymbolInfoDouble(symbol,SYMBOL_POINT);
   if(point<=0.0 || !SymbolInfoTick(symbol,tick) ||
      tick.bid<=0.0 || tick.ask<=0.0 || tick.ask<tick.bid)
      return true; // The normal market validator reports unavailable quotes.

   const double spread_points=(tick.ask-tick.bid)/point;
   if(spread_points<=spread_ceiling)
      return true;

   decision.mode=V28_NEWS_DANGER;
   decision.allow_new_entry=false;
   decision.reason=StringFormat(
      "Spread %.1f points exceeds %.1f-point ceiling: DANGER mode",
      spread_points,spread_ceiling);
   reason=decision.reason;
   Print("V29 "+decision.reason);
   return false;
}

#endif // V28_EA_NEWS_FILTER_MQH


//+------------------------------------------------------------------+
//| EA_OptionalFVG.mqh                                               |
//| v28: optional fair-value-gap confluence; structure remains base  |
//| No order block logic is included or required.                    |
//+------------------------------------------------------------------+
#ifndef V28_EA_OPTIONAL_FVG_MQH
#define V28_EA_OPTIONAL_FVG_MQH
struct V28_FVGZone
{
   bool found;
   int direction;
   ENUM_TIMEFRAMES timeframe;
   datetime formation_time;
   double lower_price;
   double upper_price;
   double size_points;
   bool unmitigated;
};

// Find the latest unmitigated 3-candle FVG in the requested direction.
// All three candles must be closed. A later touch of the far boundary
// marks the gap mitigated for this simple baseline definition.
bool V28_FindLatestFVG(const string symbol,
                       const ENUM_TIMEFRAMES timeframe,
                       const int direction,
                       const int lookback,
                       const double minimum_gap_atr,
                       const int atr_period,
                       V28_FVGZone &zone)
{
   zone.found=false;
   zone.direction=direction;
   zone.timeframe=timeframe;
   zone.formation_time=0;
   zone.lower_price=0.0;
   zone.upper_price=0.0;
   zone.size_points=0.0;
   zone.unmitigated=false;

   if(symbol=="" || (direction!=1 && direction!=-1) ||
      lookback<10 || minimum_gap_atr<0.0 || atr_period<2)
      return false;

   MqlRates rates[];
   if(!V28_LoadRates(symbol,timeframe,lookback,rates))
      return false;

   const double point=SymbolInfoDouble(symbol,SYMBOL_POINT);
   if(point<=0.0) return false;

   const int atr_handle=iATR(symbol,timeframe,atr_period);
   if(atr_handle==INVALID_HANDLE) return false;
   double atr[];
   ArraySetAsSeries(atr,true);
   const int atr_copied=CopyBuffer(atr_handle,0,1,1,atr);
   IndicatorRelease(atr_handle);
   if(atr_copied!=1 || atr[0]<=0.0) return false;

   // shift 1 is the newest closed candle; shift+2 is the oldest
   // candle in the three-candle pattern.
   for(int shift=1;shift<=ArraySize(rates)-3;shift++)
   {
      double lower=0.0;
      double upper=0.0;
      bool matches=false;

      if(direction==1 && rates[shift].low>rates[shift+2].high)
      {
         lower=rates[shift+2].high;
         upper=rates[shift].low;
         matches=true;
      }
      else if(direction==-1 && rates[shift].high<rates[shift+2].low)
      {
         lower=rates[shift].high;
         upper=rates[shift+2].low;
         matches=true;
      }

      if(!matches || upper<=lower ||
         upper-lower<minimum_gap_atr*atr[0])
         continue;

      bool mitigated=false;
      for(int newer=1;newer<shift;newer++)
      {
         if(direction==1 && rates[newer].low<=lower)
         {
            mitigated=true;
            break;
         }
         if(direction==-1 && rates[newer].high>=upper)
         {
            mitigated=true;
            break;
         }
      }
      if(mitigated) continue;

      zone.found=true;
      zone.formation_time=rates[shift].time;
      zone.lower_price=lower;
      zone.upper_price=upper;
      zone.size_points=(upper-lower)/point;
      zone.unmitigated=true;
      return true;
   }
   return false;
}

// Disabled by default: the strategy can run on structure alone.
// When enabled, the signal must have a directional unmitigated FVG.
bool V28_PassOptionalFVG(const bool enabled,
                         const string symbol,
                         const ENUM_TIMEFRAMES timeframe,
                         const int direction,
                         const int lookback,
                         const double minimum_gap_atr,
                         const int atr_period,
                         V28_FVGZone &zone)
{
   if(!enabled)
   {
      zone.found=false;
      zone.unmitigated=false;
      return true;
   }

   return V28_FindLatestFVG(symbol,timeframe,direction,lookback,
                            minimum_gap_atr,atr_period,zone);
}

#endif // V28_EA_OPTIONAL_FVG_MQH


//+------------------------------------------------------------------+
//| EA_SignalQueue.mqh                                               |
//| v28: deterministic sequential priority for confirmed candidates  |
//+------------------------------------------------------------------+
#ifndef V28_EA_SIGNAL_QUEUE_MQH
#define V28_EA_SIGNAL_QUEUE_MQH

enum V28_CandidateStatus
{
   V28_CANDIDATE_NEW=0,
   V28_CANDIDATE_PROCESSING=1,
   V28_CANDIDATE_EXECUTED=2,
   V28_CANDIDATE_REJECTED=3,
   V28_CANDIDATE_STALE=4
};

struct V28_SignalCandidate
{
   string symbol;
   int direction;
   ulong setup_id;
   datetime confirmation_time;
   datetime expiry_time;
   V28_CandidateStatus status;
   string rejection_reason;
};

//+------------------------------------------------------------------+
//| Priority: oldest confirmation, then symbol A-Z, then setup ID.  |
//+------------------------------------------------------------------+
bool V28_CandidateComesBefore(const V28_SignalCandidate &a,
                              const V28_SignalCandidate &b)
{
   if(a.confirmation_time!=b.confirmation_time)
      return (a.confirmation_time<b.confirmation_time);

   if(a.symbol!=b.symbol)
      return (StringCompare(a.symbol,b.symbol,false)<0);

   return (a.setup_id<b.setup_id);
}

//+------------------------------------------------------------------+
//| Stable insertion sort. No simultaneous order sends are allowed. |
//+------------------------------------------------------------------+
void V28_SortSignalCandidates(V28_SignalCandidate &candidates[])
{
   const int total=ArraySize(candidates);
   for(int i=1;i<total;i++)
   {
      V28_SignalCandidate key=candidates[i];
      int j=i-1;
      while(j>=0 && V28_CandidateComesBefore(key,candidates[j]))
      {
         candidates[j+1]=candidates[j];
         j--;
      }
      candidates[j+1]=key;
   }
}

//+------------------------------------------------------------------+
//| Remove expired or malformed candidates before processing.       |
//+------------------------------------------------------------------+
void V28_MarkInvalidCandidates(V28_SignalCandidate &candidates[],
                               const datetime now)
{
   for(int i=0;i<ArraySize(candidates);i++)
   {
      if(candidates[i].status!=V28_CANDIDATE_NEW)
         continue;

      if(candidates[i].symbol=="" || candidates[i].setup_id==0 ||
         (candidates[i].direction!=1 && candidates[i].direction!=-1) ||
         candidates[i].confirmation_time<=0 ||
         candidates[i].expiry_time<=candidates[i].confirmation_time)
      {
         candidates[i].status=V28_CANDIDATE_REJECTED;
         candidates[i].rejection_reason="Malformed signal candidate";
         continue;
      }

      if(now<=0 || now>candidates[i].expiry_time)
      {
         candidates[i].status=V28_CANDIDATE_STALE;
         candidates[i].rejection_reason="Signal expired before processing";
      }
   }
}

#endif // V28_EA_SIGNAL_QUEUE_MQH


//+------------------------------------------------------------------+
//+------------------------------------------------------------------+
//| EA_TradeExecution.mqh                                            |
//| v28: guarded market execution and missing-SL emergency handling  |
//| Depends on EA_TradeReconciliation.mqh and EA_RiskManagement.mqh. |
//+------------------------------------------------------------------+
#ifndef V28_EA_TRADE_EXECUTION_MQH
#define V28_EA_TRADE_EXECUTION_MQH



struct V28_TradeExecutionResult
{
   bool request_checked;
   bool request_sent;
   bool execution_reliable;
   bool protection_confirmed;
   bool emergency_close_confirmed;
   bool block_new_entries;
   uint retcode;
   ulong order_ticket;
   ulong deal_ticket;
   ulong position_ticket;
   double filled_volume;
   double average_fill_price;
   string reason;
};

// Select a filling policy supported by this symbol.
bool V28_SelectFillingPolicy(const string symbol,
                             ENUM_ORDER_TYPE_FILLING &filling)
{
   const long flags=SymbolInfoInteger(symbol,SYMBOL_FILLING_MODE);
   if((flags & SYMBOL_FILLING_FOK)==SYMBOL_FILLING_FOK)
   {
      filling=ORDER_FILLING_FOK;
      return true;
   }
   if((flags & SYMBOL_FILLING_IOC)==SYMBOL_FILLING_IOC)
   {
      filling=ORDER_FILLING_IOC;
      return true;
   }

   const ENUM_SYMBOL_TRADE_EXECUTION execution=
      (ENUM_SYMBOL_TRADE_EXECUTION)SymbolInfoInteger(
         symbol,SYMBOL_TRADE_EXEMODE);
   if(execution!=SYMBOL_TRADE_EXECUTION_MARKET)
   {
      filling=ORDER_FILLING_RETURN;
      return true;
   }
   return false;
}

// Try to attach the intended server-side SL. If that fails, submit a
// full close and verify the position is actually gone.
bool V28_ProtectOrEmergencyClose(const ulong position_ticket,
                                 const string symbol,
                                 const ulong magic_number,
                                 const double intended_sl,
                                 const int deviation_points,
                                 V28_TradeExecutionResult &outcome)
{
   outcome.protection_confirmed=false;
   outcome.emergency_close_confirmed=false;

   if(position_ticket==0 || !PositionSelectByTicket(position_ticket))
   {
      outcome.reason="Filled position cannot be selected; execution state uncertain";
      outcome.block_new_entries=true;
      return false;
   }

   const ENUM_POSITION_TYPE position_type=(ENUM_POSITION_TYPE)
      PositionGetInteger(POSITION_TYPE);
   const double current_tp=PositionGetDouble(POSITION_TP);
   double observed_sl=0.0;

   const double intended_tick_size=SymbolInfoDouble(symbol,SYMBOL_TRADE_TICK_SIZE);
   const double intended_point=SymbolInfoDouble(symbol,SYMBOL_POINT);
   const double sl_tolerance=MathMax(
      (intended_tick_size>0.0 ? intended_tick_size : 0.0),
      (intended_point>0.0 ? intended_point : 0.0));
   const double live_entry_before_repair=PositionGetDouble(POSITION_PRICE_OPEN);

   if(V28_CheckPositionProtection(position_ticket,symbol,magic_number,
                                  observed_sl))
   {
      const bool observed_sl_is_not_looser=
         (position_type==POSITION_TYPE_BUY ?
            observed_sl>=intended_sl-sl_tolerance :
            observed_sl<=intended_sl+sl_tolerance);
      const bool observed_sl_correct_side=
         (position_type==POSITION_TYPE_BUY ?
            observed_sl<live_entry_before_repair :
            observed_sl>live_entry_before_repair);
      if(observed_sl_is_not_looser && observed_sl_correct_side)
      {
         outcome.protection_confirmed=true;
         outcome.reason="Server-side SL verified; intended structural level met or improved";
         return true;
      }
      outcome.reason="Server-side SL is less protective than intended; attempting repair";
   }

   const ENUM_ORDER_TYPE side=(position_type==POSITION_TYPE_BUY ?
      ORDER_TYPE_BUY : ORDER_TYPE_SELL);
   string stop_reason;
   if(!V28_CheckBrokerStopDistance(symbol,side,intended_sl,stop_reason))
   {
      outcome.reason="Cannot safely attach structural SL: "+stop_reason;
   }
   else
   {
      MqlTradeRequest modify_request;
      MqlTradeResult modify_result;
      ZeroMemory(modify_request);
      ZeroMemory(modify_result);

      modify_request.action=TRADE_ACTION_SLTP;
      modify_request.position=position_ticket;
      modify_request.symbol=symbol;
      modify_request.magic=magic_number;
      modify_request.sl=intended_sl;
      modify_request.tp=current_tp;

      ResetLastError();
      if(OrderSend(modify_request,modify_result) &&
         (modify_result.retcode==TRADE_RETCODE_DONE ||
          modify_result.retcode==TRADE_RETCODE_NO_CHANGES))
      {
         if(V28_CheckPositionProtection(position_ticket,symbol,magic_number,
                                        observed_sl))
         {
            if(PositionSelectByTicket(position_ticket))
            {
               const double repaired_entry=PositionGetDouble(POSITION_PRICE_OPEN);
               const bool repaired_sl_is_safe=
                  (position_type==POSITION_TYPE_BUY ?
                     (observed_sl>=intended_sl-sl_tolerance &&
                      observed_sl<repaired_entry) :
                     (observed_sl<=intended_sl+sl_tolerance &&
                      observed_sl>repaired_entry));
               if(repaired_sl_is_safe)
               {
                  outcome.protection_confirmed=true;
                  outcome.reason="Structural SL repaired or verified at intended level";
                  return true;
               }
            }
         }
      }
      outcome.reason=StringFormat(
         "SL repair failed or unverified; retcode=%u error=%d",
         modify_result.retcode,GetLastError());
   }

   // Emergency close: never leave an unprotected position intentionally.
   if(!PositionSelectByTicket(position_ticket))
   {
      outcome.emergency_close_confirmed=true;
      outcome.block_new_entries=false;
      outcome.reason="Position no longer exists after protection attempt";
      return true;
   }

   const double volume=PositionGetDouble(POSITION_VOLUME);
   const ENUM_POSITION_TYPE live_type=(ENUM_POSITION_TYPE)
      PositionGetInteger(POSITION_TYPE);
   MqlTick tick;
   ENUM_ORDER_TYPE_FILLING filling;
   if(volume<=0.0 || !SymbolInfoTick(symbol,tick) ||
      tick.bid<=0.0 || tick.ask<=0.0 ||
      !V28_SelectFillingPolicy(symbol,filling))
   {
      outcome.reason+="; emergency close prerequisites unavailable";
      outcome.block_new_entries=true;
      return false;
   }

   MqlTradeRequest close_request;
   MqlTradeResult close_result;
   ZeroMemory(close_request);
   ZeroMemory(close_result);

   close_request.action=TRADE_ACTION_DEAL;
   close_request.position=position_ticket;
   close_request.symbol=symbol;
   close_request.magic=magic_number;
   close_request.volume=volume;
   close_request.type=(live_type==POSITION_TYPE_BUY ?
      ORDER_TYPE_SELL : ORDER_TYPE_BUY);
   close_request.price=(live_type==POSITION_TYPE_BUY ?
      tick.bid : tick.ask);
   close_request.deviation=(ulong)MathMax(0,deviation_points);
   close_request.type_filling=filling;
   close_request.type_time=ORDER_TIME_GTC;
   close_request.comment="V29 emergency close";

   ResetLastError();
   const bool close_sent=OrderSend(close_request,close_result);
   outcome.retcode=close_result.retcode;

   // Re-read actual account state. A successful send is not enough.
   if(!PositionSelectByTicket(position_ticket))
   {
      outcome.emergency_close_confirmed=true;
      outcome.block_new_entries=false;
      outcome.reason="Unprotected position emergency-closed and absence verified";
      return true;
   }

   double remaining_sl=0.0;
   if(V28_CheckPositionProtection(position_ticket,symbol,magic_number,
                                  remaining_sl) &&
      PositionSelectByTicket(position_ticket))
   {
      const double remaining_entry=PositionGetDouble(POSITION_PRICE_OPEN);
      const bool remaining_sl_meets_intended=
         (live_type==POSITION_TYPE_BUY ?
            (remaining_sl>=intended_sl-sl_tolerance &&
             remaining_sl<remaining_entry) :
            (remaining_sl<=intended_sl+sl_tolerance &&
             remaining_sl>remaining_entry));
      if(remaining_sl_meets_intended)
      {
         outcome.protection_confirmed=true;
         outcome.reason="Emergency close incomplete; remaining volume retains intended structural SL";
         return true;
      }
   }

   outcome.block_new_entries=true;
   outcome.reason=StringFormat(
      "CRITICAL: position remains without verified SL; close_sent=%s retcode=%u error=%d. "
      "New entries must remain blocked.",
      (close_sent ? "true" : "false"),close_result.retcode,GetLastError());
   Print(outcome.reason);
   return false;
}

enum V29_IntentState
{
   V29_INTENT_PREPARED=1,
   V29_INTENT_SENT=2,
   V29_INTENT_FILLED=3,
   V29_INTENT_REJECTED=4,
   V29_INTENT_UNCERTAIN=5
};

struct V29_ExecutionIntent
{
   string symbol;
   ulong setup_id;
   datetime signal_time;
   int direction;
   double volume;
   double stop_loss;
   double take_profit;
   double worst_fill_price;
   double max_risk_money;
   double aggregate_cap_percent;
   int tp_mode;
   double be_trigger_r;
   bool trailing_enabled;
   double trailing_atr_multiple;
   datetime created_at;
   ulong order_ticket;
   ulong deal_ticket;
   uint retcode;
   int state;
};

string V29_IntentFileName(const string symbol,
                          const ulong setup_id,
                          const datetime signal_time)
{
   return V29_StateFileName("INTENT",symbol,
      StringFormat("%I64u_%I64d",setup_id,(long)signal_time));
}

bool V29_SaveExecutionIntent(const V29_ExecutionIntent &intent)
{
   if(intent.symbol=="" || intent.setup_id==0 || intent.signal_time<=0 ||
      (intent.direction!=1 && intent.direction!=-1) ||
      intent.volume<=0.0 || intent.stop_loss<=0.0 ||
      intent.worst_fill_price<=0.0 || intent.max_risk_money<=0.0 ||
      intent.aggregate_cap_percent<=0.0 || intent.aggregate_cap_percent>100.0 ||
      intent.created_at<=0 ||
      intent.state<V29_INTENT_PREPARED ||
      intent.state>V29_INTENT_UNCERTAIN)
      return false;
   const string body=StringFormat(
      "%s|%I64u|%I64d|%d|%.17g|%.17g|%.17g|%.17g|%.17g|%.17g|%d|%.17g|%d|%.17g|%I64d|%I64u|%I64u|%u|%d",
      intent.symbol,intent.setup_id,(long)intent.signal_time,intent.direction,
      intent.volume,intent.stop_loss,intent.take_profit,
      intent.worst_fill_price,intent.max_risk_money,intent.aggregate_cap_percent,
      intent.tp_mode,intent.be_trigger_r,
      (intent.trailing_enabled ? 1 : 0),intent.trailing_atr_multiple,
      (long)intent.created_at,intent.order_ticket,intent.deal_ticket,
      intent.retcode,intent.state);
   return V29_WriteAtomicRecord(V29_IntentFileName(
      intent.symbol,intent.setup_id,intent.signal_time),body);
}

int V29_LoadExecutionIntent(const string symbol,
                            const ulong setup_id,
                            const datetime signal_time,
                            V29_ExecutionIntent &intent)
{
   string body;
   const int status=V29_ReadAtomicRecord(
      V29_IntentFileName(symbol,setup_id,signal_time),body);
   if(status!=1) return status;
   string fields[];
   if(StringSplit(body,'|',fields)!=19 || fields[0]!=symbol ||
      (ulong)StringToInteger(fields[1])!=setup_id ||
      (datetime)StringToInteger(fields[2])!=signal_time)
   {
      g_v29_persistence_corrupt=true;
      g_v29_persistence_reason="Execution-intent snapshot fields or identity are invalid";
      return -1;
   }
   intent.symbol=fields[0];
   intent.setup_id=(ulong)StringToInteger(fields[1]);
   intent.signal_time=(datetime)StringToInteger(fields[2]);
   intent.direction=(int)StringToInteger(fields[3]);
   intent.volume=StringToDouble(fields[4]);
   intent.stop_loss=StringToDouble(fields[5]);
   intent.take_profit=StringToDouble(fields[6]);
   intent.worst_fill_price=StringToDouble(fields[7]);
   intent.max_risk_money=StringToDouble(fields[8]);
   intent.aggregate_cap_percent=StringToDouble(fields[9]);
   intent.tp_mode=(int)StringToInteger(fields[10]);
   intent.be_trigger_r=StringToDouble(fields[11]);
   intent.trailing_enabled=(StringToInteger(fields[12])!=0);
   intent.trailing_atr_multiple=StringToDouble(fields[13]);
   intent.created_at=(datetime)StringToInteger(fields[14]);
   intent.order_ticket=(ulong)StringToInteger(fields[15]);
   intent.deal_ticket=(ulong)StringToInteger(fields[16]);
   intent.retcode=(uint)StringToInteger(fields[17]);
   intent.state=(int)StringToInteger(fields[18]);
   if((intent.direction!=1 && intent.direction!=-1) ||
      intent.volume<=0.0 || intent.stop_loss<=0.0 ||
      intent.worst_fill_price<=0.0 || intent.max_risk_money<=0.0 ||
      intent.aggregate_cap_percent<=0.0 || intent.aggregate_cap_percent>100.0 ||
      intent.created_at<=0 ||
      intent.state<V29_INTENT_PREPARED ||
      intent.state>V29_INTENT_UNCERTAIN)
   {
      g_v29_persistence_corrupt=true;
      g_v29_persistence_reason="Execution-intent snapshot failed semantic validation";
      return -1;
   }
   return 1;
}

bool V29_AddUniqueIntentOrder(const ulong ticket,
                              ulong &candidate_orders[],
                              int &candidate_count)
{
   if(ticket==0) return true;
   for(int i=0;i<candidate_count;i++)
      if(candidate_orders[i]==ticket) return true;
   if(candidate_count>=8) return false;
   if(ArrayResize(candidate_orders,candidate_count+1)!=candidate_count+1)
      return false;
   candidate_orders[candidate_count++]=ticket;
   return true;
}

bool V29_FindOrderForIntent(V29_ExecutionIntent &intent)
{
   const datetime from_time=intent.created_at-30;
   const datetime now=TimeCurrent();
   if(now<=0 || from_time<=0 || !HistorySelect(from_time,now))
      return false;
   const ENUM_ORDER_TYPE wanted=(intent.direction==1 ?
      ORDER_TYPE_BUY : ORDER_TYPE_SELL);
   const ENUM_DEAL_TYPE wanted_deal=(intent.direction==1 ?
      DEAL_TYPE_BUY : DEAL_TYPE_SELL);
   const ENUM_POSITION_TYPE wanted_position=(intent.direction==1 ?
      POSITION_TYPE_BUY : POSITION_TYPE_SELL);
   const string expected_comment=StringFormat("V29%I64u%I64d",
      intent.setup_id,(long)intent.signal_time);
   ulong candidate_orders[];
   ArrayResize(candidate_orders,0);
   int candidate_count=0;

   // Search active orders first.
   for(int i=0;i<OrdersTotal();i++)
   {
      const ulong ticket=OrderGetTicket(i);
      if(ticket==0) return false;
      if((ulong)OrderGetInteger(ORDER_MAGIC)!=EA_MAGIC_NUMBER ||
         OrderGetString(ORDER_SYMBOL)!=intent.symbol ||
         (ENUM_ORDER_TYPE)OrderGetInteger(ORDER_TYPE)!=wanted ||
         OrderGetString(ORDER_COMMENT)!=expected_comment ||
         (datetime)OrderGetInteger(ORDER_TIME_SETUP)<from_time)
         continue;
      if(!V29_AddUniqueIntentOrder(ticket,candidate_orders,candidate_count))
         return false;
   }

   // Search historical orders.
   for(int i=0;i<HistoryOrdersTotal();i++)
   {
      const ulong ticket=HistoryOrderGetTicket(i);
      if(ticket==0) return false;
      if((ulong)HistoryOrderGetInteger(ticket,ORDER_MAGIC)!=EA_MAGIC_NUMBER ||
         HistoryOrderGetString(ticket,ORDER_SYMBOL)!=intent.symbol ||
         (ENUM_ORDER_TYPE)HistoryOrderGetInteger(ticket,ORDER_TYPE)!=wanted ||
         HistoryOrderGetString(ticket,ORDER_COMMENT)!=expected_comment ||
         (datetime)HistoryOrderGetInteger(ticket,ORDER_TIME_SETUP)<from_time)
         continue;
      if(!V29_AddUniqueIntentOrder(ticket,candidate_orders,candidate_count))
         return false;
   }

   // Deals may survive even when the matching order response was not saved.
   for(int i=0;i<HistoryDealsTotal();i++)
   {
      const ulong deal=HistoryDealGetTicket(i);
      if(deal==0) return false;
      if((ulong)HistoryDealGetInteger(deal,DEAL_MAGIC)!=EA_MAGIC_NUMBER ||
         HistoryDealGetString(deal,DEAL_SYMBOL)!=intent.symbol ||
         HistoryDealGetString(deal,DEAL_COMMENT)!=expected_comment ||
         (ENUM_DEAL_TYPE)HistoryDealGetInteger(deal,DEAL_TYPE)!=wanted_deal ||
         (datetime)HistoryDealGetInteger(deal,DEAL_TIME)<from_time)
         continue;
      const ulong order=(ulong)HistoryDealGetInteger(deal,DEAL_ORDER);
      if(!V29_AddUniqueIntentOrder(order,candidate_orders,candidate_count))
         return false;
   }

   // Also search live positions, then link them back through their history.
   for(int i=0;i<PositionsTotal();i++)
   {
      const ulong position_ticket=PositionGetTicket(i);
      if(position_ticket==0) return false;
      if((ulong)PositionGetInteger(POSITION_MAGIC)!=EA_MAGIC_NUMBER ||
         PositionGetString(POSITION_SYMBOL)!=intent.symbol ||
         (ENUM_POSITION_TYPE)PositionGetInteger(POSITION_TYPE)!=wanted_position ||
         PositionGetString(POSITION_COMMENT)!=expected_comment ||
         (datetime)PositionGetInteger(POSITION_TIME)<from_time)
         continue;
      const ulong position_id=(ulong)PositionGetInteger(POSITION_IDENTIFIER);
      if(position_id==0 || !HistorySelectByPosition(position_id))
         return false;
      for(int j=0;j<HistoryDealsTotal();j++)
      {
         const ulong deal=HistoryDealGetTicket(j);
         if(deal==0) return false;
         if((ulong)HistoryDealGetInteger(deal,DEAL_MAGIC)==EA_MAGIC_NUMBER &&
            HistoryDealGetString(deal,DEAL_SYMBOL)==intent.symbol &&
            (ulong)HistoryDealGetInteger(deal,DEAL_POSITION_ID)==position_id)
         {
            const ulong order=(ulong)HistoryDealGetInteger(deal,DEAL_ORDER);
            if(!V29_AddUniqueIntentOrder(order,candidate_orders,candidate_count))
               return false;
         }
      }
   }

   if(candidate_count!=1)
      return false;
   intent.order_ticket=candidate_orders[0];

   // Refresh the full history window after any HistorySelectByPosition call.
   if(!HistorySelect(from_time,now))
      return false;
   for(int i=0;i<HistoryDealsTotal();i++)
   {
      const ulong deal=HistoryDealGetTicket(i);
      if(deal==0) return false;
      if((ulong)HistoryDealGetInteger(deal,DEAL_ORDER)==intent.order_ticket &&
         (ulong)HistoryDealGetInteger(deal,DEAL_MAGIC)==EA_MAGIC_NUMBER &&
         HistoryDealGetString(deal,DEAL_SYMBOL)==intent.symbol)
      {
         intent.deal_ticket=deal;
         break;
      }
   }
   return true;
}

// Send a market order only after all upstream checks and while the
// caller owns the shared entry lock. This function never releases it.
// Close a position by ticket and verify that the server removed it.
// Used only when the actual fill exceeds the pre-authorized risk budget.
bool V28_ForceClosePosition(const ulong position_ticket,
                            const string symbol,
                            const ulong magic_number,
                            const int deviation_points,
                            string &reason)
{
   reason="";
   if(position_ticket==0 || !PositionSelectByTicket(position_ticket) ||
      PositionGetString(POSITION_SYMBOL)!=symbol ||
      (ulong)PositionGetInteger(POSITION_MAGIC)!=magic_number)
   {
      reason="Position identity unavailable for emergency risk close";
      return false;
   }

   const double volume=PositionGetDouble(POSITION_VOLUME);
   const ENUM_POSITION_TYPE type=(ENUM_POSITION_TYPE)
      PositionGetInteger(POSITION_TYPE);
   MqlTick tick;
   ENUM_ORDER_TYPE_FILLING filling;
   if(volume<=0.0 || !SymbolInfoTick(symbol,tick) ||
      tick.bid<=0.0 || tick.ask<=0.0 ||
      !V28_SelectFillingPolicy(symbol,filling))
   {
      reason="Emergency risk close prerequisites unavailable";
      return false;
   }

   MqlTradeRequest request;
   MqlTradeResult result;
   ZeroMemory(request);
   ZeroMemory(result);
   request.action=TRADE_ACTION_DEAL;
   request.position=position_ticket;
   request.symbol=symbol;
   request.magic=magic_number;
   request.volume=volume;
   request.type=(type==POSITION_TYPE_BUY ? ORDER_TYPE_SELL : ORDER_TYPE_BUY);
   request.price=(type==POSITION_TYPE_BUY ? tick.bid : tick.ask);
   request.deviation=(ulong)MathMax(0,deviation_points);
   request.type_filling=filling;
   request.type_time=ORDER_TIME_GTC;
   request.comment="V29 risk-overrun close";

   ResetLastError();
   const bool sent=OrderSend(request,result);
   if(!PositionSelectByTicket(position_ticket))
   {
      reason="Risk-overrun position closed; absence verified";
      return true;
   }

   reason=StringFormat(
      "Risk-overrun emergency close not confirmed; sent=%s retcode=%u error=%d",
      (sent ? "true" : "false"),result.retcode,GetLastError());
   return false;
}

bool V28_SendProtectedMarketOrder(const string symbol,
                                  const ENUM_ORDER_TYPE order_type,
                                  const double volume,
                                  const double stop_loss,
                                  const double take_profit,
                                  const double worst_fill_price,
                                  const double max_risk_money,
                                  const double aggregate_cap_percent,
                                  const ulong magic_number,
                                  const int deviation_points,
                                  const ulong setup_id,
                                  const datetime signal_time,
                                  const int tp_mode,
                                  const double be_trigger_r,
                                  const bool trailing_enabled,
                                  const double trailing_atr_multiple,
                                  V28_TradeExecutionResult &outcome)
{
   outcome.request_checked=false;
   outcome.request_sent=false;
   outcome.execution_reliable=false;
   outcome.protection_confirmed=false;
   outcome.emergency_close_confirmed=false;
   outcome.block_new_entries=false;
   outcome.retcode=0;
   outcome.order_ticket=0;
   outcome.deal_ticket=0;
   outcome.position_ticket=0;
   outcome.filled_volume=0.0;
   outcome.average_fill_price=0.0;
   outcome.reason="Execution not started";

   if(symbol=="" || volume<=0.0 || stop_loss<=0.0 ||
      magic_number==0 || setup_id==0 || signal_time<=0 || max_risk_money<=0.0 ||
      aggregate_cap_percent<=0.0 || aggregate_cap_percent>100.0 ||
      (order_type!=ORDER_TYPE_BUY && order_type!=ORDER_TYPE_SELL))
   {
      outcome.reason="Invalid order parameters";
      return false;
   }

   string stop_reason;
   MqlTick tick;
   if(!SymbolInfoTick(symbol,tick) || tick.bid<=0.0 || tick.ask<=0.0)
   {
      outcome.reason="No valid quote at order submission";
      return false;
   }

   const double point=SymbolInfoDouble(symbol,SYMBOL_POINT);
   const double allowed_deviation=(double)MathMax(0,deviation_points);
   if(point<=0.0 || worst_fill_price<=0.0 ||
      (order_type==ORDER_TYPE_BUY &&
       tick.ask+allowed_deviation*point>worst_fill_price+point*0.1) ||
      (order_type==ORDER_TYPE_SELL &&
       tick.bid-allowed_deviation*point<worst_fill_price-point*0.1))
   {
      outcome.reason="Quote moved beyond the risk-sized worst-fill price; no late entry";
      return false;
   }

   ENUM_ORDER_TYPE_FILLING filling;
   if(!V28_SelectFillingPolicy(symbol,filling))
   {
      outcome.reason="No supported filling policy for this symbol";
      return false;
   }

   // Validate broker distance against the same fresh quote used to build
   // the request, then OrderCheck and OrderSend use that unchanged price.
   if(!V28_CheckBrokerStopDistance(symbol,order_type,stop_loss,stop_reason))
   {
      outcome.reason=stop_reason;
      return false;
   }

   MqlTradeRequest request;
   MqlTradeCheckResult check;
   MqlTradeResult result;
   ZeroMemory(request);
   ZeroMemory(check);
   ZeroMemory(result);

   request.action=TRADE_ACTION_DEAL;
   request.symbol=symbol;
   request.magic=magic_number;
   request.volume=volume;
   request.type=order_type;
   request.price=(order_type==ORDER_TYPE_BUY ? tick.ask : tick.bid);
   request.sl=stop_loss;
   request.tp=take_profit;
   request.deviation=(ulong)MathMax(0,deviation_points);
   request.type_filling=filling;
   request.type_time=ORDER_TIME_GTC;
   request.comment=StringFormat("V29%I64u%I64d",setup_id,(long)signal_time);

   ResetLastError();
   if(!OrderCheck(request,check) ||
      check.retcode!=TRADE_RETCODE_DONE)
   {
      outcome.reason=StringFormat(
         "OrderCheck rejected request: retcode=%u comment=%s error=%d",
         check.retcode,check.comment,GetLastError());
      outcome.retcode=check.retcode;
      return false;
   }
   outcome.request_checked=true;

   V29_ExecutionIntent intent;
   intent.symbol=symbol;
   intent.setup_id=setup_id;
   intent.signal_time=signal_time;
   intent.direction=(order_type==ORDER_TYPE_BUY ? 1 : -1);
   intent.volume=volume;
   intent.stop_loss=stop_loss;
   intent.take_profit=take_profit;
   intent.worst_fill_price=worst_fill_price;
   intent.max_risk_money=max_risk_money;
   intent.aggregate_cap_percent=aggregate_cap_percent;
   intent.tp_mode=tp_mode;
   intent.be_trigger_r=be_trigger_r;
   intent.trailing_enabled=trailing_enabled;
   intent.trailing_atr_multiple=trailing_atr_multiple;
   intent.created_at=TimeCurrent();
   intent.order_ticket=0;
   intent.deal_ticket=0;
   intent.retcode=0;
   intent.state=V29_INTENT_PREPARED;
   if(!V29_SaveExecutionIntent(intent))
   {
      outcome.reason="Could not persist execution intent before OrderSend; request not sent";
      outcome.block_new_entries=true;
      return false;
   }

   // Keep the exact checked quote in the request. Refreshing it after
   // OrderCheck would invalidate the check and reset the deviation anchor.
   // From this point onward, a transport failure may leave the server
   // outcome uncertain; keep the global entry gate closed until reconciled.
   outcome.block_new_entries=true;
   ResetLastError();
   const bool sent=OrderSend(request,result);
   outcome.request_sent=sent;
   outcome.retcode=result.retcode;
   outcome.order_ticket=result.order;
   outcome.deal_ticket=result.deal;
   intent.order_ticket=result.order;
   intent.deal_ticket=result.deal;
   intent.retcode=result.retcode;
   intent.state=(!sent || result.retcode==TRADE_RETCODE_TIMEOUT ||
                 result.retcode==TRADE_RETCODE_CONNECTION ?
                    V29_INTENT_UNCERTAIN : V29_INTENT_SENT);
   if(sent && result.retcode!=TRADE_RETCODE_DONE &&
      result.retcode!=TRADE_RETCODE_DONE_PARTIAL &&
      result.retcode!=TRADE_RETCODE_PLACED &&
      result.retcode!=TRADE_RETCODE_TIMEOUT &&
      result.retcode!=TRADE_RETCODE_CONNECTION)
      intent.state=V29_INTENT_REJECTED;
   if(!V29_SaveExecutionIntent(intent))
   {
      outcome.reason="OrderSend returned, but execution tickets could not be persisted; reconciliation required";
      outcome.block_new_entries=true;
      return false;
   }

   if(!sent || (result.retcode!=TRADE_RETCODE_DONE &&
                result.retcode!=TRADE_RETCODE_DONE_PARTIAL &&
                result.retcode!=TRADE_RETCODE_PLACED))
   {
      // A clear server rejection is safe to retry only with a fresh
      // signal. Timeout/connection failures remain uncertain.
      if(sent && result.retcode!=TRADE_RETCODE_TIMEOUT &&
         result.retcode!=TRADE_RETCODE_CONNECTION)
         outcome.block_new_entries=false;
      outcome.reason=StringFormat(
         "OrderSend not accepted: retcode=%u comment=%s error=%d",
         result.retcode,result.comment,GetLastError());
      return false;
   }

   V28_ExecutionSnapshot execution;
   if(!V28_ReconcileOrder(result.order,result.deal,symbol,
                          magic_number,execution) ||
      !execution.reliable)
   {
      intent.state=V29_INTENT_UNCERTAIN;
      V29_SaveExecutionIntent(intent);
      outcome.reason="Execution reconciliation uncertain: "+execution.reason;
      outcome.block_new_entries=true;
      return false;
   }

   outcome.execution_reliable=true;
   outcome.filled_volume=execution.filled_volume;
   outcome.average_fill_price=execution.average_fill_price;

   if(execution.state==V28_EXEC_REJECTED ||
      execution.state==V28_EXEC_CANCELLED ||
      execution.state==V28_EXEC_PENDING)
   {
      intent.state=(execution.state==V28_EXEC_PENDING ? V29_INTENT_SENT : V29_INTENT_REJECTED);
      V29_SaveExecutionIntent(intent);
      outcome.reason="No confirmed market fill: "+execution.reason;
      outcome.block_new_entries=(execution.state==V28_EXEC_PENDING);
      return false;
   }

   if(execution.state!=V28_EXEC_FILLED &&
      execution.state!=V28_EXEC_PARTIAL)
   {
      intent.state=V29_INTENT_UNCERTAIN;
      V29_SaveExecutionIntent(intent);
      outcome.reason="Unexpected execution state; entries blocked";
      outcome.block_new_entries=true;
      return false;
   }

   bool position_scan_reliable=true;
   if(!execution.position_found ||
      !V28_FindPositionByIdentifier(execution.position_identifier,
                                    outcome.position_ticket,
                                    position_scan_reliable) ||
      !position_scan_reliable)
   {
      intent.state=V29_INTENT_UNCERTAIN;
      V29_SaveExecutionIntent(intent);
      outcome.reason="Fill reported but live position cannot be reconciled";
      outcome.block_new_entries=true;
      return false;
   }

   if(!V28_ProtectOrEmergencyClose(outcome.position_ticket,symbol,
                                   magic_number,stop_loss,
                                   deviation_points,outcome))
   {
      intent.state=V29_INTENT_UNCERTAIN;
      V29_SaveExecutionIntent(intent);
      outcome.block_new_entries=true;
      return false;
   }

   // Market/Exchange Execution may ignore request.price and deviation.
   // Therefore verify the actual server fill against the risk budget after
   // the position has a confirmed server-side SL.
   if(!PositionSelectByTicket(outcome.position_ticket))
   {
      outcome.reason="Position disappeared before post-fill risk verification";
      outcome.block_new_entries=true;
      return false;
   }
   const ENUM_POSITION_TYPE live_type=(ENUM_POSITION_TYPE)
      PositionGetInteger(POSITION_TYPE);
   const ENUM_ORDER_TYPE live_order_type=(live_type==POSITION_TYPE_BUY ?
      ORDER_TYPE_BUY : ORDER_TYPE_SELL);
   const double live_volume=PositionGetDouble(POSITION_VOLUME);
   const double live_entry=PositionGetDouble(POSITION_PRICE_OPEN);
   const double live_sl=PositionGetDouble(POSITION_SL);
   double live_pnl_at_sl=0.0;
   if(live_volume<=0.0 || live_entry<=0.0 || live_sl<=0.0 ||
      !OrderCalcProfit(live_order_type,symbol,live_volume,
                       live_entry,live_sl,live_pnl_at_sl))
   {
      outcome.reason="Actual fill risk using the server SL could not be calculated; entries blocked";
      outcome.block_new_entries=true;
      return false;
   }
   const bool live_sl_wrong_side=
      (live_type==POSITION_TYPE_BUY && live_sl>=live_entry) ||
      (live_type==POSITION_TYPE_SELL && live_sl<=live_entry);
   const double actual_risk=MathMax(0.0,-live_pnl_at_sl);
   if(live_sl_wrong_side || actual_risk>max_risk_money+V29_RiskMoneyTolerance(max_risk_money))
   {
      string close_reason;
      const bool closed=V28_ForceClosePosition(
         outcome.position_ticket,symbol,magic_number,
         deviation_points,close_reason);
      outcome.emergency_close_confirmed=closed;
      // A verified full close resolves this individual overrun. Keep the
      // global entry gate closed only when the close itself is uncertain.
      outcome.block_new_entries=!closed;
      intent.state=(closed ? V29_INTENT_REJECTED : V29_INTENT_UNCERTAIN);
      V29_SaveExecutionIntent(intent);
      outcome.reason=StringFormat(
         "Actual fill invalidates SL side or exceeds risk budget (risk %.2f / max %.2f). %s",
         actual_risk,max_risk_money,close_reason);
      return false;
   }

   if(execution.state==V28_EXEC_PARTIAL &&
      execution.server_order_state==ORDER_STATE_PARTIAL &&
      execution.remaining_volume>MathMax(SymbolInfoDouble(symbol,SYMBOL_VOLUME_STEP),0.00000001)*0.5)
   {
      intent.state=V29_INTENT_UNCERTAIN;
      V29_SaveExecutionIntent(intent);
      outcome.reason="Partial fill is protected, but the server order still has an unfilled remainder; new entries blocked";
      outcome.block_new_entries=true;
      return false;
   }

   intent.state=V29_INTENT_FILLED;
   if(!V29_SaveExecutionIntent(intent))
   {
      outcome.reason="Position is protected, but final execution-intent state could not be persisted";
      outcome.block_new_entries=true;
      return false;
   }
   outcome.reason=(execution.state==V28_EXEC_PARTIAL ?
      "Partial fill reconciled; remaining position protection verified" :
      "Full fill reconciled; server-side SL protection verified");
   outcome.block_new_entries=false;
   return true;
}

// Run on initialization, ticks and trade-transaction callbacks.
// Any EA-owned live position without a valid server-side SL is closed.
// Existing positions with valid SL continue to be managed normally.
bool V28_SafetySweepUnprotectedPositions(const ulong magic_number,
                                         const int deviation_points)
{
   if(magic_number==0) return false;
   bool all_safe=true;

   for(int i=PositionsTotal()-1;i>=0;i--)
   {
      const ulong ticket=PositionGetTicket(i);
      if(ticket==0)
      {
         all_safe=false;
         continue;
      }

      if((ulong)PositionGetInteger(POSITION_MAGIC)!=magic_number)
         continue;

      const string symbol=PositionGetString(POSITION_SYMBOL);
      double observed_sl=0.0;
      if(V28_CheckPositionProtection(ticket,symbol,magic_number,observed_sl))
         continue;

      V28_TradeExecutionResult emergency;
      emergency.block_new_entries=true;
      if(!V28_ProtectOrEmergencyClose(ticket,symbol,magic_number,0.0,
                                      deviation_points,emergency))
      {
         all_safe=false;
         PrintFormat("V29 SAFETY SWEEP FAILED | ticket=%I64u | %s",
                     ticket,emergency.reason);
      }
      else
      {
         PrintFormat("V29 SAFETY SWEEP ACTION | ticket=%I64u | %s",
                     ticket,emergency.reason);
      }
   }
   return all_safe;
}

#endif // V28_EA_TRADE_EXECUTION_MQH


//| EA_PositionManagement.mqh                                        |
//| v28: TP selection, persistent initial R, break-even and trailing |
//+------------------------------------------------------------------+
#ifndef V28_EA_POSITION_MANAGEMENT_MQH
#define V28_EA_POSITION_MANAGEMENT_MQH

enum V28_TPMode
{
   V28_TP_1R=1,
   V28_TP_1_5R=2,
   V28_TP_2R=3,
   V28_TP_STRUCTURAL=4
};

struct V28_PositionPlan
{
   ulong position_identifier;
   string symbol;
   int direction;
   double initial_entry;
   double initial_sl;
   double initial_tp;
   double initial_volume;
   double initial_risk_distance;
   int tp_mode;
   double be_trigger_r;
   bool trailing_enabled;
   double trailing_atr_multiple;
   long revision;
};

string V29_PositionPlanFileName(const string symbol,
                               const ulong position_identifier)
{
   return V29_StateFileName("PLAN",symbol,
      StringFormat("%I64u",position_identifier));
}

bool V29_SavePositionPlanSnapshot(const V28_PositionPlan &plan)
{
   const string body=StringFormat(
      "%I64u|%s|%d|%.17g|%.17g|%.17g|%.17g|%.17g|%d|%.17g|%d|%.17g",
      plan.position_identifier,plan.symbol,plan.direction,
      plan.initial_entry,plan.initial_sl,plan.initial_tp,
      plan.initial_volume,plan.initial_risk_distance,plan.tp_mode,
      plan.be_trigger_r,(plan.trailing_enabled ? 1 : 0),
      plan.trailing_atr_multiple);
   const string lock_base=V28_SetupKey(plan.symbol,
      StringFormat("PLAN.%I64u",plan.position_identifier));
   double lease_value=0.0;
   if(!V28_AcquireSetupWriteLock(lock_base,lease_value))
      return false;
   const bool saved=V29_WriteAtomicRecord(
      V29_PositionPlanFileName(plan.symbol,plan.position_identifier),body);
   V28_ReleaseSetupWriteLock(lock_base,lease_value);
   return saved;
}

// Returns 1 for a valid plan, 0 when absent, and -1 when corrupt.
int V29_LoadPositionPlanSnapshot(const string symbol,
                                 const ulong position_identifier,
                                 V28_PositionPlan &plan)
{
   string body;
   const int status=V29_ReadAtomicRecord(
      V29_PositionPlanFileName(symbol,position_identifier),body);
   if(status!=1) return status;
   string fields[];
   if(StringSplit(body,'|',fields)!=12 ||
      fields[1]!=symbol ||
      (ulong)StringToInteger(fields[0])!=position_identifier)
   {
      g_v29_persistence_corrupt=true;
      g_v29_persistence_reason="Position plan snapshot fields or identity are invalid";
      return -1;
   }
   plan.position_identifier=position_identifier;
   plan.symbol=fields[1];
   plan.direction=(int)StringToInteger(fields[2]);
   plan.initial_entry=StringToDouble(fields[3]);
   plan.initial_sl=StringToDouble(fields[4]);
   plan.initial_tp=StringToDouble(fields[5]);
   plan.initial_volume=StringToDouble(fields[6]);
   plan.initial_risk_distance=StringToDouble(fields[7]);
   plan.tp_mode=(int)StringToInteger(fields[8]);
   plan.be_trigger_r=StringToDouble(fields[9]);
   plan.trailing_enabled=(StringToInteger(fields[10])!=0);
   plan.trailing_atr_multiple=StringToDouble(fields[11]);
   plan.revision=(long)TimeLocal();
   if((plan.direction!=1 && plan.direction!=-1) ||
      plan.initial_entry<=0.0 || plan.initial_sl<=0.0 ||
      plan.initial_volume<=0.0 || plan.initial_risk_distance<=0.0 ||
      plan.be_trigger_r<0.0 || plan.trailing_atr_multiple<0.0)
   {
      g_v29_persistence_corrupt=true;
      g_v29_persistence_reason="Position plan snapshot failed semantic validation";
      return -1;
   }
   return 1;
}

// Compute target from initial risk or a confirmed opposite M5 swing.
bool V28_ComputeTakeProfit(const string symbol,
                           const int direction,
                           const double entry,
                           const double stop_loss,
                           const V28_TPMode mode,
                           const double structural_target,
                           const double minimum_structural_distance_r,
                           double &take_profit)
{
   take_profit=0.0;
   if(symbol=="" || (direction!=1 && direction!=-1) ||
      entry<=0.0 || stop_loss<=0.0 ||
      minimum_structural_distance_r<0.0)
      return false;

   const double risk_distance=(direction==1 ?
      entry-stop_loss : stop_loss-entry);
   if(risk_distance<=0.0) return false;

   double raw_target=0.0;
   if(mode==V28_TP_1R)
      raw_target=(direction==1 ? entry+risk_distance : entry-risk_distance);
   else if(mode==V28_TP_1_5R)
      raw_target=(direction==1 ? entry+1.5*risk_distance :
                                 entry-1.5*risk_distance);
   else if(mode==V28_TP_2R)
      raw_target=(direction==1 ? entry+2.0*risk_distance :
                                 entry-2.0*risk_distance);
   else if(mode==V28_TP_STRUCTURAL)
   {
      if(structural_target<=0.0) return false;
      const double target_distance=(direction==1 ?
         structural_target-entry : entry-structural_target);
      if(target_distance<=0.0 ||
         target_distance<minimum_structural_distance_r*risk_distance)
         return false;
      raw_target=structural_target;
   }
   else return false;

   const double tick_size=SymbolInfoDouble(symbol,SYMBOL_TRADE_TICK_SIZE);
   const int digits=(int)SymbolInfoInteger(symbol,SYMBOL_DIGITS);
   if(tick_size<=0.0 || digits<0) return false;

   // Round outward from entry so the target is not made closer.
   if(direction==1)
      raw_target=MathCeil(raw_target/tick_size)*tick_size;
   else
      raw_target=MathFloor(raw_target/tick_size)*tick_size;

   take_profit=NormalizeDouble(raw_target,digits);
   return (direction==1 ? take_profit>entry : take_profit<entry);
}

string V28_PositionPlanKey(const ulong magic_number,
                           const ulong position_identifier,
                           const string field)
{
   return StringFormat("V29.PLAN.%I64u.%I64u.%s",
                       magic_number,position_identifier,field);
}

// Persist the original risk reference. Do not derive R from a moved SL.
bool V28_SavePositionPlan(const ulong magic_number,
                          const V28_PositionPlan &plan)
{
   if(magic_number==0 || plan.position_identifier==0 ||
      plan.symbol=="" || (plan.direction!=1 && plan.direction!=-1) ||
      plan.initial_entry<=0.0 || plan.initial_sl<=0.0 ||
      plan.initial_volume<=0.0 || plan.initial_risk_distance<=0.0 ||
      plan.be_trigger_r<0.0 || plan.trailing_atr_multiple<0.0)
      return false;

   if(!V29_SavePositionPlanSnapshot(plan))
   {
      Print("V29 CRITICAL: durable position-plan snapshot write failed.");
      return false;
   }
   const string base=V28_PositionPlanKey(
      magic_number,plan.position_identifier,"P");
   const string revision_key=base+".rev";

   if(GlobalVariableSet(revision_key,0.0)==0) return false;
   if(GlobalVariableSet(base+".entry",plan.initial_entry)==0) return false;
   if(GlobalVariableSet(base+".sl",plan.initial_sl)==0) return false;
   if(GlobalVariableSet(base+".tp",plan.initial_tp)==0) return false;
   if(GlobalVariableSet(base+".volume",plan.initial_volume)==0) return false;
   if(GlobalVariableSet(base+".risk",plan.initial_risk_distance)==0) return false;
   if(GlobalVariableSet(base+".dir",(double)plan.direction)==0) return false;
   if(GlobalVariableSet(base+".mode",(double)plan.tp_mode)==0) return false;
   if(GlobalVariableSet(base+".be",plan.be_trigger_r)==0) return false;
   if(GlobalVariableSet(base+".trail",(plan.trailing_enabled ? 1.0 : 0.0))==0)
      return false;
   if(GlobalVariableSet(base+".atr",plan.trailing_atr_multiple)==0) return false;
   const long next_revision=(long)TimeLocal()*1000000+
      (long)(GetMicrosecondCount()%1000000);
   if(GlobalVariableSet(revision_key,(double)next_revision)==0) return false;

   GlobalVariablesFlush();
   return true;
}

bool V28_LoadPositionPlan(const ulong magic_number,
                          const ulong position_identifier,
                          const string symbol,
                          V28_PositionPlan &plan)
{
   const int snapshot_status=V29_LoadPositionPlanSnapshot(
      symbol,position_identifier,plan);
   if(snapshot_status==1) return true;
   if(snapshot_status<0) return false;

   const string base=V28_PositionPlanKey(
      magic_number,position_identifier,"P");
   const string keys[11]=
   {
      base+".entry",base+".sl",base+".tp",base+".volume",
      base+".risk",base+".dir",base+".mode",base+".be",
      base+".trail",base+".atr",base+".rev"
   };
   int legacy_plan_fields=0;
   for(int i=0;i<ArraySize(keys);i++)
      if(GlobalVariableCheck(keys[i])) legacy_plan_fields++;
   if(legacy_plan_fields==0) return false;
   if(legacy_plan_fields!=ArraySize(keys))
   {
      g_v29_persistence_corrupt=true;
      g_v29_persistence_reason="Legacy position plan is incomplete";
      return false;
   }

   const double revision_before=GlobalVariableGet(base+".rev");
   if(revision_before<=0.0)
   {
      g_v29_persistence_corrupt=true;
      g_v29_persistence_reason="Legacy position plan has an invalid commit marker";
      return false;
   }
   plan.position_identifier=position_identifier;
   plan.symbol=symbol;
   plan.initial_entry=GlobalVariableGet(base+".entry");
   plan.initial_sl=GlobalVariableGet(base+".sl");
   plan.initial_tp=GlobalVariableGet(base+".tp");
   plan.initial_volume=GlobalVariableGet(base+".volume");
   plan.initial_risk_distance=GlobalVariableGet(base+".risk");
   plan.direction=(int)GlobalVariableGet(base+".dir");
   plan.tp_mode=(int)GlobalVariableGet(base+".mode");
   plan.be_trigger_r=GlobalVariableGet(base+".be");
   plan.trailing_enabled=(GlobalVariableGet(base+".trail")>0.5);
   plan.trailing_atr_multiple=GlobalVariableGet(base+".atr");
   const double revision_after=GlobalVariableGet(base+".rev");
   if(revision_after<=0.0 || revision_after!=revision_before)
   {
      g_v29_persistence_corrupt=true;
      g_v29_persistence_reason="Legacy position plan changed during read";
      return false;
   }
   plan.revision=(long)revision_after;

   if(plan.revision<=0 || plan.initial_entry<=0.0 ||
      plan.initial_sl<=0.0 || plan.initial_volume<=0.0 ||
      plan.initial_risk_distance<=0.0 ||
      (plan.direction!=1 && plan.direction!=-1))
   {
      g_v29_persistence_corrupt=true;
      g_v29_persistence_reason="Legacy position plan failed semantic validation";
      return false;
   }
   if(!V29_SavePositionPlanSnapshot(plan))
   {
      g_v29_persistence_corrupt=true;
      g_v29_persistence_reason="Legacy position plan could not be migrated to durable storage";
      return false;
   }
   return true;
}

// Reconstruct the original SL/risk reference from server history when a local
// plan is missing. Unknown BE/trailing settings are deliberately disabled:
// the existing server-side SL remains authoritative and is never loosened.
bool V29_ReconstructPositionPlanFromHistory(const ulong magic_number,
                                             const ulong position_identifier,
                                             const string symbol,
                                             V28_PositionPlan &plan)
{
   if(magic_number==0 || position_identifier==0 || symbol=="" ||
      !HistorySelectByPosition(position_identifier))
      return false;

   double total_volume=0.0;
   double weighted_entry=0.0;
   ulong entry_order=0;
   datetime first_entry_time=0;
   int direction=0;

   for(int i=0;i<HistoryDealsTotal();i++)
   {
      const ulong deal=HistoryDealGetTicket(i);
      if(deal==0) return false;
      if((ulong)HistoryDealGetInteger(deal,DEAL_POSITION_ID)!=position_identifier ||
         (ulong)HistoryDealGetInteger(deal,DEAL_MAGIC)!=magic_number ||
         HistoryDealGetString(deal,DEAL_SYMBOL)!=symbol)
         continue;
      const ENUM_DEAL_ENTRY deal_entry=(ENUM_DEAL_ENTRY)
         HistoryDealGetInteger(deal,DEAL_ENTRY);
      if(deal_entry!=DEAL_ENTRY_IN) continue;
      const ENUM_DEAL_TYPE deal_type=(ENUM_DEAL_TYPE)
         HistoryDealGetInteger(deal,DEAL_TYPE);
      if(deal_type!=DEAL_TYPE_BUY && deal_type!=DEAL_TYPE_SELL)
         return false;
      const int deal_direction=(deal_type==DEAL_TYPE_BUY ? 1 : -1);
      if(direction!=0 && direction!=deal_direction) return false;
      direction=deal_direction;
      const double volume=HistoryDealGetDouble(deal,DEAL_VOLUME);
      const double price=HistoryDealGetDouble(deal,DEAL_PRICE);
      if(volume<=0.0 || price<=0.0) return false;
      total_volume+=volume;
      weighted_entry+=volume*price;
      const datetime deal_time=(datetime)HistoryDealGetInteger(deal,DEAL_TIME);
      if(first_entry_time==0 || deal_time<first_entry_time)
      {
         first_entry_time=deal_time;
         entry_order=(ulong)HistoryDealGetInteger(deal,DEAL_ORDER);
      }
   }

   if(total_volume<=0.0 || weighted_entry<=0.0 ||
      entry_order==0 || !HistoryOrderSelect(entry_order))
      return false;

   if((ulong)HistoryOrderGetInteger(entry_order,ORDER_MAGIC)!=magic_number ||
      HistoryOrderGetString(entry_order,ORDER_SYMBOL)!=symbol)
      return false;
   const double original_sl=HistoryOrderGetDouble(entry_order,ORDER_SL);
   const double original_tp=HistoryOrderGetDouble(entry_order,ORDER_TP);
   const double initial_entry=weighted_entry/total_volume;
   const double risk_distance=MathAbs(initial_entry-original_sl);
   if(original_sl<=0.0 || risk_distance<=0.0 ||
      (direction==1 && original_sl>=initial_entry) ||
      (direction==-1 && original_sl<=initial_entry))
      return false;

   plan.position_identifier=position_identifier;
   plan.symbol=symbol;
   plan.direction=direction;
   plan.initial_entry=initial_entry;
   plan.initial_sl=original_sl;
   plan.initial_tp=original_tp;
   plan.initial_volume=total_volume;
   plan.initial_risk_distance=risk_distance;
   plan.tp_mode=V28_TP_1R;
   plan.be_trigger_r=1000000.0; // unknown historical BE setting: disable movement
   plan.trailing_enabled=false;
   plan.trailing_atr_multiple=0.0;
   plan.revision=(long)TimeLocal();

   if(!V29_SavePositionPlanSnapshot(plan))
      return false;
   g_v29_persistence_corrupt=true;
   g_v29_persistence_reason="Position plan recovered from history, but BE/trailing settings are unavailable; server SL retained";
   V29_LogTradingEvent(symbol,0,direction,PERIOD_CURRENT,
      "POSITION_PLAN","BLOCKED",g_v29_persistence_reason,
      StringFormat("position=%I64u | original server SL retained | BE/trailing disabled",
         position_identifier));
   PrintFormat("V29 POSITION PLAN RECOVERED FROM SERVER HISTORY | position=%I64u | original SL retained | BE/trailing not restored | new entries blocked",
               position_identifier);
   return true;
}

// Modify only in the protective direction. Never widen the SL.
bool V28_ModifyPositionSL(const ulong ticket,
                          const string symbol,
                          const ulong magic_number,
                          const double new_sl)
{
   if(ticket==0 || new_sl<=0.0 || !PositionSelectByTicket(ticket))
      return false;
   if(PositionGetString(POSITION_SYMBOL)!=symbol ||
      (ulong)PositionGetInteger(POSITION_MAGIC)!=magic_number)
      return false;

   const ENUM_POSITION_TYPE type=(ENUM_POSITION_TYPE)
      PositionGetInteger(POSITION_TYPE);
   const double current_sl=PositionGetDouble(POSITION_SL);
   if(type==POSITION_TYPE_BUY && current_sl>0.0 && new_sl<=current_sl)
      return false;
   if(type==POSITION_TYPE_SELL && current_sl>0.0 && new_sl>=current_sl)
      return false;

   MqlTradeRequest request;
   MqlTradeResult result;
   ZeroMemory(request);
   ZeroMemory(result);
   request.action=TRADE_ACTION_SLTP;
   request.position=ticket;
   request.symbol=symbol;
   request.magic=magic_number;
   request.sl=new_sl;
   request.tp=PositionGetDouble(POSITION_TP);

   ResetLastError();
   if(!OrderSend(request,result) ||
      (result.retcode!=TRADE_RETCODE_DONE &&
       result.retcode!=TRADE_RETCODE_NO_CHANGES))
   {
      PrintFormat("V29 SL MODIFY FAILED | ticket=%I64u | retcode=%u | error=%d",
                  ticket,result.retcode,GetLastError());
      return false;
   }

   if(!PositionSelectByTicket(ticket)) return false;
   const double verified=PositionGetDouble(POSITION_SL);
   if(type==POSITION_TYPE_BUY) return (verified>=new_sl);
   return (verified<=new_sl && verified>0.0);
}

// Manage BE and optional ATR trailing using closed M5 ATR only.
bool V28_ManagePosition(const ulong ticket,
                        const ulong magic_number,
                        const int atr_period_value,
                        string &reason)
{
   reason="";
   if(ticket==0 || !PositionSelectByTicket(ticket))
   {
      reason="Position cannot be selected";
      return false;
   }

   const string symbol=PositionGetString(POSITION_SYMBOL);
   if((ulong)PositionGetInteger(POSITION_MAGIC)!=magic_number)
   {
      reason="Position is not owned by this EA";
      return false;
   }

   const ulong identifier=(ulong)PositionGetInteger(POSITION_IDENTIFIER);
   V28_PositionPlan plan;
   if(!V28_LoadPositionPlan(magic_number,identifier,symbol,plan) &&
      !V29_ReconstructPositionPlanFromHistory(
         magic_number,identifier,symbol,plan))
   {
      reason="Initial plan missing/corrupt; server-side SL retained; BE/trailing not restored";
      return false;
   }

   const ENUM_POSITION_TYPE type=(ENUM_POSITION_TYPE)
      PositionGetInteger(POSITION_TYPE);
   const double current_sl=PositionGetDouble(POSITION_SL);
   const double entry=plan.initial_entry;
   const double risk=plan.initial_risk_distance;
   MqlTick tick;
   if(!SymbolInfoTick(symbol,tick) || tick.bid<=0.0 || tick.ask<=0.0)
   {
      reason="No valid quote for position management";
      return false;
   }

   const bool be_reached=(type==POSITION_TYPE_BUY ?
      tick.bid>=entry+plan.be_trigger_r*risk :
      tick.ask<=entry-plan.be_trigger_r*risk);

   double candidate_sl=0.0;
   bool should_modify=false;

   if(be_reached)
   {
      if(type==POSITION_TYPE_BUY && current_sl<entry)
      {
         candidate_sl=entry;
         should_modify=true;
      }
      else if(type==POSITION_TYPE_SELL &&
              (current_sl<=0.0 || current_sl>entry))
      {
         candidate_sl=entry;
         should_modify=true;
      }
   }

   if(be_reached && plan.trailing_enabled)
   {
      const int handle=iATR(symbol,PERIOD_M5,(int)atr_period_value);
      if(handle==INVALID_HANDLE)
      {
         reason="ATR handle unavailable; existing SL retained";
         return false;
      }
      double atr[];
      ArraySetAsSeries(atr,true);
      const int copied=CopyBuffer(handle,0,1,1,atr);
      IndicatorRelease(handle);
      if(copied!=1 || atr[0]<=0.0)
      {
         reason="Closed M5 ATR unavailable; existing SL retained";
         return false;
      }

      const double tick_size=SymbolInfoDouble(symbol,SYMBOL_TRADE_TICK_SIZE);
      const int digits=(int)SymbolInfoInteger(symbol,SYMBOL_DIGITS);
      if(tick_size<=0.0 || digits<0)
      {
         reason="Symbol precision unavailable";
         return false;
      }

      double trail=(type==POSITION_TYPE_BUY ?
         tick.bid-plan.trailing_atr_multiple*atr[0] :
         tick.ask+plan.trailing_atr_multiple*atr[0]);

      if(type==POSITION_TYPE_BUY)
         trail=MathFloor(trail/tick_size)*tick_size;
      else
         trail=MathCeil(trail/tick_size)*tick_size;
      trail=NormalizeDouble(trail,digits);

      if(type==POSITION_TYPE_BUY && trail>=entry &&
         (current_sl<=0.0 || trail>current_sl))
      {
         candidate_sl=trail;
         should_modify=true;
      }
      if(type==POSITION_TYPE_SELL && trail<=entry &&
         (current_sl<=0.0 || trail<current_sl))
      {
         candidate_sl=trail;
         should_modify=true;
      }
   }

   if(!should_modify)
   {
      reason="No BE or trailing adjustment required";
      return true;
   }

   if(!V28_ModifyPositionSL(ticket,symbol,magic_number,candidate_sl))
   {
      reason="SL adjustment failed; existing server-side SL remains in place";
      return false;
   }

   reason="Protective SL advanced; it was not widened";
   return true;
}

#endif // V28_EA_POSITION_MANAGEMENT_MQH


//+------------------------------------------------------------------+
//| EA_LossStreakControl.mqh                                         |
//| v28: three consecutive net losing closed positions pause logic  |
//+------------------------------------------------------------------+
#ifndef V28_EA_LOSS_STREAK_CONTROL_MQH
#define V28_EA_LOSS_STREAK_CONTROL_MQH

struct V28_ClosedPositionResult
{
   ulong identifier;
   datetime last_exit_time;
   double net_result;
};

string V28_LossPauseKey(const ulong magic_number)
{
   return StringFormat("V29.LOSS.PAUSE.%I64d.%I64u",
      AccountInfoInteger(ACCOUNT_LOGIN),magic_number);
}

// Return true if the position identifier is still open on the account.
bool V28_IsPositionIdentifierOpen(const ulong identifier)
{
   for(int i=0;i<PositionsTotal();i++)
   {
      const ulong ticket=PositionGetTicket(i);
      if(ticket==0) return true; // unreadable state => fail closed
      if((ulong)PositionGetInteger(POSITION_IDENTIFIER)==identifier)
         return true;
   }
   return false;
}

// Calculate the current consecutive loss streak from fully closed
// positions. Net result includes profit, swap, commission and fees.
bool V28_GetConsecutiveLossStreak(const ulong magic_number,
                                  const int lookback_days,
                                  int &streak,
                                  string &reason)
{
   streak=0;
   reason="";
   if(magic_number==0 || lookback_days<1)
   {
      reason="Invalid loss-streak query parameters";
      return false;
   }

   const datetime now=TimeCurrent();
   // Read full history so entry commissions are not omitted when a
   // position was opened before the lookback window but closed recently.
   if(now<=0 || !HistorySelect(0,now))
   {
      reason="Cannot read full trade history for loss-streak calculation";
      return false;
   }

   V28_ClosedPositionResult closed[];
   const int total=HistoryDealsTotal();

   for(int i=0;i<total;i++)
   {
      const ulong deal=HistoryDealGetTicket(i);
      if(deal==0)
      {
         reason="Unreadable deal in loss-streak history";
         return false;
      }

      if((ulong)HistoryDealGetInteger(deal,DEAL_MAGIC)!=magic_number)
         continue;

      const ENUM_DEAL_ENTRY entry=(ENUM_DEAL_ENTRY)
         HistoryDealGetInteger(deal,DEAL_ENTRY);
      if(entry!=DEAL_ENTRY_OUT && entry!=DEAL_ENTRY_OUT_BY &&
         entry!=DEAL_ENTRY_INOUT)
         continue;

      const ulong position_id=(ulong)HistoryDealGetInteger(
         deal,DEAL_POSITION_ID);
      if(position_id==0) continue;

      int index=-1;
      for(int j=0;j<ArraySize(closed);j++)
      {
         if(closed[j].identifier==position_id)
         {
            index=j;
            break;
         }
      }

      if(index<0)
      {
         index=ArraySize(closed);
         if(ArrayResize(closed,index+1)!=index+1)
         {
            reason="Unable to allocate loss-streak history";
            return false;
         }
         closed[index].identifier=position_id;
         closed[index].last_exit_time=0;
         closed[index].net_result=0.0;
      }

      closed[index].net_result+=
         HistoryDealGetDouble(deal,DEAL_PROFIT)+
         HistoryDealGetDouble(deal,DEAL_SWAP)+
         HistoryDealGetDouble(deal,DEAL_COMMISSION)+
         HistoryDealGetDouble(deal,DEAL_FEE);

      const datetime deal_time=(datetime)HistoryDealGetInteger(
         deal,DEAL_TIME);
      if(deal_time>closed[index].last_exit_time)
         closed[index].last_exit_time=deal_time;
   }

   // Add entry commissions and other costs for each closed position.
   for(int j=0;j<ArraySize(closed);j++)
   {
      if(V28_IsPositionIdentifierOpen(closed[j].identifier))
      {
         // Still-open positions are not a completed result.
         closed[j].last_exit_time=0;
         continue;
      }

      for(int i=0;i<total;i++)
      {
         const ulong deal=HistoryDealGetTicket(i);
         if(deal==0) continue;
         if((ulong)HistoryDealGetInteger(deal,DEAL_MAGIC)!=magic_number ||
            (ulong)HistoryDealGetInteger(deal,DEAL_POSITION_ID)!=
               closed[j].identifier)
            continue;

         const ENUM_DEAL_ENTRY entry=(ENUM_DEAL_ENTRY)
            HistoryDealGetInteger(deal,DEAL_ENTRY);
         if(entry==DEAL_ENTRY_IN)
         {
            // Entry commission/fee was already excluded from exit-only
            // collection; include it once in the final net result.
            closed[j].net_result+=
               HistoryDealGetDouble(deal,DEAL_COMMISSION)+
               HistoryDealGetDouble(deal,DEAL_FEE);
         }
      }
   }

   // Only closures inside the configured lookback window count toward
   // the current streak; full history above is used to include all costs.
   const datetime cutoff=now-(datetime)(lookback_days*86400);
   for(int j=0;j<ArraySize(closed);j++)
      if(closed[j].last_exit_time>0 && closed[j].last_exit_time<cutoff)
         closed[j].last_exit_time=0;

   // Sort newest fully closed positions first.
   for(int i=0;i<ArraySize(closed);i++)
   {
      for(int j=i+1;j<ArraySize(closed);j++)
      {
         if(closed[j].last_exit_time>closed[i].last_exit_time)
         {
            V28_ClosedPositionResult temp=closed[i];
            closed[i]=closed[j];
            closed[j]=temp;
         }
      }
   }

   for(int i=0;i<ArraySize(closed);i++)
   {
      if(closed[i].last_exit_time==0) continue;
      if(closed[i].net_result<0.0)
         streak++;
      else if(closed[i].net_result>0.0)
         break;
      else
         break;
   }

   reason=StringFormat("Current consecutive net loss streak: %d",streak);
   return true;
}

// A three-loss pause is released only when a fresh valid signal arrives.
// The signal is consumed once; all other entry controls still apply.
bool V28_AllowNewSignalAfterLossPause(const ulong magic_number,
                                      const int pause_after_losses,
                                      const int lookback_days,
                                      const bool fresh_valid_signal,
                                      string &reason)
{
   reason="";
   if(!fresh_valid_signal)
   {
      reason="No fresh valid signal; loss-pause state unchanged";
      return false;
   }

   int streak=0;
   string streak_reason;
   if(!V28_GetConsecutiveLossStreak(magic_number,lookback_days,
                                    streak,streak_reason))
   {
      reason=streak_reason;
      return false;
   }

   const string key=V28_LossPauseKey(magic_number);
   if(streak>=pause_after_losses)
   {
      // A new valid signal is the only event allowed to release the pause.
      if(GlobalVariableSet(key,0.0)==0)
      {
         reason="Could not persist loss-pause release";
         return false;
      }
      GlobalVariablesFlush();
      reason=streak_reason+"; fresh signal releases pause for this attempt";
      return true;
   }

   if(GlobalVariableCheck(key) && GlobalVariableGet(key)>0.5)
   {
      GlobalVariableSet(key,0.0);
      GlobalVariablesFlush();
   }

   reason=streak_reason+"; no loss pause active";
   return true;
}

// Call after a fully closed EA position. Three losses set the pause flag.
bool V28_RefreshLossPause(const ulong magic_number,
                          const int pause_after_losses,
                          const int lookback_days,
                          string &reason)
{
   int streak=0;
   if(!V28_GetConsecutiveLossStreak(magic_number,lookback_days,
                                    streak,reason))
      return false;

   const string key=V28_LossPauseKey(magic_number);
   if(streak>=pause_after_losses)
   {
      if(GlobalVariableSet(key,1.0)==0)
      {
         reason="Could not persist three-loss pause";
         return false;
      }
      GlobalVariablesFlush();
      reason=StringFormat("%s; pause new entries until a fresh valid signal",reason);
   }
   return true;
}

#endif // V28_EA_LOSS_STREAK_CONTROL_MQH


enum V29_M30BOSBufferMode
{
   V29_BOS_BUFFER_010_ATR=0, // 0.10 ATR — option conservatrice par défaut
   V29_BOS_BUFFER_020_ATR=1  // 0.20 ATR — variante documentée
};

enum V29_M30RetestToleranceMode
{
   V29_RETEST_TOLERANCE_010_ATR=0, // 0.10 ATR — valeur intermédiaire par défaut
   V29_RETEST_TOLERANCE_EXACT=1, // toucher exact du niveau
   V29_RETEST_TOLERANCE_020_ATR=2  // 0.20 ATR — zone plus large
};

enum V29_M5TriggerExpiryMode
{
   V29_M5_EXPIRY_024_BARS=0, // 24 bougies M5 = 2 heures, valeur par défaut
   V29_M5_EXPIRY_012_BARS=1, // 12 bougies M5 = 1 heure
   V29_M5_EXPIRY_036_BARS=2  // 36 bougies M5 = 3 heures
};

input string InpSymbol="EURUSDm";
input bool   InpEnableNewEntries=true;
input double InpRiskPercent=1.00; // Per-trade risk: configurable from 0.01% to 20.00%
input double InpAggregateRiskCapPercent=0.00; // 0 = automatic (risk x max positions); otherwise explicit cap, up to 100%
input int    InpMaxOpenPositions=3; // Point 18: three concurrent EA positions by default
// EURUSDm spread tiers (5-digit quotes): 10 points = 1.0 pip.
input double InpMaxSpreadNormalPoints=20.0; // provisional 2.0-pip ceiling for the reported Standard-account spread; validate on demo
input double InpMaxSpreadNewsPoints=25.0; // provisional hard ceiling; validate on live demo
input int    InpMaxQuoteAgeSeconds=3; // provisional freshness ceiling; validate on demo
input double InpMaxMarginFraction=0.50;

input int    InpMaxDeviationPoints=10;

input int    InpH4PivotLeft=3;
input int    InpH4PivotRight=3;
input int    InpH1PivotSize=3;
input int    InpM30PivotSize=3;
input int    InpM5PivotSize=2; // Cahier maître 15 Dec: 2/2 priority variant; compare 3/3 and 5/5 without declaring a winner
input int    InpStructureLookback=240;

input int    InpH1CorrectionEndMethod=1;
input double InpH1EndBufferATR=0.10;
input V29_M30BOSBufferMode InpM30BOSBufferMode=V29_BOS_BUFFER_010_ATR;
input double InpM30BOSBufferATR_010=0.10; // valeur réglable pour le mode 0.10
input double InpM30BOSBufferATR_020=0.20; // valeur réglable pour le mode 0.20
input int    InpM30RetestExpiryBars=8;
input V29_M30RetestToleranceMode InpM30RetestToleranceMode=V29_RETEST_TOLERANCE_010_ATR;
input double InpM30RetestToleranceATR_EXACT=0.0; // contact exact du niveau
input double InpM30RetestToleranceATR_010=0.10; // zone intermédiaire : ±0.10 ATR
input double InpM30RetestToleranceATR_020=0.20; // zone large : ±0.20 ATR
input int    InpM30RetestConfirmationMode=1;
input double InpM30InvalidationBufferATR=0.00;
input int    InpM30PostWickExpiryBars=8;
input V29_M5TriggerExpiryMode InpM5TriggerExpiryMode=V29_M5_EXPIRY_024_BARS;
input int    InpM5TriggerExpiryBars_012=12;
input int    InpM5TriggerExpiryBars_024=24;
input int    InpM5TriggerExpiryBars_036=36;
input double InpM5BreakBufferATR=0.10;
input double InpM5MinSweepATR=0.05; // Experimental minimum distance beyond pivot
input double InpM5MinWickRangeRatio=0.35; // Experimental minimum wick/range ratio
input double InpM5MinReclaimATR=0.02; // Experimental close reclaim beyond pivot
input double InpM5SL_ATR_Margin=0.20;

input bool   InpUseOptionalFVG=false;
input double InpFVGMinimumGapATR=0.10;
input ENUM_TIMEFRAMES InpFVGTimeframe=PERIOD_M5; // Legacy setting; enabled FVG filtering is forced to M5

input int    InpNewsLeadMinutes=30;
input int    InpNewsPostMinutes=30;
input int    InpLossPauseAfter=3;
input int    InpHistoryLookbackDays=365;

input V28_TPMode InpTakeProfitMode=V28_TP_1R;
input double InpBreakEvenTriggerR=1.0;
input bool   InpEnableATRTrailing=false;
input double InpTrailingATRMultiple=1.0;

// Equity compounding: risk budget is recalculated on every entry from current
// ACCOUNT_EQUITY and the exact structural stop-loss distance.
double V29_GetEffectiveAggregateRiskCapPercent()
{
   if(InpAggregateRiskCapPercent>0.0)
      return InpAggregateRiskCapPercent;
   return MathMin(InpRiskPercent*(double)InpMaxOpenPositions,100.0);
}

// Tiny relative tolerance only for floating-point comparison. A fixed one-cent
// allowance would materially exceed small-account risk budgets.
double V29_RiskMoneyTolerance(const double amount)
{
   return MathMax(0.000001,MathAbs(amount)*0.000001);
}

V28_AccountIdentity g_account;
V28_H1Correction g_h1;
V28_M30Setup g_m30;
V28_M5Trigger g_m5;
V28_M30Setup g_m30_by_direction[2];
V28_M5Trigger g_m5_by_direction[2];
int g_entry_status_by_direction[2]={V28_ENTRY_UNPROCESSED,V28_ENTRY_UNPROCESSED};
datetime g_restored_activation_by_direction[2]={0,0};
datetime g_last_entry_signal_time_by_direction[2]={0,0};
int g_entry_count_by_direction[2]={0,0};
datetime g_pending_entry_signal_time_by_direction[2]={0,0};
datetime g_last_entry_signal_time=0;
int g_entry_count=0;
datetime g_pending_entry_signal_time=0;
int g_active_setup_direction=0;
V28_MarketBias g_h4_bias=V28_BIAS_NEUTRAL;

datetime g_last_h1_closed_bar=0;
datetime g_last_m30_closed_bar[2]={0,0};
datetime g_last_m5_closed_bar[2]={0,0};
bool g_block_new_entries=false;
bool g_magic_approved=false;
int g_setup_entry_status=V28_ENTRY_UNPROCESSED;
datetime g_restored_activation_time=0;
int g_last_non_neutral_h4_bias=V28_BIAS_NEUTRAL;
datetime g_last_entry_wait_log_by_direction[2]={0,0};
string g_last_entry_wait_reason_by_direction[2]={"",""};

// The processing engine uses one active context at a time. BUY and SELL
// retain independent setup, trigger, status and restart-activation state.
int V28_DirectionIndex(const int direction)
{
   return (direction==V28_SETUP_BUY ? 0 : 1);
}

void V28_ActivateDirection(const int direction)
{
   const int index=V28_DirectionIndex(direction);
   g_m30=g_m30_by_direction[index];
   g_m5=g_m5_by_direction[index];
   g_setup_entry_status=g_entry_status_by_direction[index];
   g_restored_activation_time=g_restored_activation_by_direction[index];
   g_last_entry_signal_time=g_last_entry_signal_time_by_direction[index];
   g_entry_count=g_entry_count_by_direction[index];
   g_pending_entry_signal_time=g_pending_entry_signal_time_by_direction[index];
   g_active_setup_direction=direction;
}

void V28_StoreActiveDirection()
{
   if(g_active_setup_direction!=V28_SETUP_BUY &&
      g_active_setup_direction!=V28_SETUP_SELL)
      return;
   const int index=V28_DirectionIndex(g_active_setup_direction);
   g_m30_by_direction[index]=g_m30;
   g_m5_by_direction[index]=g_m5;
   g_entry_status_by_direction[index]=g_setup_entry_status;
   g_restored_activation_by_direction[index]=g_restored_activation_time;
   g_last_entry_signal_time_by_direction[index]=g_last_entry_signal_time;
   g_entry_count_by_direction[index]=g_entry_count;
   g_pending_entry_signal_time_by_direction[index]=g_pending_entry_signal_time;
}

void V28_BlockNewEntries(const string reason)
{
   g_block_new_entries=true;
   V29_LogTradingEvent(InpSymbol,g_m30.setup_id,g_m30.direction,
      PERIOD_CURRENT,"GLOBAL_GATE","BLOCKED",reason,
      "new entries disabled; open-position management remains active");
   if(!V28_SetGlobalEntryBlock(reason))
      Print("V29 CRITICAL: could not persist global entry block: "+reason);
}

//+------------------------------------------------------------------+
//| Data helpers                                                     |
//+------------------------------------------------------------------+
bool V28_GetOneClosedBar(const string symbol,
                         const ENUM_TIMEFRAMES timeframe,
                         MqlRates &bar)
{
   MqlRates rates[];
   ArraySetAsSeries(rates,true);
   const int shift=(g_v29_analysis_cutoff>0 ?
      V29_GetAnalysisShift(symbol,timeframe) : 1);
   if(shift<0 || CopyRates(symbol,timeframe,shift,1,rates)!=1)
      return false;
   bar=rates[0];
   return (bar.time>0 && bar.high>0.0 && bar.low>0.0);
}

bool V28_GetClosedATR(const string symbol,
                      const ENUM_TIMEFRAMES timeframe,
                      const int period,
                      double &value)
{
   value=0.0;
   if(period<2) return false;
   ResetLastError();
   const int handle=iATR(symbol,timeframe,period);
   if(handle==INVALID_HANDLE)
   {
      PrintFormat("V29 ATR DATA ERROR | %s | TF=%d | period=%d | handle invalid | error=%d",
                  symbol,(int)timeframe,period,GetLastError());
      return false;
   }
   const int shift=(g_v29_analysis_cutoff>0 ?
      V29_GetAnalysisShift(symbol,timeframe) : 1);
   if(shift<0)
   {
      PrintFormat("V29 ATR ALIGNMENT ERROR | %s | TF=%d | cutoff=%s",
                  symbol,(int)timeframe,
                  TimeToString(g_v29_analysis_cutoff,TIME_DATE|TIME_SECONDS));
      IndicatorRelease(handle);
      return false;
   }
   double buffer[];
   ArraySetAsSeries(buffer,true);
   ResetLastError();
   const int copied=CopyBuffer(handle,0,shift,1,buffer);
   const int copy_error=GetLastError();
   IndicatorRelease(handle);
   if(copied!=1 || buffer[0]<=0.0)
   {
      PrintFormat("V29 ATR DATA ERROR | %s | TF=%d | shift=%d | copied=%d | error=%d",
                  symbol,(int)timeframe,shift,copied,copy_error);
      return false;
   }
   value=buffer[0];
   return true;
}

bool V28_GetStructuralTarget(const int direction,
                              const datetime signal_time,
                              const double entry,
                              double &target)
{
   target=0.0;
   if((direction!=1 && direction!=-1) || signal_time<=0 || entry<=0.0)
      return false;

   V28_SwingPoint target_pivot;
   const bool want_high=(direction==1);
   if(!V28_M5_GetLatestPivot(InpSymbol,want_high,InpM5PivotSize,
                             InpStructureLookback,signal_time,target_pivot))
      return false;

   // Only a confirmed opposite M5 swing beyond entry is a valid target.
   if(direction==1 && target_pivot.price<=entry)
      return false;
   if(direction==-1 && target_pivot.price>=entry)
      return false;

   target=target_pivot.price;
   return true;
}

bool V28_BuildOwnedInventory(double &risk_money,int &count)
{
   risk_money=0.0;
   count=0;
   const int total=PositionsTotal();
   for(int i=0;i<total;i++)
   {
      const ulong ticket=PositionGetTicket(i);
      if(ticket==0) return false;
      if((ulong)PositionGetInteger(POSITION_MAGIC)!=EA_MAGIC_NUMBER)
         continue;

      const string symbol=PositionGetString(POSITION_SYMBOL);
      const ENUM_POSITION_TYPE type=(ENUM_POSITION_TYPE)
         PositionGetInteger(POSITION_TYPE);
      const double volume=PositionGetDouble(POSITION_VOLUME);
      const double entry=PositionGetDouble(POSITION_PRICE_OPEN);
      const double sl=PositionGetDouble(POSITION_SL);
      if(symbol=="" || volume<=0.0 || entry<=0.0 || sl<=0.0)
         return false;

      ENUM_ORDER_TYPE order_type;
      if(type==POSITION_TYPE_BUY) order_type=ORDER_TYPE_BUY;
      else if(type==POSITION_TYPE_SELL) order_type=ORDER_TYPE_SELL;
      else return false;

      double pnl_at_sl=0.0;
      if(!OrderCalcProfit(order_type,symbol,volume,entry,sl,pnl_at_sl))
         return false;
      risk_money+=MathMax(0.0,-pnl_at_sl);
      count++;
   }
   return true;
}

// Diagnostic overload used by startup reconciliation. Keep the two-argument
// API for existing entry paths while exposing a reason to recovery callers.
bool V28_BuildOwnedInventory(double &risk_money,int &count,string &reason)
{
   reason="";
   if(!V28_BuildOwnedInventory(risk_money,count))
   {
      reason="Could not read every owned position or calculate its risk at the server SL";
      return false;
   }
   return true;
}

//+------------------------------------------------------------------+
//| M30 setup persistence                                            |
//+------------------------------------------------------------------+
bool V28_SaveCurrentM30Setup()
{
   if(g_m30.setup_id==0) return false;

   V28_PersistedSetup p;
   p.symbol=g_m30.symbol;
   p.setup_id=g_m30.setup_id;
   p.direction=g_m30.direction;
   p.created_at=(g_m30.bos_confirmation_time>0 ?
      g_m30.bos_confirmation_time : g_m30.wick_time);
   p.timer_start_time=g_m30.timer_start_time;
   p.first_retest_at=g_m30.first_retest_time;
   p.confirmation_time=g_m30.confirmation_time;
   p.expires_at=g_m30.expiry_time;
   p.wick_time=g_m30.wick_time;
   p.bos_level=g_m30.bos_level;
   p.protected_level=(g_m30.protected_swing>0.0 ?
      g_m30.protected_swing : g_m30.bos_level);
   p.wick_extreme=g_m30.wick_extreme;
   p.retest_zone_low=g_m30.retest_zone_low;
   p.retest_zone_high=g_m30.retest_zone_high;
   p.retest_confirmation_mode=g_m30.retest_confirmation_mode;
   p.entry_status=g_setup_entry_status;
   p.last_entry_signal_time=g_last_entry_signal_time;
   p.entry_count=g_entry_count;
   p.pending_entry_signal_time=g_pending_entry_signal_time;

   if(g_m30.phase==V28_M30_POST_WICK) p.state=V28_STATE_POST_WICK;
   else if(g_m30.phase==V28_M30_WAIT_RETEST) p.state=V28_STATE_WAITING_RETEST;
   else if(g_m30.phase==V28_M30_WAIT_RETEST_CONFIRM) p.state=V28_STATE_WAITING_RETEST;
   else if(g_m30.phase==V28_M30_CONFIRMED ||
           g_m30.phase==V28_M30_WAIT_M5_OPTIONAL_RETEST)
      p.state=V28_STATE_WAITING_M5;
   else if(g_m30.phase==V28_M30_INVALID) p.state=V28_STATE_CANCELLED;
   else if(g_m30.phase==V28_M30_EXPIRED) p.state=V28_STATE_EXPIRED;
   else return false;

   const bool saved=V28_SaveSetup(p);
   if(!saved)
      Print("V29 M30 context persistence warning; independent M5 execution is not blocked.");
   return saved;
}

void V28_LogTemporaryEntryBlock(const string reason)
{
   const int index=V28_DirectionIndex(g_active_setup_direction);
   const datetime now=TimeCurrent();
   const bool reason_changed=(reason!=g_last_entry_wait_reason_by_direction[index]);
   const bool interval_elapsed=(now>0 &&
      (g_last_entry_wait_log_by_direction[index]<=0 ||
       now-g_last_entry_wait_log_by_direction[index]>=60));
   if(reason_changed || interval_elapsed)
   {
      const string side=(g_active_setup_direction==V28_SETUP_BUY ? "BUY" : "SELL");
      Print("V29 "+side+" entry waiting (signal remains eligible): "+reason);
      V29_LogTradingEvent(InpSymbol,g_m5.m5_setup_id,g_m5.direction,
         PERIOD_M5,"ENTRY_GATE","WAIT",reason,
         "direction-specific throttle; confirmed signal remains eligible only while fresh");
      g_last_entry_wait_reason_by_direction[index]=reason;
      if(now>0)
         g_last_entry_wait_log_by_direction[index]=now;
   }
}

// Call only after acquiring the shared entry lock and before any order
// request has been sent. Preserve the signal for retry if this save works.
bool V28_KeepSignalPendingForRetry(const string reason)
{
   g_setup_entry_status=V28_ENTRY_UNPROCESSED;
   if(!V29_SaveM5TriggerSnapshot(g_m5,g_setup_entry_status,
         g_entry_count,g_last_entry_signal_time,g_pending_entry_signal_time))
   {
      V28_BlockNewEntries("Could not persist retryable M5 signal state");
      Print("V29 CRITICAL: retryable M5 signal state could not be persisted.");
      return false;
   }
   V28_StoreActiveDirection();
   V28_LogTemporaryEntryBlock(reason);
   return true;
}

bool V28_RestoreM30Setup(const int direction)
{
   const int side=V28_DirectionIndex(direction);
   V28_ActivateDirection(direction);
   V28_PersistedSetup p;
   const bool persistence_was_corrupt=g_v29_persistence_corrupt;
   const string previous_persistence_reason=g_v29_persistence_reason;
   if(!V28_LoadSetup(InpSymbol,direction,p))
   {
      // M30 is optional context in V29. Its damaged snapshot must not poison
      // the authoritative, separately restored M5 execution state.
      if(!persistence_was_corrupt && g_v29_persistence_corrupt)
      {
         Print("V29 M30 context snapshot is corrupt; ignoring M30 context and preserving independent M5 execution.");
         g_v29_persistence_corrupt=false;
         g_v29_persistence_reason=previous_persistence_reason;
      }
      V28_ResetM30Setup(g_m30,InpSymbol);
      // M30 restoration must not reset or overwrite any M5 execution state.
      g_m30_by_direction[side]=g_m30;
      return false;
   }

   V28_ResetM30Setup(g_m30,InpSymbol);
   g_m30.setup_id=p.setup_id;
   g_m30.direction=p.direction;
   // Restore the setup independently of H4. H4 is context only in V29.
   g_last_non_neutral_h4_bias=V28_BIAS_NEUTRAL;
   g_m30.bos_confirmation_time=(p.state==V28_STATE_POST_WICK ? 0 : p.created_at);
   g_m30.timer_start_time=p.timer_start_time;
   g_m30.first_retest_time=p.first_retest_at;
   // A persisted WAITING_RETEST/WAITING_M5 state with a first-contact
   // timestamp can only have been written after an on-time first touch.
   g_m30.first_contact_on_time=(p.first_retest_at>0 &&
      (p.state==V28_STATE_WAITING_RETEST ||
       p.state==V28_STATE_WAITING_M5));
   g_m30.confirmation_time=p.confirmation_time;
   g_m30.expiry_time=p.expires_at;
   g_m30.wick_time=p.wick_time;
   g_m30.bos_level=p.bos_level;
   g_m30.protected_swing=p.protected_level;
   g_m30.wick_extreme=p.wick_extreme;
   g_m30.retest_zone_low=p.retest_zone_low;
   g_m30.retest_zone_high=p.retest_zone_high;
   g_m30.retest_confirmation_mode=p.retest_confirmation_mode;

   // Legacy execution fields in the M30 snapshot are intentionally ignored.
   // Entry status, counters, consumed signals and recovery belong to M5 only.
   if(p.state==V28_STATE_POST_WICK) g_m30.phase=V28_M30_POST_WICK;
   else if(p.state==V28_STATE_WAITING_RETEST)
      g_m30.phase=(p.first_retest_at>0 ?
         V28_M30_WAIT_RETEST_CONFIRM : V28_M30_WAIT_RETEST);
   else if(p.state==V28_STATE_WAITING_M5)
      g_m30.phase=V28_M30_CONFIRMED;
   else if(p.state==V28_STATE_CANCELLED) g_m30.phase=V28_M30_INVALID;
   else if(p.state==V28_STATE_EXPIRED) g_m30.phase=V28_M30_EXPIRED;

   PrintFormat("V29 restored %s M30 context | id=%I64u | phase=%d | M5 execution state preserved",
               (direction==V28_SETUP_BUY ? "BUY" : "SELL"),
               g_m30.setup_id,(int)g_m30.phase);
   // Store only the informational M30 context; never copy globals back over
   // the separately maintained M5 state arrays.
   g_m30_by_direction[side]=g_m30;
   return true;
}
// Advance to a new M5 setup after a signal has been definitively consumed.
// A fresh ID is required because the persistence layer forbids cursor regression
// within the same setup ID.
bool V29_AdvanceM5SetupAfterConsumption(const ulong old_setup_id,
                                        const int direction,
                                        const datetime consumed_signal_time,
                                        const string event_step,
                                        const string reason)
{
   const datetime previous_activation=g_m5.activation_time;
   const datetime now=TimeCurrent();
   if(old_setup_id==0 || g_m5.m5_setup_id!=old_setup_id ||
      g_m5.direction!=direction || consumed_signal_time<=0 ||
      previous_activation<=0 || now<=previous_activation ||
      (direction!=V28_SETUP_BUY && direction!=V28_SETUP_SELL))
   {
      V28_BlockNewEntries("Cannot safely advance consumed M5 signal: invalid identity or clock");
      return false;
   }

   const ulong next_id=V29_CreateM5SetupId(now,direction);
   if(next_id==0 || next_id==old_setup_id)
   {
      V28_BlockNewEntries("Cannot create a distinct M5 setup after signal consumption");
      return false;
   }

   if(consumed_signal_time>g_last_entry_signal_time)
      g_last_entry_signal_time=consumed_signal_time;
   g_pending_entry_signal_time=0;
   g_setup_entry_status=V28_ENTRY_UNPROCESSED;
   V28_ResetM5Trigger(g_m5,InpSymbol,next_id,direction,now);

   if(!V29_SaveM5TriggerSnapshot(g_m5,g_setup_entry_status,
         g_entry_count,g_last_entry_signal_time,g_pending_entry_signal_time))
   {
      V28_BlockNewEntries("Consumed M5 signal/new setup could not be persisted");
      Print("V29 CRITICAL: consumed M5 signal could not be durably advanced to a new setup.");
      return false;
   }

   V28_StoreActiveDirection();
   V29_LogTradingEvent(InpSymbol,old_setup_id,direction,PERIOD_M5,
      event_step,"INFORMATION",reason,
      StringFormat("consumed signal %s; new M5 setup=%I64u activated at %s",
         TimeToString(consumed_signal_time,TIME_DATE|TIME_MINUTES),
         next_id,TimeToString(now,TIME_DATE|TIME_SECONDS)));
   return true;
}

// Repair a legacy M5 snapshot where a terminal REJECTED status was
// persisted beside a still-confirmed/cancelled trigger. Never repair an
// IN_PROGRESS or pending-intent state automatically: its server outcome may
// be uncertain and must remain fail-closed.
bool V29_RepairRejectedM5Snapshot(const int direction)
{
   const int side=V28_DirectionIndex(direction);
   if(side<0 || side>1)
      return false;
   if(g_entry_status_by_direction[side]!=V28_ENTRY_REJECTED)
      return true;

   const ulong old_id=g_m5_by_direction[side].m5_setup_id;
   if(g_pending_entry_signal_time_by_direction[side]>0)
   {
      V29_LogTradingEvent(InpSymbol,old_id,direction,PERIOD_M5,
         "M5_STATE_RECOVERY","BLOCKED",
         "Rejected snapshot still contains a pending execution timestamp",
         "manual reconciliation required; no automatic reset");
      V28_BlockNewEntries("Rejected M5 snapshot contains a pending execution timestamp; execution outcome is uncertain");
      return false;
   }

   const V28_M5State old_state=g_m5_by_direction[side].state;
   if(old_state==V28_M5_SIGNAL_CONFIRMED ||
      old_state==V28_M5_CANCELLED ||
      old_state==V28_M5_INACTIVE)
   {
      const datetime now=TimeCurrent();
      if(now<=0 || now<=g_m5_by_direction[side].activation_time)
      {
         V28_BlockNewEntries("Cannot safely re-arm a legacy rejected M5 snapshot: server clock/activation is invalid");
         return false;
      }
      const ulong new_id=V29_CreateM5SetupId(now,direction);
      if(new_id==0 || new_id==old_id)
      {
         V28_BlockNewEntries("Cannot create a distinct M5 setup while repairing a rejected snapshot");
         return false;
      }
      V28_ResetM5Trigger(g_m5_by_direction[side],InpSymbol,
                         new_id,direction,now);
   }

   g_entry_status_by_direction[side]=V28_ENTRY_UNPROCESSED;
   g_pending_entry_signal_time_by_direction[side]=0;
   if(!V29_SaveM5TriggerSnapshot(g_m5_by_direction[side],
         g_entry_status_by_direction[side],
         g_entry_count_by_direction[side],
         g_last_entry_signal_time_by_direction[side],
         g_pending_entry_signal_time_by_direction[side]))
   {
      V28_BlockNewEntries("Legacy rejected M5 snapshot repair could not be persisted");
      return false;
   }

   V29_LogTradingEvent(InpSymbol,old_id,direction,PERIOD_M5,
      "M5_STATE_RECOVERY","INFORMATION",
      "Legacy REJECTED status repaired without replaying a rejected signal",
      StringFormat("new_setup=%I64u | trigger_state=%d",
         g_m5_by_direction[side].m5_setup_id,
         (int)g_m5_by_direction[side].state));
   return true;
}

bool V29_ConsumeRejectedIntent(V29_ExecutionIntent &intent,
                                   const int direction,
                                   const datetime pending_time,
                                   const string reason,
                                   const bool keep_global_block)
{
   if(g_m5.m5_setup_id==0 || g_m5.direction!=direction ||
      intent.setup_id!=g_m5.m5_setup_id ||
      intent.signal_time!=pending_time || intent.direction!=direction)
   {
      g_v29_unresolved_intent=true;
      V28_BlockNewEntries("Execution or account state uncertain: rejected intent does not match the active M5 identity");
      return false;
   }

   intent.state=V29_INTENT_REJECTED;
   if(!V29_SaveExecutionIntent(intent))
   {
      g_v29_unresolved_intent=true;
      V28_BlockNewEntries("Execution or account state uncertain: rejected execution intent could not be persisted");
      return false;
   }

   // Consume only this M5 signal; M30 remains analytical.
   const ulong m5_id=g_m5.m5_setup_id;
   if(!V29_AdvanceM5SetupAfterConsumption(m5_id,direction,pending_time,
         "ORDER_RECOVERY",reason))
   {
      g_v29_unresolved_intent=true;
      V28_BlockNewEntries("Execution or account state uncertain: rejected M5 signal could not be committed");
      return false;
   }

   g_v29_reconciliation_resolved=true;
   if(keep_global_block)
      V28_BlockNewEntries(reason);
   Print("V29 recovered execution was rejected and the M5 signal was consumed: "+reason);
   return true;
}

bool V29_ReconcilePendingIntentUnlocked(const int direction)
{
   V28_ActivateDirection(direction);
   if(g_setup_entry_status!=V28_ENTRY_IN_PROGRESS)
      return true;

   const datetime pending_time=g_pending_entry_signal_time;
   if(pending_time<=0 || g_m5.m5_setup_id==0 || g_m5.direction!=direction || g_m5.signal_time!=pending_time)
   {
      g_v29_unresolved_intent=true;
      V28_BlockNewEntries("Execution or account state uncertain: pending M5 signal identity is missing");
      return false;
   }

   V29_ExecutionIntent intent;
   const int intent_status=V29_LoadExecutionIntent(
      InpSymbol,g_m5.m5_setup_id,pending_time,intent);
   if(intent_status!=1)
   {
      g_v29_unresolved_intent=true;
      V28_BlockNewEntries("Execution or account state uncertain: durable intent is missing or corrupt");
      return false;
   }

   if(intent.order_ticket==0)
   {
      if(!V29_FindOrderForIntent(intent) ||
         !V29_SaveExecutionIntent(intent))
      {
         g_v29_unresolved_intent=true;
         V28_BlockNewEntries("Execution or account state uncertain: no unique server order can be linked to the intent");
         return false;
      }
   }

   V28_ExecutionSnapshot snapshot;
   if(!V28_ReconcileOrder(intent.order_ticket,intent.deal_ticket,
                          InpSymbol,EA_MAGIC_NUMBER,snapshot) ||
      !snapshot.reliable)
   {
      g_v29_unresolved_intent=true;
      V28_BlockNewEntries("Execution or account state uncertain: server reconciliation is incomplete");
      return false;
   }

   if(snapshot.state==V28_EXEC_PARTIAL &&
      snapshot.server_order_state==ORDER_STATE_PARTIAL &&
      snapshot.remaining_volume>SymbolInfoDouble(InpSymbol,SYMBOL_VOLUME_STEP)*0.5)
   {
      g_v29_unresolved_intent=true;
      V28_BlockNewEntries("Execution or account state uncertain: partially filled server order still has an active remainder");
      return false;
   }

   if(snapshot.state==V28_EXEC_FILLED ||
      snapshot.state==V28_EXEC_PARTIAL)
   {
      if(intent.state==V29_INTENT_REJECTED && !snapshot.position_found)
         return V29_ConsumeRejectedIntent(intent,direction,pending_time,
            "Previously emergency-closed fill confirmed absent after restart",false);
      if(snapshot.position_found)
      {
         if(snapshot.live_position_ticket==0)
         {
            g_v29_unresolved_intent=true;
            V28_BlockNewEntries("Execution or account state uncertain: filled position ticket is missing");
            return false;
         }

         V28_TradeExecutionResult protection;
         const bool protected_ok=V28_ProtectOrEmergencyClose(
            snapshot.live_position_ticket,InpSymbol,EA_MAGIC_NUMBER,
            intent.stop_loss,InpMaxDeviationPoints,protection);
         if(protection.emergency_close_confirmed)
            return V29_ConsumeRejectedIntent(intent,direction,pending_time,
               "Recovered fill could not be protected and was emergency-closed",false);
         if(!protected_ok || !protection.protection_confirmed)
         {
            g_v29_unresolved_intent=true;
            V28_BlockNewEntries("Execution or account state uncertain: recovered position protection is not confirmed");
            return false;
         }

         if(PositionSelectByTicket(snapshot.live_position_ticket))
         {
            const ENUM_POSITION_TYPE position_type=
               (ENUM_POSITION_TYPE)PositionGetInteger(POSITION_TYPE);
            const ENUM_ORDER_TYPE order_type=(position_type==POSITION_TYPE_BUY ?
               ORDER_TYPE_BUY : ORDER_TYPE_SELL);
            if((position_type==POSITION_TYPE_BUY ? 1 : -1)!=intent.direction ||
               (ulong)PositionGetInteger(POSITION_MAGIC)!=EA_MAGIC_NUMBER ||
               PositionGetString(POSITION_SYMBOL)!=InpSymbol ||
               (ulong)PositionGetInteger(POSITION_IDENTIFIER)!=snapshot.position_identifier)
            {
               g_v29_unresolved_intent=true;
               V28_BlockNewEntries("Execution or account state uncertain: recovered position identity does not match its intent");
               return false;
            }
            const double live_volume=PositionGetDouble(POSITION_VOLUME);
            const double live_entry=PositionGetDouble(POSITION_PRICE_OPEN);
            const double live_sl=PositionGetDouble(POSITION_SL);
            double pnl_at_sl=0.0;
            const bool risk_calc_ok=(live_volume>0.0 && live_entry>0.0 &&
               live_sl>0.0 && OrderCalcProfit(order_type,InpSymbol,
                  live_volume,live_entry,live_sl,pnl_at_sl));
            const double actual_risk=(risk_calc_ok ? MathMax(0.0,-pnl_at_sl) : 1.0e100);

            double inventory_risk=0.0;
            int inventory_count=0;
            string inventory_reason="";
            const bool inventory_ok=V28_BuildOwnedInventory(
               inventory_risk,inventory_count,inventory_reason);
            const double equity=AccountInfoDouble(ACCOUNT_EQUITY);
            const double aggregate_cap_money=equity*
               intent.aggregate_cap_percent/100.0;
            const double individual_tolerance=V29_RiskMoneyTolerance(intent.max_risk_money);
            const double aggregate_tolerance=V29_RiskMoneyTolerance(aggregate_cap_money);
            const bool risk_within_budget=(risk_calc_ok && inventory_ok &&
               equity>0.0 &&
               actual_risk<=intent.max_risk_money+individual_tolerance &&
               inventory_risk<=aggregate_cap_money+aggregate_tolerance);

            if(!risk_within_budget)
            {
               string risk_reason="Recovered fill failed post-execution risk validation";
               if(!risk_calc_ok)
                  risk_reason="Actual risk at the server SL could not be calculated after restart";
               else if(!inventory_ok)
                  risk_reason="Owned-position risk inventory is unreliable after restart: "+inventory_reason;
               else if(actual_risk>intent.max_risk_money+individual_tolerance)
                  risk_reason="Recovered fill exceeds its persisted individual risk budget";
               else if(inventory_risk>aggregate_cap_money+aggregate_tolerance)
                  risk_reason="Recovered fill exceeds the persisted aggregate risk ceiling";

               string close_reason="";
               if(!V28_ForceClosePosition(snapshot.live_position_ticket,InpSymbol,
                     EA_MAGIC_NUMBER,InpMaxDeviationPoints,close_reason))
               {
                  g_v29_unresolved_intent=true;
                  V28_BlockNewEntries("Execution or account state uncertain: "+risk_reason+
                     " | emergency close not confirmed | "+close_reason);
                  return false;
               }

               double residual_risk=0.0;
               int residual_count=0;
               string residual_reason="";
               const bool residual_ok=V28_BuildOwnedInventory(
                  residual_risk,residual_count,residual_reason);
               const bool residual_within=(residual_ok && equity>0.0 &&
                  residual_risk<=aggregate_cap_money+aggregate_tolerance);
               if(!residual_within)
                  risk_reason+="; residual account risk remains uncertain: "+residual_reason;
               return V29_ConsumeRejectedIntent(intent,direction,pending_time,
                  risk_reason,!residual_within);
            }

            V28_PositionPlan plan;
            plan.position_identifier=snapshot.position_identifier;
            plan.symbol=InpSymbol;
            plan.direction=intent.direction;
            plan.initial_entry=snapshot.average_fill_price;
            plan.initial_sl=intent.stop_loss;
            plan.initial_tp=intent.take_profit;
            plan.initial_volume=snapshot.filled_volume;
            plan.initial_risk_distance=MathAbs(
               plan.initial_entry-plan.initial_sl);
            plan.tp_mode=intent.tp_mode;
            plan.be_trigger_r=intent.be_trigger_r;
            plan.trailing_enabled=intent.trailing_enabled;
            plan.trailing_atr_multiple=intent.trailing_atr_multiple;
            plan.revision=(long)TimeLocal();
            if(plan.position_identifier==0 ||
               plan.initial_entry<=0.0 || plan.initial_sl<=0.0 ||
               plan.initial_risk_distance<=0.0 ||
               !V28_SavePositionPlan(EA_MAGIC_NUMBER,plan))
            {
               g_v29_unresolved_intent=true;
               V28_BlockNewEntries("Execution or account state uncertain: filled position plan could not be restored");
               return false;
            }
         }
      }

      intent.state=V29_INTENT_FILLED;
      if(!V29_SaveExecutionIntent(intent))
      {
         g_v29_unresolved_intent=true;
         V28_BlockNewEntries("Execution or account state uncertain: filled intent status could not be persisted");
         return false;
      }

      const ulong m5_id=g_m5.m5_setup_id;
      g_entry_count++;
      if(!V29_AdvanceM5SetupAfterConsumption(m5_id,direction,pending_time,
            "ORDER_RECOVERY","M5 signal consumed after recovered server fill"))
      {
         g_v29_unresolved_intent=true;
         V28_BlockNewEntries("Execution or account state uncertain: reconciled fill could not be committed to M5 snapshot");
         return false;
      }
      g_v29_reconciliation_resolved=true;
      PrintFormat("V29 recovered filled execution after restart | M5_setup=%I64u | order=%I64u | signal=%s",
         m5_id,intent.order_ticket,
         TimeToString(pending_time,TIME_DATE|TIME_MINUTES));
      return true;
   }

   if(snapshot.state==V28_EXEC_REJECTED ||
      snapshot.state==V28_EXEC_CANCELLED)
      return V29_ConsumeRejectedIntent(intent,direction,pending_time,
         "Server confirmed the entry order was rejected or cancelled without a fill",false);

   g_v29_unresolved_intent=true;
   V28_BlockNewEntries("Execution or account state uncertain: server order is still pending or ambiguous");
   return false;
}

bool V29_ReconcilePendingIntent(const int direction)
{
   V28_ActivateDirection(direction);
   if(g_setup_entry_status!=V28_ENTRY_IN_PROGRESS)
      return true;

   if(!V28_TryAcquireEntryLock(120))
   {
      g_v29_reconciliation_deferred=true;
      Print("V29: startup intent reconciliation deferred because another instance holds the shared entry lock; no permanent block is created for lock contention alone.");
      return false;
   }

   // Reload the authoritative M5 snapshot under the shared entry lock.
   const int side=V28_DirectionIndex(direction);
   int restored_status=V28_ENTRY_UNPROCESSED;
   int restored_count=0;
   datetime consumed_time=0;
   datetime pending_time=0;
   const int restore_status=V29_RestoreM5TriggerSnapshot(
      InpSymbol,direction,g_m5_by_direction[side],restored_status,
      restored_count,consumed_time,pending_time);
   bool reconciled=false;
   if(restore_status!=1 || g_m5_by_direction[side].m5_setup_id==0 ||
      g_m5_by_direction[side].direction!=direction ||
      restored_status!=V28_ENTRY_IN_PROGRESS || pending_time<=0)
   {
      g_v29_unresolved_intent=true;
      V28_ActivateDirection(direction);
      V28_BlockNewEntries("Execution or account state uncertain: authoritative M5 snapshot is missing, corrupt, or has no pending intent");
   }
   else
   {
      g_entry_status_by_direction[side]=restored_status;
      g_entry_count_by_direction[side]=restored_count;
      g_last_entry_signal_time_by_direction[side]=consumed_time;
      g_pending_entry_signal_time_by_direction[side]=pending_time;
      V28_ActivateDirection(direction);
      reconciled=V29_ReconcilePendingIntentUnlocked(direction);
   }

   const bool released=V28_ReleaseEntryLock();
   if(!released)
   {
      g_v29_reconciliation_deferred=true;
      Print("V29 WARNING: startup reconciliation lock release failed; the 120-second lease will expire. No permanent entry block is created for release failure alone.");
   }
   return reconciled;
}

bool V29_ReconcileAllPendingIntents()
{
   g_v29_unresolved_intent=false;
   g_v29_reconciliation_resolved=false;
   g_v29_reconciliation_deferred=false;
   const bool buy_ok=V29_ReconcilePendingIntent(V28_SETUP_BUY);
   const bool sell_ok=V29_ReconcilePendingIntent(V28_SETUP_SELL);
   const bool fully_resolved=(buy_ok && sell_ok &&
      !g_v29_unresolved_intent &&
      !g_v29_reconciliation_deferred &&
      !g_v29_persistence_corrupt);
   if(fully_resolved)
   {
      // Both BUY and SELL snapshots were checked. If neither contains an
      // IN_PROGRESS signal, the absence of pending intents is itself a
      // completed reconciliation and may release an old uncertainty block.
      g_v29_reconciliation_resolved=true;
      Print("V29 startup reconciliation completed: no unresolved BUY/SELL execution intents remain.");
   }
   return fully_resolved;
}

string V29_BarCursorKey(const string symbol,
                          const ENUM_TIMEFRAMES timeframe,
                          const int direction)
{
   return StringFormat("V29.CUR.%I64d.%u.%d.%d",
      AccountInfoInteger(ACCOUNT_LOGIN),V28_SymbolHash(symbol),
      (int)timeframe,direction);
}

datetime V29_LoadBarCursor(const string symbol,
                           const ENUM_TIMEFRAMES timeframe,
                           const int direction)
{
   const string file_name=V29_CursorStateFile(symbol,timeframe,direction);
   string body;
   const int file_status=V29_ReadAtomicRecord(file_name,body);
   if(file_status<0) return 0;
   if(file_status==1)
   {
      string fields[];
      if(StringSplit(body,'|',fields)!=3 ||
         (int)StringToInteger(fields[0])!=(int)timeframe ||
         (int)StringToInteger(fields[1])!=direction)
      {
         g_v29_persistence_corrupt=true;
         g_v29_persistence_reason="Bar cursor snapshot fields are incomplete or mismatched";
         return 0;
      }
      const datetime saved=(datetime)StringToInteger(fields[2]);
      if(saved<=0)
      {
         g_v29_persistence_corrupt=true;
         g_v29_persistence_reason="Bar cursor snapshot contains an invalid timestamp";
         return 0;
      }
      const int saved_shift=iBarShift(symbol,timeframe,saved,true);
      if(saved_shift<1)
         PrintFormat("V29 cursor history unavailable | TF=%d | saved=%s",
                     (int)timeframe,TimeToString(saved,TIME_DATE|TIME_MINUTES));
      return saved;
   }

   // One-time migration from the former terminal-global cursor store.
   const string legacy_key=V29_BarCursorKey(symbol,timeframe,direction);
   if(GlobalVariableCheck(legacy_key))
   {
      const datetime legacy=(datetime)GlobalVariableGet(legacy_key);
      if(legacy>0)
      {
         if(!V29_SaveBarCursor(symbol,timeframe,direction,legacy))
         {
            g_v29_persistence_corrupt=true;
            g_v29_persistence_reason="Legacy bar cursor could not be migrated to durable storage";
            return 0;
         }
         return legacy;
      }
   }

   // No file and no legacy cursor is a genuine first-start state.
   const datetime latest=iTime(symbol,timeframe,1);
   if(latest>0 && V29_SaveBarCursor(symbol,timeframe,direction,latest))
      return latest;
   return 0;
}

bool V29_SaveBarCursor(const string symbol,
                       const ENUM_TIMEFRAMES timeframe,
                       const int direction,
                       const datetime bar_time)
{
   if(symbol=="" || bar_time<=0) return false;
   const string key=V29_BarCursorKey(symbol,timeframe,direction);
   const string file_name=V29_CursorStateFile(symbol,timeframe,direction);
   const string lock_base=V28_SetupKey(
      symbol,StringFormat("CUR.%d.%d",(int)timeframe,direction));
   double lease_value=0.0;
   if(!V28_AcquireSetupWriteLock(lock_base,lease_value))
      return false;

   bool saved=false;
   string body;
   const int file_status=V29_ReadAtomicRecord(file_name,body);
   if(file_status<0)
   {
      V28_ReleaseSetupWriteLock(lock_base,lease_value);
      return false;
   }
   if(file_status==1)
   {
      string fields[];
      if(StringSplit(body,'|',fields)!=3 ||
         (int)StringToInteger(fields[0])!=(int)timeframe ||
         (int)StringToInteger(fields[1])!=direction)
      {
         g_v29_persistence_corrupt=true;
         g_v29_persistence_reason="Bar cursor snapshot identity mismatch during write";
         V28_ReleaseSetupWriteLock(lock_base,lease_value);
         return false;
      }
      const datetime current=(datetime)StringToInteger(fields[2]);
      if(current>bar_time)
      {
         PrintFormat("V29 cursor regression rejected | TF=%d | direction=%d | current=%s | incoming=%s",
            (int)timeframe,direction,
            TimeToString(current,TIME_DATE|TIME_MINUTES),
            TimeToString(bar_time,TIME_DATE|TIME_MINUTES));
         V28_ReleaseSetupWriteLock(lock_base,lease_value);
         return false;
      }
      if(current==bar_time)
      {
         V28_ReleaseSetupWriteLock(lock_base,lease_value);
         return true;
      }
   }
   else if(GlobalVariableCheck(key) &&
           (datetime)GlobalVariableGet(key)>bar_time)
   {
      V28_ReleaseSetupWriteLock(lock_base,lease_value);
      return false;
   }

   const string next_body=StringFormat("%d|%d|%I64d",
      (int)timeframe,direction,(long)bar_time);
   saved=V29_WriteAtomicRecord(file_name,next_body);
   if(saved)
   {
      // Keep the old terminal-global value as a cache/rollback aid only.
      if(GlobalVariableSet(key,(double)bar_time)==0)
         Print("V29 WARNING: durable cursor saved, but legacy terminal-global cache could not be updated.");
      else
         GlobalVariablesFlush();
   }
   V28_ReleaseSetupWriteLock(lock_base,lease_value);
   return saved;
}

bool V29_GetNextClosedBarAfter(const string symbol,
                               const ENUM_TIMEFRAMES timeframe,
                               const datetime last_processed,
                               const datetime latest_closed,
                               MqlRates &bar)
{
   if(last_processed<=0 || latest_closed<=last_processed)
      return false;
   const int cursor_shift=iBarShift(symbol,timeframe,last_processed,true);
   if(cursor_shift<2)
   {
      // A missing/too-recent cursor is a data-history problem, not a normal
      // "no new bar" condition. Keep the cursor unchanged and report it
      // periodically so the engine can retry after history synchronization.
      static datetime last_cursor_warning_m5=0;
      static datetime last_cursor_warning_h1=0;
      static datetime last_cursor_warning_m30=0;
      static datetime last_cursor_warning_h4=0;
      static datetime last_cursor_warning_other=0;
      const datetime warning_time=TimeCurrent();
      bool should_warn=false;
      if(timeframe==PERIOD_M5)
      {
         should_warn=(last_cursor_warning_m5==0 || warning_time-last_cursor_warning_m5>=60);
         if(should_warn) last_cursor_warning_m5=(warning_time>0 ? warning_time : 1);
      }
      else if(timeframe==PERIOD_H1)
      {
         should_warn=(last_cursor_warning_h1==0 || warning_time-last_cursor_warning_h1>=60);
         if(should_warn) last_cursor_warning_h1=(warning_time>0 ? warning_time : 1);
      }
      else if(timeframe==PERIOD_M30)
      {
         should_warn=(last_cursor_warning_m30==0 || warning_time-last_cursor_warning_m30>=60);
         if(should_warn) last_cursor_warning_m30=(warning_time>0 ? warning_time : 1);
      }
      else if(timeframe==PERIOD_H4)
      {
         should_warn=(last_cursor_warning_h4==0 || warning_time-last_cursor_warning_h4>=60);
         if(should_warn) last_cursor_warning_h4=(warning_time>0 ? warning_time : 1);
      }
      else
      {
         should_warn=(last_cursor_warning_other==0 || warning_time-last_cursor_warning_other>=60);
         if(should_warn) last_cursor_warning_other=(warning_time>0 ? warning_time : 1);
      }
      if(should_warn)
      {
         PrintFormat("V29 CURSOR HISTORY ERROR | %s | TF=%d | cursor=%s | latest_closed=%s | shift=%d | history must synchronize; cursor not advanced",
            symbol,(int)timeframe,
            TimeToString(last_processed,TIME_DATE|TIME_MINUTES),
            TimeToString(latest_closed,TIME_DATE|TIME_MINUTES),
            cursor_shift);
         if(timeframe==PERIOD_M5)
            V29_LogTradingEvent(symbol,g_m5.m5_setup_id,
               g_active_setup_direction,PERIOD_M5,"M5_CURSOR","WAIT",
               "Last processed M5 candle is missing from synchronized history",
               StringFormat("cursor=%s | latest_closed=%s | shift=%d | cursor unchanged",
                  TimeToString(last_processed,TIME_DATE|TIME_MINUTES),
                  TimeToString(latest_closed,TIME_DATE|TIME_MINUTES),
                  cursor_shift));
      }
      return false;
   }
   const int next_shift=cursor_shift-1;
   if(next_shift<1)
      return false;
   MqlRates rates[];
   ArraySetAsSeries(rates,true);
   if(CopyRates(symbol,timeframe,next_shift,1,rates)!=1)
   {
      if(timeframe==PERIOD_M5)
         V29_LogTradingEvent(symbol,g_m5.m5_setup_id,
            g_active_setup_direction,PERIOD_M5,"M5_DATA","WAIT",
            "Next closed M5 candle could not be loaded from synchronized history",
            StringFormat("cursor=%s | next_shift=%d | cursor unchanged",
               TimeToString(last_processed,TIME_DATE|TIME_MINUTES),
               next_shift));
      return false;
   }
   bar=rates[0];
   return (bar.time>last_processed && bar.time<=latest_closed);
}

//+------------------------------------------------------------------+
//| H4/H1 context processing (never an entry gate in V29)             |
//+------------------------------------------------------------------+
bool V28_ProcessH1Bar(const MqlRates &h1bar,const double atr_h1)
{
   if(h1bar.time<=0 || atr_h1<=0.0)
      return false;

   // H4 is refreshed for display/context only. It never controls H1 analysis.
   V28_StructureSnapshot h4;
   if(V28_GetH4Bias(InpSymbol,InpH4PivotLeft,InpH4PivotRight,
                    InpStructureLookback,h4) && h4.reliable)
      g_h4_bias=h4.bias;
   else
      g_h4_bias=V28_BIAS_NEUTRAL;

   // H1 derives its own bias from pivots confirmed no later than this bar.
   V28_SwingPoint latest_high,previous_high,latest_low,previous_low;
   const bool have_highs=V28_GetLastTwoPivots(
      InpSymbol,PERIOD_H1,true,InpH1PivotSize,InpH1PivotSize,
      InpStructureLookback,latest_high,previous_high);
   const bool have_lows=V28_GetLastTwoPivots(
      InpSymbol,PERIOD_H1,false,InpH1PivotSize,InpH1PivotSize,
      InpStructureLookback,latest_low,previous_low);

   if(!have_highs || !have_lows)
   {
      g_h1.phase=V28_H1_PAUSED;
      g_h1.reason="Insufficient confirmed H1 pivots; context unavailable";
      PrintFormat("V29 H1 context | H4=%d | H1=unavailable | M30/M5 remains independent",
                  (int)g_h4_bias);
      return true;
   }

   const bool higher_high=latest_high.price>previous_high.price;
   const bool higher_low=latest_low.price>previous_low.price;
   const bool lower_high=latest_high.price<previous_high.price;
   const bool lower_low=latest_low.price<previous_low.price;

   V28_MarketBias h1_bias=V28_BIAS_NEUTRAL;
   if(higher_high && higher_low)
      h1_bias=V28_BIAS_BULLISH;
   else if(lower_high && lower_low)
      h1_bias=V28_BIAS_BEARISH;

   if(h1_bias==V28_BIAS_NEUTRAL)
   {
      g_h1.phase=V28_H1_PAUSED;
      g_h1.reason="H1 structure mixed or neutral; informational context only";
      PrintFormat("V29 H1 context | H4=%d | H1=neutral | M30/M5 remains independent",
                  (int)g_h4_bias);
      return true;
   }

   MqlRates h1_closed=h1bar;
   h1_closed.time+=PeriodSeconds(PERIOD_H1);
   V28_ProcessH1Correction(
      InpSymbol,h1_bias,h1_closed,InpH1PivotSize,InpStructureLookback,
      InpH1CorrectionEndMethod,InpH1EndBufferATR,atr_h1,g_h1);

   PrintFormat("V29 H1 context | H4=%d (context only) | H1=%d | phase=%d | %s",
               (int)g_h4_bias,(int)h1_bias,(int)g_h1.phase,g_h1.reason);
   return true;
}
//+------------------------------------------------------------------+
//| M30 BOS, post-wick and retest processing                          |
//+------------------------------------------------------------------+
bool V28_StartM30FromClosedBar(const MqlRates &bar,
                               const double atr_m30,
                               const int direction,
                               const bool allow_wick_only)
{
   if(direction!=g_active_setup_direction)
      return false;
   // Do not overwrite a setup that is still awaiting execution or whose
   // order outcome is unresolved. Completed/rejected setups may be replaced
   // by a later BOS in the same direction.
   if((g_setup_entry_status==V28_ENTRY_UNPROCESSED ||
       g_setup_entry_status==V28_ENTRY_IN_PROGRESS) &&
      g_m30.phase!=V28_M30_IDLE &&
      g_m30.phase!=V28_M30_INVALID &&
      g_m30.phase!=V28_M30_EXPIRED)
      return false;
   const bool bullish=(direction>0);
   V28_SwingPoint latest,previous;
   if(!V28_GetLastTwoPivots(InpSymbol,PERIOD_M30,bullish,
                            InpM30PivotSize,InpM30PivotSize,
                            InpStructureLookback,latest,previous))
      return false;
   if(latest.confirmation_time>bar.time+PeriodSeconds(PERIOD_M30))
      return false;

   const double selected_bos_buffer_atr=(InpM30BOSBufferMode==V29_BOS_BUFFER_010_ATR ?
      InpM30BOSBufferATR_010 : InpM30BOSBufferATR_020);
   const double buffer=selected_bos_buffer_atr*atr_m30;
   const int analysis_shift=V29_GetAnalysisShift(InpSymbol,PERIOD_M30);
   if(analysis_shift<0) return false;
   const double previous_close=iClose(InpSymbol,PERIOD_M30,analysis_shift+1);
   if(previous_close<=0.0) return false;

   const bool direct=(bullish ?
      (previous_close<=latest.price+buffer && bar.close>latest.price+buffer) :
      (previous_close>=latest.price-buffer && bar.close<latest.price-buffer));
   if(direct)
   {
      V28_SwingPoint protected_point;
      if(!V28_FindPivotBefore(InpSymbol,PERIOD_M30,!bullish,bar.time,
                              InpM30PivotSize,InpM30PivotSize,
                              InpStructureLookback,protected_point))
         return false;
      if(protected_point.confirmation_time>bar.time+PeriodSeconds(PERIOD_M30))
         return false;

      const bool started=V28_StartDirectM30Setup(
         InpSymbol,direction,latest.price,protected_point.price,
         bar.time+PeriodSeconds(PERIOD_M30),InpM30RetestExpiryBars,
         (InpM30RetestToleranceMode==V29_RETEST_TOLERANCE_EXACT ?
             InpM30RetestToleranceATR_EXACT :
             (InpM30RetestToleranceMode==V29_RETEST_TOLERANCE_020_ATR ?
              InpM30RetestToleranceATR_020 : InpM30RetestToleranceATR_010))*atr_m30,
         InpM30RetestConfirmationMode,g_m30);
      if(started)
      {
         // M30 context must never reset or invalidate the independent M5 engine.
         V28_SaveCurrentM30Setup();
         V29_LogTradingEvent(InpSymbol,g_m30.setup_id,g_m30.direction,
            PERIOD_M30,"M30_SETUP","INFORMATION",g_m30.reason,
            "close-confirmed M30 BOS; M5 execution remains independent; H4/H1 are context only");
         PrintFormat("V29 new M30 BOS setup | id=%I64u | direction=%d",
                     g_m30.setup_id,g_m30.direction);
      }
      return started;
   }

   // Confirmed close-BOS checks in both directions run before wick-only events.
   if(!allow_wick_only)
      return false;

   const bool wick_only=(bullish ?
      (previous_close<=latest.price && bar.high>latest.price && bar.close<=latest.price) :
      (previous_close>=latest.price && bar.low<latest.price && bar.close>=latest.price));
   if(wick_only &&
      (g_m30.phase==V28_M30_IDLE || g_m30.phase==V28_M30_INVALID ||
       g_m30.phase==V28_M30_EXPIRED))
   {
      const double extreme=(bullish ? bar.high : bar.low);
      if(V28_StartM30PostWick(InpSymbol,direction,latest.price,extreme,
                              bar.time+PeriodSeconds(PERIOD_M30),
                              InpM30PostWickExpiryBars,g_m30))
      {
         g_m30.setup_id=V28_MakeSetupId(InpSymbol,g_m30.wick_time)+(direction>0 ? 1 : 2);
         g_m30.retest_zone_low=g_m30.bos_level;
         g_m30.retest_zone_high=g_m30.bos_level;
         // M30 context must never reset or invalidate the independent M5 engine.
         V28_SaveCurrentM30Setup();
         V29_LogTradingEvent(InpSymbol,g_m30.setup_id,g_m30.direction,
            PERIOD_M30,"M30_SETUP","INFORMATION",g_m30.reason,
            "M30 wick-only context recorded; M5 execution remains independent");
         PrintFormat("V29 M30 wick-only branch | id=%I64u",g_m30.setup_id);
         return true;
      }
   }
   return false;
}
bool V28_ProcessM30Bar(const MqlRates &bar,const double atr_m30)
{
   if(bar.time<=0 || atr_m30<=0.0)
   {
      V29_LogTradingEvent(InpSymbol,g_m30.setup_id,g_m30.direction,
         PERIOD_M30,"M30_DATA","WAIT",
         "Closed M30 candle or aligned ATR is unavailable",
         StringFormat("bar_time=%s | ATR=%.8f",
            TimeToString(bar.time,TIME_DATE|TIME_MINUTES),atr_m30));
      return false;
   }

   // Keep monitoring the protected M30 swing as informational context.
   // A later M30 close may invalidate this context, never the M5 trigger.
   if((g_m30.phase==V28_M30_CONFIRMED ||
       g_m30.phase==V28_M30_WAIT_M5_OPTIONAL_RETEST) &&
      g_setup_entry_status==V28_ENTRY_UNPROCESSED)
   {
      const double invalidation_distance=
         InpM30InvalidationBufferATR*atr_m30;
      const bool invalidated=(g_m30.direction==1 ?
         bar.close<g_m30.protected_swing-invalidation_distance :
         bar.close>g_m30.protected_swing+invalidation_distance);
      if(invalidated)
      {
         g_m30.phase=V28_M30_INVALID;
         g_m30.reason="Protected M30 swing invalidated; M30 context marked invalid";
         // M30 invalidation is informational; independent M5 state is untouched.
         V28_SaveCurrentM30Setup();
         V29_LogTradingEvent(InpSymbol,g_m30.setup_id,g_m30.direction,
            PERIOD_M30,"M30_SETUP","REJECTED",g_m30.reason,
            "M30 context invalidated; no M5 execution state changed");
         Print("V29: M30 context marked invalid; M5 execution remains independent.");
         return true;
      }
   }

   // Prioritize confirmed candle-close BOS in both directions.
   if(V28_StartM30FromClosedBar(bar,atr_m30,1,false))
      return true;
   if(V28_StartM30FromClosedBar(bar,atr_m30,-1,false))
      return true;
   // Consider wick-only events only after both close-BOS checks.
   if(V28_StartM30FromClosedBar(bar,atr_m30,1,true))
      return true;
   if(V28_StartM30FromClosedBar(bar,atr_m30,-1,true))
      return true;

   if(g_m30.phase==V28_M30_POST_WICK)
   {
      if(V28_TryConfirmPostWick(
         InpSymbol,InpM30PivotSize,InpM30PivotSize,
         InpStructureLookback,InpM30RetestExpiryBars,
         (InpM30RetestToleranceMode==V29_RETEST_TOLERANCE_EXACT ?
             InpM30RetestToleranceATR_EXACT :
             (InpM30RetestToleranceMode==V29_RETEST_TOLERANCE_020_ATR ?
              InpM30RetestToleranceATR_020 : InpM30RetestToleranceATR_010))*atr_m30,
         InpM30RetestConfirmationMode,
         bar.time+PeriodSeconds(PERIOD_M30),bar.close,g_m30))
      {
         // M30 confirmation does not activate or reset the M5 engine.
         V28_SaveCurrentM30Setup();
         V29_LogTradingEvent(InpSymbol,g_m30.setup_id,g_m30.direction,
            PERIOD_M30,"M30_SETUP","INFORMATION",g_m30.reason,
            "post-wick M30 context confirmed; M5 execution remains independent");
         PrintFormat("V29 post-wick M30 BOS confirmed | id=%I64u",
                     g_m30.setup_id);
      }
      else
      {
         if(g_m30.phase==V28_M30_EXPIRED)
         {
            V28_SaveCurrentM30Setup();
            V29_LogTradingEvent(InpSymbol,g_m30.setup_id,g_m30.direction,
               PERIOD_M30,"M30_SETUP","EXPIRED",g_m30.reason,
               "post-wick confirmation window elapsed");
         }
         else if(g_m30.reason!="")
            V29_LogTradingEvent(InpSymbol,g_m30.setup_id,g_m30.direction,
               PERIOD_M30,"M30_SETUP","WAIT",g_m30.reason,
               StringFormat("closed_bar=%s",TimeToString(bar.time,TIME_DATE|TIME_MINUTES)));
      }
      return true;
   }

   if(g_m30.phase==V28_M30_WAIT_RETEST ||
      g_m30.phase==V28_M30_WAIT_RETEST_CONFIRM ||
      g_m30.phase==V28_M30_WAIT_M5_OPTIONAL_RETEST)
   {
      if(V28_ProcessM30Retest(InpSymbol,bar,atr_m30,
                              InpM30InvalidationBufferATR,g_m30))
      {
         V28_SaveCurrentM30Setup();
         V29_LogTradingEvent(InpSymbol,g_m30.setup_id,g_m30.direction,
            PERIOD_M30,"M30_RETEST","INFORMATION",g_m30.reason,
            "M30 setup confirmed; M5 remains the execution trigger");
         PrintFormat("V29 M30 retest confirmed | setup=%I64u",
                     g_m30.setup_id);
      }
      else
      {
         V28_SaveCurrentM30Setup();
      }
      const string m30_status=(g_m30.phase==V28_M30_INVALID ? "REJECTED" :
         (g_m30.phase==V28_M30_EXPIRED ? "EXPIRED" : "WAIT"));
      if(g_m30.reason!="")
         V29_LogTradingEvent(InpSymbol,g_m30.setup_id,g_m30.direction,
            PERIOD_M30,"M30_SETUP",m30_status,g_m30.reason,
            StringFormat("closed_bar=%s | ATR=%.8f",
               TimeToString(bar.time,TIME_DATE|TIME_MINUTES),atr_m30));
   }
   return true;
}

//+------------------------------------------------------------------+
//| Tick-level first retest contact                                  |
//+------------------------------------------------------------------+
void V28_CheckIntrabarRetest()
{
   if((g_m30.phase!=V28_M30_WAIT_RETEST &&
       g_m30.phase!=V28_M30_WAIT_M5_OPTIONAL_RETEST) ||
      g_m30.first_retest_time>0)
      return;

   MqlTick tick;
   if(!SymbolInfoTick(InpSymbol,tick) || tick.time<=0)
      return;

   if(g_m30.phase==V28_M30_WAIT_M5_OPTIONAL_RETEST &&
      tick.time>g_m30.expiry_time)
      return;

   const double price=(g_m30.direction==1 ? tick.bid : tick.ask);
   if(price<g_m30.retest_zone_low || price>g_m30.retest_zone_high)
   {
      if(tick.time>g_m30.expiry_time)
      {
         g_m30.phase=V28_M30_EXPIRED;
         g_m30.reason="No tick-level retest before expiry";
         V28_SaveCurrentM30Setup();
         V29_LogTradingEvent(InpSymbol,g_m30.setup_id,g_m30.direction,
            PERIOD_M30,"M30_RETEST","EXPIRED",g_m30.reason,
            "no intrabar first contact before setup expiry");
      }
      return;
   }

   if(tick.time<=g_m30.expiry_time)
   {
      g_m30.first_retest_time=tick.time;
      g_m30.first_contact_on_time=true;
      if(g_m30.phase!=V28_M30_WAIT_M5_OPTIONAL_RETEST)
         g_m30.phase=V28_M30_WAIT_RETEST_CONFIRM;
      g_m30.reason="First retest contact captured from live tick; M5 remains active";
      V28_SaveCurrentM30Setup();
      PrintFormat("V29 first retest contact | setup=%I64u | time=%s",
                  g_m30.setup_id,TimeToString(tick.time,TIME_DATE|TIME_SECONDS));
   }
   else
   {
      g_m30.phase=V28_M30_EXPIRED;
      g_m30.reason="First tick-level retest occurred after expiry";
      V28_SaveCurrentM30Setup();
   }
}

//+------------------------------------------------------------------+
//| Entry validation, sizing, execution and persistence              |
//+------------------------------------------------------------------+
bool V29_CommitM5ExecutionSnapshot(const string failure_reason)
{
   if(!V29_SaveM5TriggerSnapshot(g_m5,g_setup_entry_status,
         g_entry_count,g_last_entry_signal_time,
         g_pending_entry_signal_time))
   {
      V28_BlockNewEntries(failure_reason);
      Print("V29 CRITICAL: M5 execution snapshot could not be committed: "+failure_reason);
      return false;
   }
   V28_StoreActiveDirection();
   return true;
}

// Consume and re-arm a permanently rejected M5 signal through the same
// durable setup-advance path used after fills and server rejections.
bool V29_ConsumeRejectedM5Signal(const string reason)
{
   return V29_AdvanceM5SetupAfterConsumption(g_m5.m5_setup_id,
      g_m5.direction,g_m5.signal_time,"M5_REARM",reason);
}

bool V28_ExecuteConfirmedSignal(const double atr_m5)
{
   if(!InpEnableNewEntries)
   {
      // Keep the confirmed signal pending. If the user enables entries
      // later, OnTick can process it while it is still fresh.
      V28_LogTemporaryEntryBlock("New entries disabled by InpEnableNewEntries=false");
      return false;
   }

   if(g_v29_persistence_corrupt)
   {
      V28_BlockNewEntries(g_v29_persistence_reason);
      return false;
   }
   if(g_v29_reconciliation_deferred)
   {
      V28_LogTemporaryEntryBlock("Startup reconciliation is waiting for the shared entry lock");
      return false;
   }
   if(g_block_new_entries || V28_IsGlobalEntryBlocked())
   {
      V28_LogTemporaryEntryBlock("Global entry gate is active; new entries remain blocked");
      return false;
   }
   if(g_setup_entry_status!=V28_ENTRY_UNPROCESSED)
   {
      V28_LogTemporaryEntryBlock(StringFormat(
         "Current M5 signal is not eligible for execution (entry_status=%d)",
         g_setup_entry_status));
      return false;
   }

   if(g_m5.state!=V28_M5_SIGNAL_CONFIRMED || g_m5.m5_setup_id==0 ||
      (g_m5.direction!=V28_SETUP_BUY && g_m5.direction!=V28_SETUP_SELL))
      return false;
   const int direction=g_m5.direction;
   const ulong m5_id=g_m5.m5_setup_id;

   if(g_account.login<=0 ||
      (ENUM_ACCOUNT_TRADE_MODE)AccountInfoInteger(ACCOUNT_TRADE_MODE)
         !=ACCOUNT_TRADE_MODE_DEMO)
   {
      V29_LogTradingEvent(InpSymbol,m5_id,direction,
         PERIOD_M5,"FINAL_VALIDATION","BLOCKED",
         "Entries are permitted on demo accounts only",
         "no order request was sent");
      Print("V29 SAFETY: entries are permitted on demo accounts only.");
      if(!V29_ConsumeRejectedM5Signal("Account is not demo; no order was sent"))
            return false;
      return false;
   }

   const datetime now=TimeCurrent();
   if(now<=0 || g_m5.signal_time<=0 || now<g_m5.signal_time ||
      now-g_m5.signal_time>=PeriodSeconds(PERIOD_M5))
   {
      if(!V29_ConsumeRejectedM5Signal("M5 signal expired before validation completed"))
            return false;
      V29_LogTradingEvent(InpSymbol,m5_id,direction,
         PERIOD_M5,"FINAL_VALIDATION","REJECTED",
         "M5 signal timing is not reliable",
         StringFormat("now=%s | signal=%s",TimeToString(now,TIME_DATE|TIME_MINUTES),
            TimeToString(g_m5.signal_time,TIME_DATE|TIME_MINUTES)));
      Print("V29 entry rejected: M5 signal timing is not reliable.");
      return false;
   }

   // Each confirmed M5 close is consumed once; later independent M5
   // pivots may trigger additional entries in the autonomous M5 cycle.
   if(g_last_entry_signal_time>0 &&
      g_m5.signal_time<=g_last_entry_signal_time)
   {
      V28_LogTemporaryEntryBlock("Duplicate or already-consumed M5 signal rejected.");
      return false;
   }

   string loss_reason;
   V28_RefreshLossPause(EA_MAGIC_NUMBER,InpLossPauseAfter,
                        InpHistoryLookbackDays,loss_reason);
   if(!V28_AllowNewSignalAfterLossPause(
      EA_MAGIC_NUMBER,InpLossPauseAfter,InpHistoryLookbackDays,true,
      loss_reason))
   {
      V28_LogTemporaryEntryBlock("Loss-streak history/pause check: "+loss_reason);
      return false;
   }

   V28_NewsDecision news;
   if(!V28_GetNewsDecision(InpNewsLeadMinutes,InpNewsPostMinutes,news) ||
      !news.allow_new_entry)
   {
      V28_LogTemporaryEntryBlock("News filter: "+news.reason);
      return false;
   }

   const ENUM_ORDER_TYPE order_type=(direction==1 ?
      ORDER_TYPE_BUY : ORDER_TYPE_SELL);
   const double active_spread_limit=(news.mode==V28_NEWS_MODE_NEWS ?
      InpMaxSpreadNewsPoints : InpMaxSpreadNormalPoints);
   string reason;
   if(!V28_ApplySpreadDanger(InpSymbol,active_spread_limit,news,reason))
   {
      V28_LogTemporaryEntryBlock("Market conditions: "+reason);
      return false;
   }
   if(!V28_CheckMarketConditions(InpSymbol,order_type,
                                 active_spread_limit,
                                 InpMaxQuoteAgeSeconds,reason))
   {
      V28_LogTemporaryEntryBlock("Market conditions: "+reason);
      return false;
   }

   if(!V28_CheckAccountModeForEntry(g_account,InpSymbol,
                                    direction,reason))
   {
      V28_LogTemporaryEntryBlock("Account mode/position conflict: "+reason);
      return false;
   }

   int owned_count=0;
   double aggregate_risk=0.0;
   if(!V28_BuildOwnedInventory(aggregate_risk,owned_count))
   {
      Print("V29 entry blocked: EA position inventory/risk is unknown.");
      V28_BlockNewEntries("Execution or account state uncertain");
      return false;
   }
   if(owned_count>=InpMaxOpenPositions)
   {
      V28_LogTemporaryEntryBlock("Global EA position cap reached.");
      return false;
   }

   double stop_loss=0.0;
   if(!V28_BuildStructuralStop(InpSymbol,direction,
                               g_m5.signal_time,InpM5PivotSize,
                               InpStructureLookback,atr_m5,
                               InpM5SL_ATR_Margin,stop_loss))
   {
      V28_LogTemporaryEntryBlock("Structural M5 stop/data not available yet.");
      return false;
   }

   V28_FVGZone fvg;
   // The optional entry filter is always evaluated on M5. A higher
   // timeframe FVG must never become a hidden M30/H1/H4 entry dependency.
   if(!V28_PassOptionalFVG(InpUseOptionalFVG,InpSymbol,
                           PERIOD_M5,direction,
                           InpStructureLookback,InpFVGMinimumGapATR,
                           14,fvg))
   {
      V29_LogTradingEvent(InpSymbol,m5_id,direction,
         PERIOD_M5,"OPTIONAL_FVG","REJECTED",
         "Optional FVG filter did not pass",
         "the optional filter rejected this M5 signal");
      Print("V29 entry rejected: optional FVG filter did not pass.");
      if(!V29_ConsumeRejectedM5Signal("Optional FVG filter rejected the M5 setup"))
            return false;
      return false;
   }

   MqlTick tick;
   if(!SymbolInfoTick(InpSymbol,tick) || tick.bid<=0.0 || tick.ask<=0.0)
   {
      V28_LogTemporaryEntryBlock("No valid live quote; retrying while signal is fresh.");
      return false;
   }
   const double entry=(order_type==ORDER_TYPE_BUY ? tick.ask : tick.bid);
   const double point=SymbolInfoDouble(InpSymbol,SYMBOL_POINT);
   if(point<=0.0)
   {
      V28_LogTemporaryEntryBlock("Symbol point size unavailable; retrying.");
      return false;
   }
   // Size and target from the worst fill permitted by the deviation limit.
   const double risk_entry=(order_type==ORDER_TYPE_BUY ?
      entry+InpMaxDeviationPoints*point :
      entry-InpMaxDeviationPoints*point);
   if(risk_entry<=0.0)
   {
      V28_LogTemporaryEntryBlock("Risk-sized entry price is invalid; retrying.");
      return false;
   }

   double structural_target=0.0;
   if(InpTakeProfitMode==V28_TP_STRUCTURAL &&
      !V28_GetStructuralTarget(direction,g_m5.signal_time,
                               risk_entry,structural_target))
   {
      V29_LogTradingEvent(InpSymbol,m5_id,direction,
         PERIOD_M5,"FINAL_VALIDATION","REJECTED",
         "No confirmed M5 structural target beyond entry",
         "structural TP mode selected; no order request was sent");
      Print("V29 entry rejected: no confirmed M5 structural target beyond entry.");
      if(!V29_ConsumeRejectedM5Signal("No confirmed M5 structural target beyond entry"))
            return false;
      return false;
   }

   double take_profit=0.0;
   if(!V28_ComputeTakeProfit(InpSymbol,direction,risk_entry,stop_loss,
                             InpTakeProfitMode,structural_target,1.0,take_profit))
   {
      V29_LogTradingEvent(InpSymbol,m5_id,direction,
         PERIOD_M5,"FINAL_VALIDATION","REJECTED",
         "Take-profit calculation failed","no order request was sent");
      Print("V29 entry rejected: take-profit calculation failed.");
      if(!V29_ConsumeRejectedM5Signal("Take-profit calculation failed"))
            return false;
      return false;
   }

   V28_RiskDecision risk;
   if(!V28_CalculateRiskVolume(
      InpSymbol,order_type,risk_entry,stop_loss,
      InpRiskPercent*news.risk_multiplier,
      aggregate_risk,V29_GetEffectiveAggregateRiskCapPercent(),true,
      InpMaxMarginFraction,risk) || !risk.allowed)
   {
      if(StringFind(risk.reason,
         "PERMANENT: minimum volume exceeds per-trade risk budget")==0)
      {
         V29_LogTradingEvent(InpSymbol,m5_id,direction,PERIOD_M5,
            "RISK_VOLUME","REJECTED",risk.reason,
            "Broker minimum lot cannot respect configured per-trade risk; no OrderSend was sent");
         Print("V29 risk rejection: "+risk.reason);
         if(!V29_ConsumeRejectedM5Signal(
            "Broker minimum lot exceeds configured per-trade risk budget"))
            return false;
         return false;
      }

      V28_LogTemporaryEntryBlock("Risk sizing temporarily unavailable: "+risk.reason);
      return false;
   }

   if(!V28_TryAcquireEntryLock(120))
   {
      V29_LogTradingEvent(InpSymbol,m5_id,direction,
         PERIOD_M5,"ENTRY_LOCK","BLOCKED",
         "Shared entry lock is unavailable",
         "no order request was sent");
      Print("V29 entry blocked: global entry lock unavailable.");
      return false;
   }

   // Re-read the durable setup record only after acquiring the shared lock.
   // This prevents a second EA instance with stale RAM state from submitting
   // the same setup after a lease takeover or terminal scheduling delay.
   // Reload the authoritative M5 snapshot under the shared entry lock.
   const int side=V28_DirectionIndex(direction);
   V28_M5Trigger persisted_m5;
   int persisted_status=V28_ENTRY_UNPROCESSED;
   int persisted_count=0;
   datetime persisted_consumed=0;
   datetime persisted_pending=0;
   const int restore_result=V29_RestoreM5TriggerSnapshot(
      InpSymbol,direction,persisted_m5,persisted_status,
      persisted_count,persisted_consumed,persisted_pending);
   if(restore_result!=1 || persisted_m5.m5_setup_id!=m5_id ||
      persisted_m5.direction!=direction ||
      persisted_m5.signal_time!=g_m5.signal_time)
   {
      V28_BlockNewEntries("Persisted M5 snapshot missing or inconsistent under entry lock");
      V28_ReleaseEntryLock();
      return false;
   }
   if(persisted_consumed>=g_m5.signal_time && persisted_consumed>0)
   {
      g_last_entry_signal_time=persisted_consumed;
      g_entry_count=persisted_count;
      V28_ReleaseEntryLock();
      V28_LogTemporaryEntryBlock("M5 signal was already consumed by another instance.");
      return false;
   }
   if(persisted_status!=V28_ENTRY_UNPROCESSED)
   {
      g_setup_entry_status=persisted_status;
      if(g_setup_entry_status==V28_ENTRY_IN_PROGRESS)
         V28_BlockNewEntries("Another instance has an unresolved IN_PROGRESS M5 signal");
      else
         V29_LogTradingEvent(InpSymbol,m5_id,direction,PERIOD_M5,
            "PERSISTED_M5","BLOCKED",
            "Persisted M5 entry status is not UNPROCESSED",
            StringFormat("persisted_entry_status=%d; no order request was sent",
               (int)persisted_status));
      V28_ReleaseEntryLock();
      return false;
   }
   g_m5_by_direction[side]=persisted_m5;
   g_entry_status_by_direction[side]=persisted_status;
   g_entry_count_by_direction[side]=persisted_count;
   g_last_entry_signal_time_by_direction[side]=persisted_consumed;
   g_pending_entry_signal_time_by_direction[side]=persisted_pending;
   V28_ActivateDirection(direction);

   // M30, H1 and H4 are informational only; none can veto M5 execution.

   bool success=false;
   // Keep the durable setup UNPROCESSED while validating. The shared lease
   // itself prevents duplicate submissions; IN_PROGRESS is written only
   // after the final lock renewal, immediately before OrderSend.

   // Recheck the core conditions after acquiring the shared lock.
   int rechecked_count=0;
   double rechecked_risk=0.0;
   if(!V28_BuildOwnedInventory(rechecked_risk,rechecked_count))
   {
      V28_BlockNewEntries("Final position inventory/risk is unknown under entry lock");
      reason="Final position inventory/risk recheck is unreliable";
   }
   else if(rechecked_count>=InpMaxOpenPositions)
   {
      reason="Global EA position cap reached during final locked recheck";
      V28_KeepSignalPendingForRetry(reason);
   }
   else if(!V28_CheckAccountModeForEntry(g_account,InpSymbol,
                                         direction,reason))
   {
      V28_KeepSignalPendingForRetry("Final locked account check: "+reason);
   }
   else
   {
      V28_NewsDecision final_news;
      MqlTick final_tick;
      ZeroMemory(final_tick);
      V28_RiskDecision final_risk;
      final_risk.reason="Final risk calculation not completed";
      double final_tp=0.0;
      const bool final_news_ok=V28_GetNewsDecision(
         InpNewsLeadMinutes,InpNewsPostMinutes,final_news) &&
         final_news.allow_new_entry;
      const double final_spread_limit=(final_news.mode==V28_NEWS_MODE_NEWS ?
         InpMaxSpreadNewsPoints : InpMaxSpreadNormalPoints);
      const bool final_spread_ok=(!final_news_ok ||
         V28_ApplySpreadDanger(InpSymbol,final_spread_limit,final_news,reason));
      const bool final_quote_ok=SymbolInfoTick(InpSymbol,final_tick) &&
         final_tick.bid>0.0 && final_tick.ask>0.0;
      const bool final_market_ok=(final_spread_ok &&
         V28_CheckMarketConditions(InpSymbol,order_type,final_spread_limit,
                                   InpMaxQuoteAgeSeconds,reason));
      const double final_entry=(order_type==ORDER_TYPE_BUY ?
         final_tick.ask : final_tick.bid);
      const double final_risk_entry=(order_type==ORDER_TYPE_BUY ?
         final_entry+InpMaxDeviationPoints*point :
         final_entry-InpMaxDeviationPoints*point);
      double final_structural_target=0.0;
      const bool final_target_ok=(InpTakeProfitMode!=V28_TP_STRUCTURAL ||
         V28_GetStructuralTarget(direction,g_m5.signal_time,
                                  final_risk_entry,final_structural_target));

      const bool final_risk_ok=(final_risk_entry>0.0 &&
         V28_CalculateRiskVolume(
            InpSymbol,order_type,final_risk_entry,stop_loss,
            InpRiskPercent*final_news.risk_multiplier,
            rechecked_risk,V29_GetEffectiveAggregateRiskCapPercent(),true,
            InpMaxMarginFraction,final_risk) && final_risk.allowed);

      if(!final_news_ok || !final_quote_ok || !final_market_ok ||
         final_risk_entry<=0.0 || !final_risk_ok)
      {
         reason=(!final_news_ok ? "Final news check temporarily blocked entry" :
                 (!final_quote_ok ? "Final quote unavailable" :
                  (!final_market_ok ? "Final market conditions blocked entry" :
                   (!final_risk_ok ? "Final risk sizing unavailable: "+final_risk.reason :
                    "Final risk-sized entry price is invalid"))));

         const bool permanent_minimum_lot_rejection=
            final_news_ok && final_quote_ok && final_market_ok &&
            final_risk_entry>0.0 && !final_risk_ok &&
            StringFind(final_risk.reason,
               "PERMANENT: minimum volume exceeds per-trade risk budget")==0;
         if(permanent_minimum_lot_rejection)
         {
            V29_LogTradingEvent(InpSymbol,m5_id,direction,PERIOD_M5,
               "RISK_VOLUME","REJECTED",final_risk.reason,
               "Final locked risk check: broker minimum lot exceeds individual risk; no OrderSend was sent");
            if(!V29_ConsumeRejectedM5Signal(
                  "Final locked risk check: broker minimum lot exceeds per-trade risk budget"))
               V28_BlockNewEntries("Final permanent M5 risk rejection could not be persisted");
         }
         else
            V28_KeepSignalPendingForRetry(reason);
      }
      else if(!final_target_ok ||
              !V28_ComputeTakeProfit(InpSymbol,direction,final_risk_entry,
                                     stop_loss,InpTakeProfitMode,final_structural_target,1.0,final_tp))
      {
         reason="Final structural target or take-profit calculation failed";
         if(!V29_ConsumeRejectedM5Signal("Final locked target/TP validation failed"))
            V28_BlockNewEntries("Final locked M5 rejection could not be persisted");
         V29_LogTradingEvent(InpSymbol,m5_id,direction,
         PERIOD_M5,"FINAL_VALIDATION","REJECTED",reason,
         "final locked validation failed before OrderSend");
      Print("V29 final permanent signal check failed: "+reason);
      }
      else if(!V28_RenewEntryLock(120))
      {
         // No request has been sent and the durable setup is still UNPROCESSED.
         // Do not write after losing the lease; another owner can safely retry.
         reason="Entry lock ownership lost before OrderSend; signal remains pending";
         V28_LogTemporaryEntryBlock(reason);
      }
      else if(g_block_new_entries || V28_IsGlobalEntryBlocked())
      {
         // Recheck the durable account gate after acquiring/renewing the
         // shared entry lock, immediately before persisting IN_PROGRESS.
         reason="Global entry block became active during final locked validation";
         V29_LogTradingEvent(InpSymbol,m5_id,direction,
            PERIOD_M5,"FINAL_VALIDATION","BLOCKED",reason,
            "no OrderSend request was issued");
      }
      else
      {
      g_pending_entry_signal_time=g_m5.signal_time;
      g_setup_entry_status=V28_ENTRY_IN_PROGRESS;
      if(!V29_SaveM5TriggerSnapshot(g_m5,g_setup_entry_status,g_entry_count,g_last_entry_signal_time,g_pending_entry_signal_time))
      {
         // The anti-duplicate marker must be durable before OrderSend.
         V28_BlockNewEntries("Execution or account state uncertain");
         Print("V29 CRITICAL: could not persist IN_PROGRESS setup state; order not sent.");
      }
      else
      {
      V28_TradeExecutionResult execution;
      success=V28_SendProtectedMarketOrder(
         InpSymbol,order_type,final_risk.volume,stop_loss,final_tp,
         final_risk_entry,final_risk.estimated_risk_money,
         V29_GetEffectiveAggregateRiskCapPercent(),EA_MAGIC_NUMBER,InpMaxDeviationPoints,m5_id,
         g_m5.signal_time,(int)InpTakeProfitMode,InpBreakEvenTriggerR,
         InpEnableATRTrailing,InpTrailingATRMultiple,execution);

      if(success && execution.position_ticket>0 &&
         PositionSelectByTicket(execution.position_ticket))
      {
         double post_fill_aggregate_risk=0.0;
         int post_fill_position_count=0;
         const double post_fill_equity=AccountInfoDouble(ACCOUNT_EQUITY);
         const double aggregate_cap_money=
            post_fill_equity*V29_GetEffectiveAggregateRiskCapPercent()/100.0;
         const double aggregate_tolerance=
            V29_RiskMoneyTolerance(aggregate_cap_money);
         const bool post_fill_inventory_ok=
            post_fill_equity>0.0 &&
            V28_BuildOwnedInventory(post_fill_aggregate_risk,
                                    post_fill_position_count);
         const bool post_fill_aggregate_ok=
            post_fill_inventory_ok &&
            post_fill_aggregate_risk<=aggregate_cap_money+aggregate_tolerance;

         if(!post_fill_aggregate_ok)
         {
            string close_reason;
            const bool closed=V28_ForceClosePosition(
               execution.position_ticket,InpSymbol,EA_MAGIC_NUMBER,
               InpMaxDeviationPoints,close_reason);
            bool residual_inventory_ok=false;
            double residual_risk=0.0;
            int residual_count=0;
            if(closed)
               residual_inventory_ok=V28_BuildOwnedInventory(
                  residual_risk,residual_count);

            if(closed)
            {
               if(!V29_AdvanceM5SetupAfterConsumption(m5_id,direction,
                     g_m5.signal_time,"POST_FILL_RISK_CLOSE",
                     "Filled position was emergency-closed after aggregate-risk verification"))
                  V28_BlockNewEntries("Post-fill aggregate-risk rejection could not be persisted");
            }
            else
            {
               g_setup_entry_status=V28_ENTRY_IN_PROGRESS;
               if(!V29_SaveM5TriggerSnapshot(g_m5,g_setup_entry_status,
                     g_entry_count,g_last_entry_signal_time,g_pending_entry_signal_time))
                  V28_BlockNewEntries("Post-fill aggregate-risk rejection could not be persisted");
            }
            if(!closed || !residual_inventory_ok ||
               residual_risk>aggregate_cap_money+aggregate_tolerance)
               V28_BlockNewEntries("Post-fill aggregate risk or emergency close remains uncertain");

            success=false;
            PrintFormat(
               "V29 POST-FILL AGGREGATE RISK CHECK FAILED | inventory_ok=%s | risk=%.2f | cap=%.2f | close_confirmed=%s | residual_ok=%s | residual_risk=%.2f | reason=%s",
               (post_fill_inventory_ok ? "true" : "false"),
               post_fill_aggregate_risk,aggregate_cap_money,
               (closed ? "true" : "false"),
               (residual_inventory_ok ? "true" : "false"),
               residual_risk,close_reason);
         }
         else
         {
         V28_PositionPlan plan;
         plan.position_identifier=(ulong)PositionGetInteger(POSITION_IDENTIFIER);
         plan.symbol=PositionGetString(POSITION_SYMBOL);
         plan.direction=(PositionGetInteger(POSITION_TYPE)==POSITION_TYPE_BUY ? 1 : -1);
         plan.initial_entry=PositionGetDouble(POSITION_PRICE_OPEN);
         plan.initial_sl=PositionGetDouble(POSITION_SL);
         plan.initial_tp=PositionGetDouble(POSITION_TP);
         plan.initial_volume=PositionGetDouble(POSITION_VOLUME);
         plan.initial_risk_distance=MathAbs(plan.initial_entry-plan.initial_sl);
         plan.tp_mode=(int)InpTakeProfitMode;
         plan.be_trigger_r=InpBreakEvenTriggerR;
         plan.trailing_enabled=InpEnableATRTrailing;
         plan.trailing_atr_multiple=InpTrailingATRMultiple;
         plan.revision=(long)TimeLocal();

         if(plan.position_identifier==0 || plan.initial_sl<=0.0 ||
            plan.initial_risk_distance<=0.0 ||
            !V28_SavePositionPlan(EA_MAGIC_NUMBER,plan))
         {
            V28_BlockNewEntries("Execution or account state uncertain");
            Print("V29 CRITICAL: position is protected, but its management plan could not be saved. New entries blocked.");
         }
         // Consume this exact M5 signal durably, then start a new M5 setup
         // identity so the persistence cursor never regresses within one ID.
         g_entry_count++;
         if(!V29_AdvanceM5SetupAfterConsumption(m5_id,direction,
               g_m5.signal_time,"M5_REARM",
               "M5 signal consumed after confirmed market fill"))
         {
            // The server fill is real; if its consumed-signal marker cannot
            // be persisted, fail closed rather than risk a duplicate entry.
            V28_BlockNewEntries("Execution or account state uncertain");
            Print("V29 CRITICAL: filled entry signal could not be durably consumed. New entries blocked.");
         }
         V29_LogTradingEvent(InpSymbol,m5_id,direction,
            PERIOD_M5,"ORDER_SEND","EXECUTED",execution.reason,
            StringFormat("position=%I64u | volume=%.2f | entries_on_setup=%d",
               execution.position_ticket,execution.filled_volume,g_entry_count));
         PrintFormat("V29 execution recorded | setup=%I64u | entry_count=%d | signal=%s | %s",
                     m5_id,g_entry_count,
                     TimeToString(g_last_entry_signal_time,TIME_DATE|TIME_MINUTES),
                     execution.reason);
         }
      }
      else
      {
         // A definite rejection consumes only this M5 signal; the same M30
         // setup remains eligible for a later, independent M5 confirmation.
         if(execution.block_new_entries)
         {
            g_setup_entry_status=V28_ENTRY_IN_PROGRESS;
            if(!V29_SaveM5TriggerSnapshot(g_m5,g_setup_entry_status,
                  g_entry_count,g_last_entry_signal_time,g_pending_entry_signal_time))
               V28_BlockNewEntries("Uncertain M5 execution state could not be persisted");
            V28_StoreActiveDirection();
            V28_BlockNewEntries("Execution or account state uncertain");
         }
         else
         {
            if(!V29_AdvanceM5SetupAfterConsumption(m5_id,direction,
                  g_m5.signal_time,"ORDER_SEND",
                  "Definite server rejection; M5 signal consumed"))
               V28_BlockNewEntries("Rejected M5 signal could not be durably consumed");
         }
         V29_LogTradingEvent(InpSymbol,m5_id,direction,
            PERIOD_M5,"ORDER_SEND",
            (execution.block_new_entries ? "UNCERTAIN" : "REJECTED"),
            execution.reason,
            StringFormat("retcode=%u | request_sent=%s",execution.retcode,
               (execution.request_sent ? "true" : "false")));
         Print("V29 execution failed/uncertain: "+execution.reason);
      }
      }
      }
   }

   if(!V28_ReleaseEntryLock())
   {
      // A failed release leaves only the expiring 120-second lease.
      // Do not create a permanent global entry block solely because cleanup
      // failed: order uncertainty is handled separately at execution time.
      Print("V29 WARNING: shared entry lock release failed; lease will expire automatically. No permanent block added by cleanup.");
   }
   return success;
}

//+------------------------------------------------------------------+
//| M5 signal processing                                             |
//+------------------------------------------------------------------+
bool V28_ProcessM5Bar(const MqlRates &bar,const double atr_m5)
{
   if(bar.time<=0)
      return false;

   const int direction=g_active_setup_direction;
   if(direction!=V28_SETUP_BUY && direction!=V28_SETUP_SELL)
      return false;

   if(g_m5.state==V28_M5_CANCELLED || g_m5.state==V28_M5_INACTIVE ||
      g_m5.m5_setup_id==0)
   {
      const datetime new_activation=bar.time;
      const ulong new_id=V29_CreateM5SetupId(new_activation,direction);
      if(new_id==0) return false;
      V28_ResetM5Trigger(g_m5,InpSymbol,new_id,direction,new_activation);
   }

   if(atr_m5<=0.0)
   {
      V29_LogTradingEvent(InpSymbol,g_m5.m5_setup_id,direction,
         PERIOD_M5,"M5_DATA","WAIT",
         "Aligned closed M5 ATR is unavailable",
         StringFormat("closed_bar=%s",TimeToString(bar.time,TIME_DATE|TIME_MINUTES)));
      return false;
   }

   const datetime activation=g_m5.activation_time;
   const datetime fresh_pivot_after=activation;

   const bool signal_confirmed=V28_ProcessM5Trigger(
      InpSymbol,g_m5.m5_setup_id,direction,activation,
      fresh_pivot_after,bar,
      InpM5PivotSize,InpStructureLookback,atr_m5,
      InpM5BreakBufferATR,
      InpM5MinSweepATR,InpM5MinWickRangeRatio,InpM5MinReclaimATR,
      (InpM5TriggerExpiryMode==V29_M5_EXPIRY_012_BARS ?
         InpM5TriggerExpiryBars_012 :
       (InpM5TriggerExpiryMode==V29_M5_EXPIRY_036_BARS ?
         InpM5TriggerExpiryBars_036 : InpM5TriggerExpiryBars_024)),
      g_m5);

   if(!V29_SaveM5TriggerSnapshot(g_m5,g_setup_entry_status,
         g_entry_count,g_last_entry_signal_time,
         g_pending_entry_signal_time))
   {
      V28_BlockNewEntries("Independent M5 trigger state could not be persisted");
      return false;
   }

   if(g_m5.reason!="")
   {
      const string trigger_status=(g_m5.state==V28_M5_SIGNAL_CONFIRMED ?
         "INFORMATION" : (g_m5.state==V28_M5_CANCELLED ? "EXPIRED" : "WAIT"));
      V29_LogTradingEvent(InpSymbol,g_m5.m5_setup_id,direction,
         PERIOD_M5,"M5_TRIGGER",trigger_status,g_m5.reason,
         StringFormat("bar=%s | signal=%s",
            TimeToString(bar.time,TIME_DATE|TIME_MINUTES),
            TimeToString(g_m5.signal_time,TIME_DATE|TIME_MINUTES)));
   }

   if(signal_confirmed)
   {
      PrintFormat("V29 independent M5 signal confirmed | m5_id=%I64u | direction=%s | time=%s | execution pipeline active",
         g_m5.m5_setup_id,(direction==V28_SETUP_BUY ? "BUY" : "SELL"),
         TimeToString(g_m5.signal_time,TIME_DATE|TIME_MINUTES));
   }
   return true;
}

//+------------------------------------------------------------------+
//| Position management                                              |
//+------------------------------------------------------------------+
void V28_ManageAllOwnedPositions()
{
   for(int i=PositionsTotal()-1;i>=0;i--)
   {
      const ulong ticket=PositionGetTicket(i);
      if(ticket==0)
      {
         V28_BlockNewEntries("Execution or account state uncertain");
         continue;
      }
      if((ulong)PositionGetInteger(POSITION_MAGIC)!=EA_MAGIC_NUMBER)
         continue;

      string reason;
      if(!V28_ManagePosition(ticket,EA_MAGIC_NUMBER,14,reason))
      {
         PrintFormat("V29 position management warning | ticket=%I64u | %s",
                     ticket,reason);
         V28_BlockNewEntries("Execution or account state uncertain");
      }
   }
}

//+------------------------------------------------------------------+
//| Expert lifecycle                                                 |
//+------------------------------------------------------------------+
int OnInit()
{
   if(InpSymbol=="" ||
      InpRiskPercent<0.01 || InpRiskPercent>20.0 ||
      InpAggregateRiskCapPercent<0.0 ||
      InpAggregateRiskCapPercent>100.0 ||
      InpMaxOpenPositions<1 ||
      InpMaxSpreadNormalPoints<=0.0 ||
      InpMaxSpreadNewsPoints<InpMaxSpreadNormalPoints ||
      InpMaxQuoteAgeSeconds<1 ||
      InpMaxMarginFraction<=0.0 ||
      InpMaxMarginFraction>1.0 ||
      InpMaxDeviationPoints<0 ||
      InpH4PivotLeft<1 || InpH4PivotRight<1 ||
      InpH1PivotSize<1 || InpM30PivotSize<1 || InpM5PivotSize<1 ||
      InpStructureLookback<60 ||
      (InpM30BOSBufferMode!=V29_BOS_BUFFER_010_ATR &&
       InpM30BOSBufferMode!=V29_BOS_BUFFER_020_ATR) ||
      InpM30BOSBufferATR_010<0.0 || InpM30BOSBufferATR_020<0.0 ||
      (InpH1CorrectionEndMethod!=1 && InpH1CorrectionEndMethod!=2) ||
      InpM30RetestExpiryBars<1 ||
      (InpM30RetestToleranceMode!=V29_RETEST_TOLERANCE_010_ATR &&
       InpM30RetestToleranceMode!=V29_RETEST_TOLERANCE_EXACT &&
       InpM30RetestToleranceMode!=V29_RETEST_TOLERANCE_020_ATR) ||
      InpM30RetestToleranceATR_EXACT<0.0 ||
      InpM30RetestToleranceATR_010<0.0 ||
      InpM30RetestToleranceATR_020<0.0 ||
      (InpM30RetestConfirmationMode!=1 &&
       InpM30RetestConfirmationMode!=2) ||
      InpM30PostWickExpiryBars<1 ||
      InpH1EndBufferATR<0.0 ||
      InpM30InvalidationBufferATR<0.0 ||
      InpM5BreakBufferATR<0.0 ||
      InpM5MinSweepATR<0.0 ||
      InpM5MinWickRangeRatio<0.0 || InpM5MinWickRangeRatio>1.0 ||
      InpM5MinReclaimATR<0.0 ||
      InpFVGMinimumGapATR<0.0 ||
      (InpUseOptionalFVG &&
       InpFVGTimeframe!=PERIOD_M5 &&
       InpFVGTimeframe!=PERIOD_M15 &&
       InpFVGTimeframe!=PERIOD_M30 &&
       InpFVGTimeframe!=PERIOD_H1 &&
       InpFVGTimeframe!=PERIOD_H4) ||
      (InpM5TriggerExpiryMode!=V29_M5_EXPIRY_024_BARS &&
       InpM5TriggerExpiryMode!=V29_M5_EXPIRY_012_BARS &&
       InpM5TriggerExpiryMode!=V29_M5_EXPIRY_036_BARS) ||
      InpM5TriggerExpiryBars_012<1 ||
      InpM5TriggerExpiryBars_024<1 ||
      InpM5TriggerExpiryBars_036<1 ||
      InpM5SL_ATR_Margin<0.0 ||
      InpNewsLeadMinutes<0 || InpNewsPostMinutes<0 ||
      InpLossPauseAfter<1 || InpHistoryLookbackDays<1 ||
      (InpTakeProfitMode!=V28_TP_1R &&
       InpTakeProfitMode!=V28_TP_1_5R &&
       InpTakeProfitMode!=V28_TP_2R &&
       InpTakeProfitMode!=V28_TP_STRUCTURAL) ||
      InpBreakEvenTriggerR<=0.0 || InpTrailingATRMultiple<0.0 ||
      (InpEnableATRTrailing && InpTrailingATRMultiple<=0.0))
   {
      Print("V29 INIT FAILED: one or more input parameters are invalid.");
      return INIT_PARAMETERS_INCORRECT;
   }

   if(!SymbolSelect(InpSymbol,true))
   {
      Print("V29 INIT FAILED: cannot select "+InpSymbol);
      return INIT_FAILED;
   }

   if(!V28_ReadAccountIdentity(g_account))
   {
      Print("V29 INIT FAILED: account identity unavailable.");
      return INIT_FAILED;
   }
   if(!g_account.hedging && InpMaxOpenPositions>1)
      Print("V29 ACCOUNT MODE NOTE: netting/exchange account; the same-symbol conflict guard effectively limits this EA to one live position.");

   string magic_reason;
   if(!V28_CheckMagicNumberAvailable(EA_MAGIC_NUMBER,magic_reason))
   {
      Print("V29 INIT FAILED: "+magic_reason);
      return INIT_FAILED;
   }
   g_magic_approved=true;

   if(!V28_InitEntryLock(EA_MAGIC_NUMBER))
   {
      Print("V29 INIT FAILED: shared entry lock unavailable.");
      return INIT_FAILED;
   }
   if(V28_IsGlobalEntryBlocked())
   {
      g_block_new_entries=true;
      Print("V29 SAFETY: persistent global entry block is active; existing positions will still be managed.");
   }

   V28_ResetH1Correction(g_h1,InpSymbol,V28_BIAS_NEUTRAL);
   V28_ResetM30Setup(g_m30,InpSymbol);
   V28_ResetM5Trigger(g_m5,InpSymbol,0,0,0);
   for(int side=0;side<2;side++)
   {
      V28_ResetM30Setup(g_m30_by_direction[side],InpSymbol);
      V28_ResetM5Trigger(g_m5_by_direction[side],InpSymbol,0,0,0);
      g_entry_status_by_direction[side]=V28_ENTRY_UNPROCESSED;
      g_restored_activation_by_direction[side]=0;
      g_last_entry_signal_time_by_direction[side]=0;
      g_entry_count_by_direction[side]=0;
      g_pending_entry_signal_time_by_direction[side]=0;
   }
   V28_RestoreM30Setup(V28_SETUP_BUY);
   V28_RestoreM30Setup(V28_SETUP_SELL);
   for(int side=0;side<2;side++)
   {
      const int direction=(side==0 ? V28_SETUP_BUY : V28_SETUP_SELL);
      const int m5_restore=V29_RestoreM5TriggerSnapshot(
         InpSymbol,direction,g_m5_by_direction[side],
         g_entry_status_by_direction[side],
         g_entry_count_by_direction[side],
         g_last_entry_signal_time_by_direction[side],
         g_pending_entry_signal_time_by_direction[side]);
      if(m5_restore<0)
         V28_BlockNewEntries("Independent M5 state is corrupt or incompatible");
      else if(m5_restore==1)
      {
         g_restored_activation_by_direction[side]=
            g_m5_by_direction[side].activation_time;
         PrintFormat("V29 M5 state restored | direction=%s | m5_id=%I64u | state=%d",
            (direction==V28_SETUP_BUY ? "BUY" : "SELL"),
            g_m5_by_direction[side].m5_setup_id,
            (int)g_m5_by_direction[side].state);
         if(!V29_RepairRejectedM5Snapshot(direction))
            V28_BlockNewEntries("Legacy M5 rejected-state recovery failed");
      }
      else
      {
         const datetime activation=TimeCurrent();
         const ulong m5_id=V29_CreateM5SetupId(activation,direction);
         V28_ResetM5Trigger(g_m5_by_direction[side],InpSymbol,
                            m5_id,direction,activation);
         // A missing M5 snapshot starts with clean M5 execution state.
         // Never inherit legacy entry status or counters from M30 context.
         g_entry_status_by_direction[side]=V28_ENTRY_UNPROCESSED;
         g_entry_count_by_direction[side]=0;
         g_last_entry_signal_time_by_direction[side]=0;
         g_pending_entry_signal_time_by_direction[side]=0;
         g_restored_activation_by_direction[side]=activation;
         if(!V29_SaveM5TriggerSnapshot(g_m5_by_direction[side],
               g_entry_status_by_direction[side],
               g_entry_count_by_direction[side],
               g_last_entry_signal_time_by_direction[side],
               g_pending_entry_signal_time_by_direction[side]))
            V28_BlockNewEntries("Initial independent M5 state could not be saved");
      }
   }

   // M5 BUY/SELL snapshots must be restored before execution-intent
   // reconciliation. The M5 snapshot is the authority for pending signals.
   V29_ReconcileAllPendingIntents();
   if(g_v29_reconciliation_resolved && !g_v29_unresolved_intent &&
      !g_v29_reconciliation_deferred && !g_v29_persistence_corrupt &&
      V28_ClearGlobalEntryBlockAfterReconciliation())
      g_block_new_entries=false;

   V28_ActivateDirection(V28_SETUP_BUY);

   g_last_h1_closed_bar=V29_LoadBarCursor(InpSymbol,PERIOD_H1,0);
   for(int side=0;side<2;side++)
   {
      const int direction=(side==0 ? V28_SETUP_BUY : V28_SETUP_SELL);
      g_last_m30_closed_bar[side]=V29_LoadBarCursor(InpSymbol,PERIOD_M30,direction);
      g_last_m5_closed_bar[side]=V29_LoadBarCursor(InpSymbol,PERIOD_M5,direction);
   }

   if(g_v29_persistence_corrupt)
      V28_BlockNewEntries(g_v29_persistence_reason);

   if(!V28_SafetySweepUnprotectedPositions(EA_MAGIC_NUMBER,
                                           InpMaxDeviationPoints))
      V28_BlockNewEntries("Execution or account state uncertain");

   EventSetTimer(1);
   PrintFormat("V29 initialized | account=%I64d | server=%s | demo_only=%s | entries_enabled=%s | magic=%I64u",
      g_account.login,g_account.server,
      (AccountInfoInteger(ACCOUNT_TRADE_MODE)==ACCOUNT_TRADE_MODE_DEMO ? "YES" : "NO"),
      (InpEnableNewEntries ? "YES" : "NO"),EA_MAGIC_NUMBER);
   PrintFormat("V29 RISK CONFIG | per_trade=%.2f%% | aggregate_cap=%.2f%% | aggregate_mode=%s | max_positions=%d | compounding=ACCOUNT_EQUITY",
      InpRiskPercent,V29_GetEffectiveAggregateRiskCapPercent(),
      (InpAggregateRiskCapPercent<=0.0 ? "AUTO" : "MANUAL"),
      InpMaxOpenPositions);
   Print("V29 integrated build loaded. Compilation and demo validation are still required.");
   return INIT_SUCCEEDED;
}

void OnDeinit(const int reason)
{
   EventKillTimer();
   if(g_v28_lock_owned)
      V28_ReleaseEntryLock();
}

void OnTick()
{
   if(_Symbol!=InpSymbol)
      return;

   if(g_v29_persistence_corrupt && !g_block_new_entries)
      V28_BlockNewEntries(g_v29_persistence_reason);

   // H1 is informational only. A failure in its cursor/history must not
   // prevent the independent M5 engine from processing closed candles.
   const datetime latest_h1=iTime(InpSymbol,PERIOD_H1,1);
   if(g_last_h1_closed_bar<=0 && latest_h1>0)
   {
      if(V29_SaveBarCursor(InpSymbol,PERIOD_H1,0,latest_h1))
         g_last_h1_closed_bar=latest_h1;
      else
         Print("V29 H1 context cursor unavailable; M5 processing continues independently.");
   }
   int h1_processed=0;
   while(g_last_h1_closed_bar>0 && latest_h1>g_last_h1_closed_bar &&
         h1_processed<4)
   {
      MqlRates h1bar;
      if(!V29_GetNextClosedBarAfter(InpSymbol,PERIOD_H1,
                                    g_last_h1_closed_bar,latest_h1,h1bar))
         break;
      g_v29_analysis_cutoff=h1bar.time+PeriodSeconds(PERIOD_H1);
      MqlRates h1_history[];
      double atr_h1=0.0;
      if(!V28_LoadRates(InpSymbol,PERIOD_H1,InpStructureLookback,h1_history) ||
         !V28_GetClosedATR(InpSymbol,PERIOD_H1,14,atr_h1) ||
         !V28_ProcessH1Bar(h1bar,atr_h1))
      {
         g_v29_analysis_cutoff=0;
         break;
      }
      g_v29_analysis_cutoff=0;
      if(!V29_SaveBarCursor(InpSymbol,PERIOD_H1,0,h1bar.time))
      {
         Print("V29 H1 context cursor could not be saved; M5 processing continues.");
         break;
      }
      g_last_h1_closed_bar=h1bar.time;
      h1_processed++;
   }

   // Autonomous M5 closed-bar stream. It has its own cursor, state and
   // persistence; no M30 setup, M30 cursor or H1 result is a prerequisite.
   const datetime latest_m5=iTime(InpSymbol,PERIOD_M5,1);
   for(int side=0;side<2;side++)
   {
      const int direction=(side==0 ? V28_SETUP_BUY : V28_SETUP_SELL);
      V28_ActivateDirection(direction);

      if(g_last_m5_closed_bar[side]<=0 && latest_m5>0)
      {
         if(V29_SaveBarCursor(InpSymbol,PERIOD_M5,direction,latest_m5))
            g_last_m5_closed_bar[side]=latest_m5;
         else
         {
            V28_BlockNewEntries("Independent M5 initial cursor could not be persisted");
            continue;
         }
      }

      int m5_processed=0;
      while(latest_m5>g_last_m5_closed_bar[side] && m5_processed<24)
      {
         MqlRates m5bar;
         if(!V29_GetNextClosedBarAfter(InpSymbol,PERIOD_M5,
               g_last_m5_closed_bar[side],latest_m5,m5bar))
            break;

         g_v29_analysis_cutoff=m5bar.time+PeriodSeconds(PERIOD_M5);
         MqlRates m5_history[];
         double atr_m5=0.0;
         if(!V28_LoadRates(InpSymbol,PERIOD_M5,InpStructureLookback,m5_history))
         {
            V29_LogTradingEvent(InpSymbol,g_m5.m5_setup_id,direction,
               PERIOD_M5,"M5_DATA","WAIT",
               "Closed M5 OHLC history is unavailable or not synchronized",
               StringFormat("bar=%s | lookback=%d | cursor unchanged",
                  TimeToString(m5bar.time,TIME_DATE|TIME_MINUTES),
                  InpStructureLookback));
            g_v29_analysis_cutoff=0;
            break;
         }
         if(!V28_GetClosedATR(InpSymbol,PERIOD_M5,14,atr_m5) ||
            atr_m5<=0.0)
         {
            V29_LogTradingEvent(InpSymbol,g_m5.m5_setup_id,direction,
               PERIOD_M5,"M5_DATA","WAIT",
               "Closed M5 ATR(14) is unavailable or invalid",
               StringFormat("bar=%s | ATR=%.8f | cursor unchanged",
                  TimeToString(m5bar.time,TIME_DATE|TIME_MINUTES),atr_m5));
            g_v29_analysis_cutoff=0;
            break;
         }
         if(!V28_ProcessM5Bar(m5bar,atr_m5))
         {
            V29_LogTradingEvent(InpSymbol,g_m5.m5_setup_id,direction,
               PERIOD_M5,"M5_PROCESS","BLOCKED",
               (g_m5.reason!="" ? g_m5.reason :
                "M5 closed-bar processing failed before cursor advancement"),
               StringFormat("bar=%s | state=%d | cursor unchanged",
                  TimeToString(m5bar.time,TIME_DATE|TIME_MINUTES),
                  (int)g_m5.state));
            g_v29_analysis_cutoff=0;
            break;
         }
         g_v29_analysis_cutoff=0;

         if(!V29_SaveBarCursor(InpSymbol,PERIOD_M5,direction,m5bar.time))
         {
            V28_BlockNewEntries("Independent M5 bar cursor could not be persisted");
            break;
         }
         g_last_m5_closed_bar[side]=m5bar.time;
         m5_processed++;
      }
      // Retry a still-fresh confirmed M5 signal on every tick. Temporary
      // spread/news/quote conditions must not require another M5 bar to retry.
      if(g_m5.state==V28_M5_SIGNAL_CONFIRMED)
      {
         double execution_atr_m5=0.0;
         if(V28_GetClosedATR(InpSymbol,PERIOD_M5,14,execution_atr_m5) &&
            execution_atr_m5>0.0)
            V28_ExecuteConfirmedSignal(execution_atr_m5);
      }
      V28_StoreActiveDirection();
   }

   // M30 remains a separate informational stream. It cannot gate M5.
   for(int side=0;side<2;side++)
   {
      const int direction=(side==0 ? V28_SETUP_BUY : V28_SETUP_SELL);
      V28_ActivateDirection(direction);
      const datetime latest_m30=iTime(InpSymbol,PERIOD_M30,1);
      if(g_last_m30_closed_bar[side]<=0 && latest_m30>0)
      {
         if(V29_SaveBarCursor(InpSymbol,PERIOD_M30,direction,latest_m30))
            g_last_m30_closed_bar[side]=latest_m30;
         else
         {
            Print("V29 M30 context cursor unavailable; independent M5 engine continues.");
            continue;
         }
      }

      int m30_processed=0;
      while(latest_m30>g_last_m30_closed_bar[side] && m30_processed<8)
      {
         MqlRates m30bar;
         if(!V29_GetNextClosedBarAfter(InpSymbol,PERIOD_M30,
               g_last_m30_closed_bar[side],latest_m30,m30bar))
            break;
         g_v29_analysis_cutoff=m30bar.time+PeriodSeconds(PERIOD_M30);
         MqlRates m30_history[];
         double atr_m30=0.0;
         if(!V28_LoadRates(InpSymbol,PERIOD_M30,InpStructureLookback,m30_history) ||
            !V28_GetClosedATR(InpSymbol,PERIOD_M30,14,atr_m30) ||
            !V28_ProcessM30Bar(m30bar,atr_m30))
         {
            g_v29_analysis_cutoff=0;
            break;
         }
         g_v29_analysis_cutoff=0;
         if(!V29_SaveBarCursor(InpSymbol,PERIOD_M30,direction,m30bar.time))
         {
            Print("V29 M30 context cursor could not be saved; M5 remains independent.");
            break;
         }
         g_last_m30_closed_bar[side]=m30bar.time;
         m30_processed++;
      }

      g_v29_analysis_cutoff=0;
      V28_CheckIntrabarRetest();
      V28_StoreActiveDirection();
   }

   g_v29_analysis_cutoff=0;
   GlobalVariablesFlush();

   if(!V28_SafetySweepUnprotectedPositions(EA_MAGIC_NUMBER,
                                            InpMaxDeviationPoints))
      V28_BlockNewEntries("Execution or account state uncertain");

   V28_ManageAllOwnedPositions();
   if(g_v29_persistence_corrupt && !g_block_new_entries)
      V28_BlockNewEntries(g_v29_persistence_reason);
}

void OnTimer()
{
   if(!V28_SafetySweepUnprotectedPositions(EA_MAGIC_NUMBER,
                                            InpMaxDeviationPoints))
      V28_BlockNewEntries("Execution or account state uncertain");
   V28_ManageAllOwnedPositions();
   if(g_v29_persistence_corrupt && !g_block_new_entries)
      V28_BlockNewEntries(g_v29_persistence_reason);
}

void OnTradeTransaction(const MqlTradeTransaction &trans,
                        const MqlTradeRequest &request,
                        const MqlTradeResult &result)
{
   // Rebuild actual account state after every server-side trade event.
   double risk=0.0;
   int count=0;
   if(!V28_BuildOwnedInventory(risk,count))
      V28_BlockNewEntries("Execution or account state uncertain");
}
//+------------------------------------------------------------------+
