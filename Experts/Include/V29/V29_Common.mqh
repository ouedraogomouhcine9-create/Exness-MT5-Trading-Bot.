//+------------------------------------------------------------------+
//| V29_Common.mqh                                                  |
//| Consolidation V29-1 — logique existante conservée.              |
//+------------------------------------------------------------------+
#ifndef V29_COMMON_MQH
#define V29_COMMON_MQH

enum V28_SetupDirection { V28_SETUP_NONE=0, V28_SETUP_BUY=1, V28_SETUP_SELL=-1 };
enum V28_EntryStatus
{
   V28_ENTRY_UNPROCESSED=0, V28_ENTRY_IN_PROGRESS=1,
   V28_ENTRY_EXECUTED=2, V28_ENTRY_REJECTED=3,
   V28_ENTRY_CANCELLED=4, V28_ENTRY_EXPIRED=5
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

string V29_CursorStateFile(const string symbol,
                           const ENUM_TIMEFRAMES timeframe,
                           const int direction)
{
   return V29_StateFileName("CURSOR",symbol,
      StringFormat("%d_%d",(int)timeframe,direction));
}

bool V28_InitEntryLock(const ulong magic_number)
{
   const long login=AccountInfoInteger(ACCOUNT_LOGIN);
   if(login<=0 || magic_number==0) return false;

   g_v28_lock_key=StringFormat("V29.LOCK.%I64d.%I64u",login,magic_number);
   if(InpSymbol=="") return false;
   g_v28_entry_block_key=StringFormat("V29.BLOCK.%I64d.%u.%I64u",login,V28_SymbolHash(InpSymbol),magic_number);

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

// A persistent per-symbol circuit breaker. It is shared only by V29
// instances trading the same symbol, account and Magic Number. Other symbols
// keep independent entry gates; account-wide risk limits remain separate.
bool V29_AcquireBlockStateLock(double &lease_value)
{
   // This state lock is isolated by account, server, symbol and Magic.
   const string lock_key=StringFormat("V29.BLOCK.LOCK.%I64d.%u.%u.%u",
      AccountInfoInteger(ACCOUNT_LOGIN),
      V28_SymbolHash(AccountInfoString(ACCOUNT_SERVER)),
      V28_SymbolHash(InpSymbol),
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
   // State-file critical section is short; do not leave a 15-second
   // contention window for ordinary block/clear bookkeeping.
   lease_value=now+3.0;
   return GlobalVariableSetOnCondition(lock_key,lease_value,current);
}

void V29_ReleaseBlockStateLock(const double lease_value)
{
   // This state lock is isolated by account, server, symbol and Magic.
   const string lock_key=StringFormat("V29.BLOCK.LOCK.%I64d.%u.%u.%u",
      AccountInfoInteger(ACCOUNT_LOGIN),
      V28_SymbolHash(AccountInfoString(ACCOUNT_SERVER)),
      V28_SymbolHash(InpSymbol),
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
   const string reason_guard=StringFormat("V29.BLOCK.BAD.%I64d.%u.%I64u",
      AccountInfoInteger(ACCOUNT_LOGIN),V28_SymbolHash(InpSymbol),EA_MAGIC_NUMBER);
   if(!V29_AcquireBlockStateLock(block_lock_lease))
   {
      // The requested safety block remains active, but lock contention is
      // only a deferred persistence task, not a persistence-corruption event.
      // Guard value 2 is retried by V28_IsGlobalEntryBlocked.
      GlobalVariableSet(reason_guard,2.0);
      GlobalVariableSet(g_v28_entry_block_key,
                        (double)MathMax(1,(int)TimeLocal()));
      GlobalVariablesFlush();
      Print("V29 WARNING: symbol block-state lock busy; block persistence deferred for automatic retry.");
      return false;
   }

   const string reason_file=V29_StateFileName("BLOCK",InpSymbol,"GLOBAL");
   const string reason_body=StringFormat("%I64d|%s",
      (long)TimeCurrent(),reason);
   if(!V29_WriteAtomicRecord(reason_file,reason_body))
   {
      GlobalVariableSet(reason_guard,1.0);
      GlobalVariableSet(g_v28_entry_block_key,
                        (double)MathMax(1,(int)TimeLocal()));
      GlobalVariablesFlush();
      V29_ReleaseBlockStateLock(block_lock_lease);
      Print("V29 WARNING: symbol block reason could not be saved to durable diagnostics.");
      Print("V29 SYMBOL ENTRY BLOCK SET: "+reason);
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
   Print("V29 SYMBOL ENTRY BLOCK SET: "+reason);
   return true;
}

bool V28_IsGlobalEntryBlocked()
{
   if(g_v28_entry_block_key=="")
      return true;
   const string reason_guard=StringFormat("V29.BLOCK.BAD.%I64d.%u.%I64u",
      AccountInfoInteger(ACCOUNT_LOGIN),V28_SymbolHash(InpSymbol),EA_MAGIC_NUMBER);
   if(GlobalVariableCheck(reason_guard) && GlobalVariableGet(reason_guard)>0.0)
   {
      const double guard_state=GlobalVariableGet(reason_guard);
      double recovery_lock=0.0;
      if(V29_AcquireBlockStateLock(recovery_lock))
      {
         const string recovery_file=V29_StateFileName("BLOCK",InpSymbol,"GLOBAL");
         const string recovery_reason=(guard_state==2.0 ?
            "Execution or account state uncertain: deferred block persistence after brief lock contention" :
            "BLOCK_REASON_PERSISTENCE_FAILURE_REQUIRES_MANUAL_RECONCILIATION");
         const string recovery_body=StringFormat("%I64d|%s",
            (long)TimeCurrent(),recovery_reason);
         if(V29_WriteAtomicRecord(recovery_file,recovery_body))
         {
            GlobalVariableSet(reason_guard,0.0);
            GlobalVariableSet(g_v28_entry_block_key,1.0);
            GlobalVariablesFlush();
         }
         else if(guard_state==2.0)
         {
            // Failed durable write is now a real persistence failure.
            GlobalVariableSet(reason_guard,1.0);
            GlobalVariablesFlush();
         }
         V29_ReleaseBlockStateLock(recovery_lock);
      }
      return true;
   }

   // The durable reason record is authoritative if the cached terminal flag
   // is stale, expired, or left behind by an interrupted clear operation.
   const string reason_file=V29_StateFileName("BLOCK",InpSymbol,"GLOBAL");
   string body;
   const int record_status=V29_ReadAtomicRecord(reason_file,body);
   if(record_status==1)
   {
      const int separator=StringFind(body,"|");
      if(separator<0)
      {
         g_v29_persistence_corrupt=true;
         g_v29_persistence_reason="Durable symbol entry-block record is malformed";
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
         g_v29_persistence_reason="Durable symbol entry-block record is corrupt";
      return true;
   }
   if(GlobalVariableCheck(g_v28_entry_block_key))
      return (GlobalVariableGet(g_v28_entry_block_key)>0.0);
   return true; // Missing gate state is not safe.
}

bool V28_ClearGlobalEntryBlockAfterReconciliation()
{
   const string reason_guard=StringFormat("V29.BLOCK.BAD.%I64d.%u.%I64u",
      AccountInfoInteger(ACCOUNT_LOGIN),V28_SymbolHash(InpSymbol),EA_MAGIC_NUMBER);
   if(g_v29_persistence_corrupt || !g_v29_reconciliation_resolved ||
      g_v29_unresolved_intent || g_v29_reconciliation_deferred ||
      g_v28_entry_block_key=="")
      return false;

   double block_lock_lease=0.0;
   if(!V29_AcquireBlockStateLock(block_lock_lease))
      return false;
   if(GlobalVariableCheck(reason_guard) && GlobalVariableGet(reason_guard)>0.0)
   {
      V29_ReleaseBlockStateLock(block_lock_lease);
      return false;
   }

   const string reason_file=V29_StateFileName("BLOCK",InpSymbol,"GLOBAL");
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
   // The reason is not the authority for clearing the gate. A clean,
   // complete BUY+SELL reconciliation is. Keep the reason filter only to
   // prevent unrelated administrative/manual blocks from being cleared.
   const bool recoverable_execution_block=
      StringFind(reason,"Execution or account state uncertain")>=0 ||
      StringFind(reason,"Uncertain M5 execution state")>=0 ||
      StringFind(reason,"unresolved IN_PROGRESS")>=0 ||
      StringFind(reason,"Another instance has an unresolved")>=0 ||
      StringFind(reason,"BLOCK_REASON_PERSISTENCE_FAILURE_REQUIRES_MANUAL_RECONCILIATION")>=0;
   if(!recoverable_execution_block)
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
   Print("V29: this symbol execution-uncertainty block was cleared after successful server reconciliation.");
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
   decision.allow_new_entry=true;
   decision.high_impact_event_count=0;
   decision.risk_multiplier=0.50;
   decision.next_event_time=0;
   decision.next_event_name="";
   decision.next_event_currency="";
   decision.next_event_importance=-1;
   decision.reason="DANGER WARNING: calendar unavailable; entry remains allowed with reduced risk";

   if(lead_minutes<0 || post_minutes<0)
   {
      decision.allow_new_entry=true;
      decision.risk_multiplier=0.50;
      decision.mode=V28_NEWS_DANGER;
      decision.reason="DANGER WARNING: invalid news-window configuration; entry remains allowed with reduced risk";
      Print("V29 "+decision.reason);
      return true;
   }

   const datetime now=TimeTradeServer();
   if(now<=0)
   {
      decision.mode=V28_NEWS_DANGER;
      decision.allow_new_entry=true;
      decision.risk_multiplier=0.50;
      decision.reason="DANGER WARNING: trade-server time unavailable; entry remains allowed with reduced risk";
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
      decision.allow_new_entry=true;
      decision.risk_multiplier=0.50;
      decision.reason=StringFormat(
         "DANGER WARNING: EUR calendar unavailable (error %d); entry remains allowed with reduced risk",GetLastError());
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
      decision.allow_new_entry=true;
      decision.risk_multiplier=0.50;
      decision.reason=StringFormat(
         "DANGER WARNING: USD calendar unavailable (error %d); entry remains allowed with reduced risk",GetLastError());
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
            decision.allow_new_entry=true;
            decision.risk_multiplier=0.50;
            decision.reason="DANGER WARNING: calendar event timestamp unavailable; entry remains allowed with reduced risk";
            Print("V29 "+decision.reason);
            continue;
         }

         MqlCalendarEvent event;
         if(!CalendarEventById(event_id,event))
         {
            decision.calendar_reliable=false;
            decision.mode=V28_NEWS_DANGER;
            decision.allow_new_entry=true;
            decision.risk_multiplier=0.50;
            decision.reason="DANGER WARNING: calendar event details unavailable; entry remains allowed with reduced risk";
            Print("V29 "+decision.reason);
            return true;
         }

         // News classifications are advisory: they adjust vigilance and sizing,
         // but never veto a structurally valid M5 entry. Missing event timing
         // is treated as DANGER with reduced sizing, not as an entry prohibition.
         if(event.importance==CALENDAR_IMPORTANCE_LOW)
            continue;

         if(event.time_mode!=CALENDAR_TIMEMODE_DATETIME)
         {
            decision.calendar_reliable=false;
            decision.mode=V28_NEWS_DANGER;
            decision.allow_new_entry=true;
            decision.risk_multiplier=0.50;
            decision.reason="DANGER WARNING: EUR/USD event has no exact scheduled time; entry remains allowed with reduced risk";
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
            decision.allow_new_entry=true;
            decision.risk_multiplier=0.50;
            decision.reason="DANGER WARNING: unknown event-importance value; entry remains allowed with reduced risk";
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
               decision.risk_multiplier=0.75;
               decision.reason="ALERT WARNING: high-impact EUR/USD event; entry allowed with reduced risk";
            }
         }
         else if(event.importance==CALENDAR_IMPORTANCE_MODERATE)
         {
            decision.mode=V28_NEWS_DANGER;
            decision.allow_new_entry=true;
            decision.risk_multiplier=0.50;
            decision.reason="DANGER WARNING: medium-impact EUR/USD event; entry allowed with reduced risk";
         }
      }
   }

   // ALERT uses 75% of the normal sizing reference. DANGER uses 50%.
   // Multiple high-impact events escalate ALERT to DANGER sizing. Calendar
   // uncertainty also remains tradable but uses DANGER sizing.
   if(decision.mode==V28_NEWS_MODE_NEWS &&
      decision.high_impact_event_count>1)
   {
      decision.mode=V28_NEWS_DANGER;
      decision.risk_multiplier=0.50;
      decision.reason="DANGER WARNING: multiple high-impact EUR/USD events; entry allowed with reduced risk";
   }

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

   reason=StringFormat(
      "SPREAD WARNING: %.1f points exceeds advisory %.1f-point reference; "
      "recheck quote, slippage, margin, SL distance and actual R:R",
      spread_points,spread_ceiling);
   static string last_spread_warning="";
   if(reason!=last_spread_warning)
   {
      Print("V29 "+reason);
      last_spread_warning=reason;
   }
   return true;
}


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

#endif // V29_COMMON_MQH
