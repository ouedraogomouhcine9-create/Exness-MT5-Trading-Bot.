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
// M5 identifiers and execution progress must not depend on legacy M30 state.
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
   const int expiry_bars=InpM5TriggerExpiryBars;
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
   {
      g_v29_m5_history_wait=true;
      return true; // Fail closed; ProcessM5Bar will retry the same close.
   }

   // Only inspect the right-side candles that confirmed this pivot.
   // Later candles are allowed to generate the actual breakout signal.
   for(int shift=pivot_shift-right_bars;
       shift<=pivot_shift-1;shift++)
   {
      if(shift<1 || shift>=ArraySize(rates))
      {
         g_v29_m5_history_wait=true;
         return true;
      }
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
   {
      g_v29_m5_history_wait=true;
      return false;
   }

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
   {
      g_v29_m5_history_wait=true;
      return false;
   }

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
   {
      g_v29_m5_history_wait=true;
      return false;
   }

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
bool V28_M5_PivotHasMinimumSwing(const string symbol,
                                  const V28_SwingPoint &pivot,
                                  const int pivot_size,
                                  const int lookback,
                                  const double min_swing_atr,
                                  const double atr_m5,
                                  string &reason)
{
   reason="";
   if(symbol=="" || pivot.pivot_time<=0 || pivot.confirmation_time<=0 ||
      pivot_size<1 || lookback<30 || min_swing_atr<0.0 || atr_m5<=0.0)
   {
      reason="Invalid pivot-quality inputs";
      return false;
   }
   if(min_swing_atr<=0.0) return true;

   V28_SwingPoint previous_opposite;
   if(!V28_M5_GetLatestPivotBefore(symbol,!pivot.is_high,pivot_size,
         lookback,1,pivot.pivot_time,pivot.confirmation_time,
         previous_opposite))
   {
      reason="No confirmed opposite pivot available to measure swing quality";
      return false;
   }

   const double swing_atr=MathAbs(pivot.price-previous_opposite.price)/atr_m5;
   if(swing_atr<min_swing_atr)
   {
      reason=StringFormat("Pivot rejected as insignificant (swing=%.3f ATR; minimum=%.3f ATR)",
                          swing_atr,min_swing_atr);
      return false;
   }
   return true;
}

bool V28_ProcessM5Trigger(const string symbol,
                          const ulong active_m5_setup_id,
                          const int direction,
                          const datetime m5_activation_time,
                          const datetime fresh_pivot_after,
                          const MqlRates &closed_bar,
                          const int pivot_size,
                          const int internal_pivot_size,
                          const double min_pivot_swing_atr,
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
      pivot_size<1 || internal_pivot_size<1 || min_pivot_swing_atr<0.0 ||
      lookback<30 || atr_m5<=0.0 ||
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
      // Keep the direct-break path active while the independent sweep path
      // is waiting for its corrective HL/LH. Do not reuse trigger_level:
      // that field belongs to the sweep path during POST_WICK.
      V28_SwingPoint parallel_direct_pivot;
      const bool have_parallel_direct=V28_M5_GetLatestPivot(
         symbol,(direction==1),pivot_size,lookback,
         closed_bar.time,parallel_direct_pivot);
      if(have_parallel_direct &&
         parallel_direct_pivot.confirmation_time>fresh_pivot_after &&
         parallel_direct_pivot.confirmation_time<=closed_bar.time)
      {
         string parallel_quality_reason;
         const bool parallel_quality_ok=V28_M5_PivotHasMinimumSwing(
            symbol,parallel_direct_pivot,pivot_size,lookback,
            min_pivot_swing_atr,atr_m5,parallel_quality_reason);
         const bool parallel_not_consumed=(parallel_quality_ok &&
            !V28_M5_PivotConsumed(symbol,(direction==1),
               parallel_direct_pivot.price,parallel_direct_pivot.shift,
               pivot_size,lookback));
         const double parallel_buffer=break_buffer_atr*atr_m5;
         if(parallel_not_consumed &&
            ((direction==1 &&
              closed_bar.close>parallel_direct_pivot.price+parallel_buffer) ||
             (direction==-1 &&
              closed_bar.close<parallel_direct_pivot.price-parallel_buffer)))
         {
            trigger.state=V28_M5_SIGNAL_CONFIRMED;
            trigger.pivot_reference_time=parallel_direct_pivot.pivot_time;
            trigger.pivot_reference_price=parallel_direct_pivot.price;
            trigger.pivot_reference_type=(direction==1 ? 1 : -1);
            trigger.signal_time=closed_bar.time+PeriodSeconds(PERIOD_M5);
            trigger.signal_close=closed_bar.close;
            trigger.reason=(direction==1 ?
               "Direct M5 pivot breakout confirmed while sweep path was active" :
               "Direct M5 pivot breakdown confirmed while sweep path was active");
            return true;
         }
      }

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
            symbol,(direction==-1),internal_pivot_size,lookback,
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
               symbol,(direction==1),internal_pivot_size,lookback,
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
      direct_pivot.confirmation_time<=closed_bar.time)
   {
      string pivot_quality_reason;
      const bool quality_ok=V28_M5_PivotHasMinimumSwing(
         symbol,direct_pivot,pivot_size,lookback,
         min_pivot_swing_atr,atr_m5,pivot_quality_reason);
      const bool not_consumed=(quality_ok &&
         !V28_M5_PivotConsumed(symbol,want_direct_high,direct_pivot.price,
                               direct_pivot.shift,pivot_size,lookback));
      if(not_consumed)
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
      else if(!quality_ok)
         trigger.reason=pivot_quality_reason;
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
      sweep_pivot.confirmation_time<=closed_bar.time)
   {
      string sweep_quality_reason;
      const bool sweep_quality_ok=V28_M5_PivotHasMinimumSwing(
         symbol,sweep_pivot,pivot_size,lookback,
         min_pivot_swing_atr,atr_m5,sweep_quality_reason);
      const bool sweep_not_consumed=(sweep_quality_ok &&
         !V28_M5_PivotConsumed(symbol,want_sweep_high,sweep_pivot.price,
                               sweep_pivot.shift,pivot_size,lookback));
      if(!sweep_not_consumed)
      {
         if(!sweep_quality_ok) trigger.reason=sweep_quality_reason;
      }
      else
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
   }

   if(trigger.reason=="")
      trigger.reason=(direct_pivot_usable ?
         "Waiting for M5 close beyond the latest confirmed direct pivot" :
         "Waiting for a fresh confirmed M5 breakout pivot or opposite-side liquidity sweep");
   return false;
}

