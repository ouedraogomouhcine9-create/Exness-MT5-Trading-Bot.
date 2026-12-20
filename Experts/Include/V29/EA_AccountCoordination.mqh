//| EA_AccountCoordination.mqh                                       |
//| v28 infrastructure: terminal-wide entry lock + setup persistence |
//| No order submission is performed by this module.                 |
//+------------------------------------------------------------------+
#ifndef V28_EA_ACCOUNT_COORDINATION_MQH
#define V28_EA_ACCOUNT_COORDINATION_MQH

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

#endif // V28_EA_ACCOUNT_COORDINATION_MQH
