//+------------------------------------------------------------------+
//| EA_AccountCoordination.mqh                                       |
//| v28 infrastructure module: terminal-wide entry lock + setup state|
//| No order submission is performed by this module.                 |
//+------------------------------------------------------------------+
#ifndef V28_EA_ACCOUNT_COORDINATION_MQH
#define V28_EA_ACCOUNT_COORDINATION_MQH

#define V28_COORDINATION_VERSION 1

enum V28_SetupDirection
{
   V28_SETUP_NONE = 0,
   V28_SETUP_BUY  = 1,
   V28_SETUP_SELL = -1
};

enum V28_SetupState
{
   V28_STATE_EMPTY = 0,
   V28_STATE_WAITING_RETEST = 1,
   V28_STATE_WAITING_M5 = 2,
   V28_STATE_SIGNAL_CONFIRMED = 3,
   V28_STATE_CANCELLED = 4,
   V28_STATE_EXPIRED = 5
};

enum V28_EntryStatus
{
   V28_ENTRY_UNPROCESSED = 0,
   V28_ENTRY_IN_PROGRESS = 1,
   V28_ENTRY_EXECUTED = 2,
   V28_ENTRY_REJECTED = 3,
   V28_ENTRY_CANCELLED = 4,
   V28_ENTRY_EXPIRED = 5
};

struct V28_PersistedSetup
{
   string             symbol;
   ulong              setup_id;
   int                direction;
   datetime           created_at;
   datetime           first_retest_at;
   datetime           expires_at;
   double             protected_level;
   int                state;
   int                entry_status;
   long               revision;
};

// The lock is a terminal Global Variable. It coordinates EA instances
// running inside THIS MetaTrader terminal only. It does not coordinate
// separate terminals or separate VPS machines.
string g_v28_lock_key = "";
double g_v28_lock_lease_value = 0.0;
bool   g_v28_lock_owned = false;

//+------------------------------------------------------------------+
//| Build a compact, stable hash for a symbol name.                  |
//+------------------------------------------------------------------+
uint V28_SymbolHash(const string symbol)
{
   uint hash = 2166136261;
   for(int i = 0; i < StringLen(symbol); i++)
   {
      hash ^= (uint)StringGetCharacter(symbol, i);
      hash *= 16777619;
   }
   return hash;
}

//+------------------------------------------------------------------+
//| Create namespaced terminal Global Variable keys.                 |
//+------------------------------------------------------------------+
string V28_SetupKey(const string symbol, const string field)
{
   const long login = AccountInfoInteger(ACCOUNT_LOGIN);
   return StringFormat("V28.%I64d.%u.%s",
                       login,
                       V28_SymbolHash(symbol),
                       field);
}

//+------------------------------------------------------------------+
//| Initialize the terminal-wide lock.                               |
//+------------------------------------------------------------------+
bool V28_InitEntryLock(const ulong magic_number)
{
   const long login = AccountInfoInteger(ACCOUNT_LOGIN);
   if(login <= 0 || magic_number == 0)
      return false;

   g_v28_lock_key = StringFormat("V28.LOCK.%I64d.%I64u",
                                 login, magic_number);

   if(!GlobalVariableCheck(g_v28_lock_key))
   {
      ResetLastError();
      if(GlobalVariableSet(g_v28_lock_key, 0.0) == 0)
      {
         PrintFormat("V28 LOCK INIT FAILED | error=%d", GetLastError());
         return false;
      }
      GlobalVariableFlush();
   }

   g_v28_lock_owned = false;
   g_v28_lock_lease_value = 0.0;
   return true;
}

//+------------------------------------------------------------------+
//| Atomically acquire the lock or reclaim an expired lease.         |
//| Returns false on any uncertain state: caller must block entries. |
//+------------------------------------------------------------------+
bool V28_TryAcquireEntryLock(const int lease_seconds)
{
   if(g_v28_lock_key == "" || lease_seconds < 5 ||
      !GlobalVariableCheck(g_v28_lock_key))
      return false;

   if(g_v28_lock_owned)
      return false;

   const double now_value = (double)TimeLocal();
   const double current = GlobalVariableGet(g_v28_lock_key);

   if(current > now_value)
      return false;

   // Fractional nonce prevents a stale owner from accidentally
   // releasing a later lease acquired in the same second.
   const double nonce =
      (double)(GetMicrosecondCount() % 999983) / 1000000.0;
   const double new_lease =
      now_value + (double)lease_seconds + nonce;

   ResetLastError();
   if(!GlobalVariableSetOnCondition(g_v28_lock_key,
                                    new_lease,
                                    current))
   {
      return false;
   }

   g_v28_lock_lease_value = new_lease;
   g_v28_lock_owned = true;
   GlobalVariableFlush();
   return true;
}