// Structural stop: latest M5 pivot confirmed by signal time +/- configured ATR margin.
// The caller freezes the returned value at signal confirmation.
bool V28_BuildStructuralStop(const V28_M5Trigger &trigger,
                             const int pivot_size,
                             const int lookback,
                             const double atr_m5,
                             const double atr_margin,
                             double &stop_loss)
{
   stop_loss=0.0;
   const int direction=trigger.direction;
   if(trigger.symbol=="" || (direction!=1 && direction!=-1) ||
      trigger.signal_time<=0 || pivot_size<1 || lookback<30 ||
      atr_m5<=0.0 || atr_margin<0.0)
      return false;

   double structural_anchor=0.0;
   if(trigger.pivot_reference_type==2)
   {
      // Sweep/reclaim path: the invalidation point is the actual extreme
      // of the qualified liquidity sweep, not an unrelated later pivot.
      if(trigger.wick_time<=0 || trigger.wick_extreme<=0.0)
         return false;
      structural_anchor=trigger.wick_extreme;
   }
   else if(trigger.pivot_reference_type==1 ||
           trigger.pivot_reference_type==-1)
   {
      // Direct breakout path: use the latest confirmed opposite-side M5
      // pivot that was already known when the signal closed.
      V28_SwingPoint swing;
      if(!V28_M5_GetLatestPivot(trigger.symbol,(direction==-1),
                                pivot_size,lookback,
                                trigger.signal_time,swing))
         return false;
      structural_anchor=swing.price;
   }
   else
      return false;

   const double tick_size=SymbolInfoDouble(trigger.symbol,SYMBOL_TRADE_TICK_SIZE);
   const int digits=(int)SymbolInfoInteger(trigger.symbol,SYMBOL_DIGITS);
   if(tick_size<=0.0 || digits<0 || structural_anchor<=0.0)
      return false;

   double raw_stop=(direction==1 ?
      structural_anchor-atr_margin*atr_m5 :
      structural_anchor+atr_margin*atr_m5);

   // Round outward, never inward toward the market.
   if(direction==1)
      raw_stop=MathFloor(raw_stop/tick_size)*tick_size;
   else
      raw_stop=MathCeil(raw_stop/tick_size)*tick_size;

   stop_loss=NormalizeDouble(raw_stop,digits);
   return (stop_loss>0.0);
}

#endif // V28_EA_M5_TRIGGER_ENGINE_MQH