//+------------------------------------------------------------------+
//| Release only the exact lease acquired by this instance.          |
//+------------------------------------------------------------------+
bool V28_ReleaseEntryLock()
{
   if(!g_v28_lock_owned || g_v28_lock_key == "")
      return false;

   ResetLastError();
   const bool released =
      GlobalVariableSetOnCondition(g_v28_lock_key,
                                   0.0,
                                   g_v28_lock_lease_value);

   if(released)
      GlobalVariableFlush();

   g_v28_lock_owned = false;
   g_v28_lock_lease_value = 0.0;
   return released;
}

//+------------------------------------------------------------------+
//| Save one active M30 setup per symbol.                            |
//| The revision marker is written last; incomplete records fail load|
//+------------------------------------------------------------------+
bool V28_SaveSetup(const V28_PersistedSetup &setup)
{
   if(setup.symbol == "" || setup.setup_id == 0 ||
      (setup.direction != V28_SETUP_BUY &&
       setup.direction != V28_SETUP_SELL) ||
      setup.created_at <= 0 || setup.expires_at <= 0 ||
      setup.protected_level <= 0.0)
      return false;

   const string base = V28_SetupKey(setup.symbol, "S");
   const long next_revision = (long)TimeLocal();

   if(GlobalVariableSet(base + ".id", (double)setup.setup_id) == 0)
      return false;
   if(GlobalVariableSet(base + ".dir", (double)setup.direction) == 0)
      return false;
   if(GlobalVariableSet(base + ".created", (double)setup.created_at) == 0)
      return false;
   if(GlobalVariableSet(base + ".retest", (double)setup.first_retest_at) == 0)
      return false;
   if(GlobalVariableSet(base + ".expires", (double)setup.expires_at) == 0)
      return false;
   if(GlobalVariableSet(base + ".level", setup.protected_level) == 0)
      return false;
   if(GlobalVariableSet(base + ".state", (double)setup.state) == 0)
      return false;
   if(GlobalVariableSet(base + ".entry", (double)setup.entry_status) == 0)
      return false;

   // Commit marker written last.
   if(GlobalVariableSet(base + ".rev", (double)next_revision) == 0)
      return false;

   GlobalVariableFlush();
   return true;
}

//+------------------------------------------------------------------+
//| Load and validate a saved setup.                                 |
//| Missing/corrupt data returns false; caller must block new entry. |
//+------------------------------------------------------------------+
bool V28_LoadSetup(const string symbol, V28_PersistedSetup &setup)
{
   if(symbol == "")
      return false;

   const string base = V28_SetupKey(symbol, "S");
   const string required_keys[9] =
   {
      base + ".id", base + ".dir", base + ".created",
      base + ".retest", base + ".expires", base + ".level",
      base + ".state", base + ".entry", base + ".rev"
   };

   for(int i = 0; i < ArraySize(required_keys); i++)
   {
      if(!GlobalVariableCheck(required_keys[i]))
         return false;
   }

   setup.symbol = symbol;
   setup.setup_id = (ulong)GlobalVariableGet(base + ".id");
   setup.direction = (int)GlobalVariableGet(base + ".dir");
   setup.created_at = (datetime)GlobalVariableGet(base + ".created");
   setup.first_retest_at = (datetime)GlobalVariableGet(base + ".retest");
   setup.expires_at = (datetime)GlobalVariableGet(base + ".expires");
   setup.protected_level = GlobalVariableGet(base + ".level");
   setup.state = (int)GlobalVariableGet(base + ".state");
   setup.entry_status = (int)GlobalVariableGet(base + ".entry");
   setup.revision = (long)GlobalVariableGet(base + ".rev");

   if(setup.setup_id == 0 || setup.revision <= 0 ||
      (setup.direction != V28_SETUP_BUY &&
       setup.direction != V28_SETUP_SELL) ||
      setup.created_at <= 0 || setup.expires_at <= setup.created_at ||
      setup.protected_level <= 0.0 ||
      setup.state < V28_STATE_EMPTY || setup.state > V28_STATE_EXPIRED ||
      setup.entry_status < V28_ENTRY_UNPROCESSED ||
      setup.entry_status > V28_ENTRY_EXPIRED)
      return false;

   return true;
}

//+------------------------------------------------------------------+
//| Mark a persisted setup's entry status without erasing its ID.    |
//+------------------------------------------------------------------+
bool V28_UpdateSetupEntryStatus(const string symbol,
                                const int new_status)
{
   if(new_status < V28_ENTRY_UNPROCESSED ||
      new_status > V28_ENTRY_EXPIRED)
      return false;

   const string base = V28_SetupKey(symbol, "S");
   if(!GlobalVariableCheck(base + ".rev") ||
      !GlobalVariableCheck(base + ".id"))
      return false;

   if(GlobalVariableSet(base + ".entry", (double)new_status) == 0)
      return false;

   GlobalVariableSet(base + ".rev", (double)TimeLocal());
   GlobalVariableFlush();
   return true;
}

#endif // V28_EA_ACCOUNT_COORDINATION_MQH
