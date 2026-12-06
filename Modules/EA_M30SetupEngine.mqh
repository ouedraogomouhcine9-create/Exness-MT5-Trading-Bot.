//+------------------------------------------------------------------+
//| EA_M30SetupEngine.mqh                                            |
//| v28: M30 BOS, post-wick confirmation, retest and invalidation    |
//| Depends on EA_StructureAnalysis.mqh.                              |
//+------------------------------------------------------------------+
#ifndef V28_EA_M30_SETUP_ENGINE_MQH
#define V28_EA_M30_SETUP_ENGINE_MQH
#include "EA_StructureAnalysis.mqh"

enum V28_M30Phase
{
   V28_M30_IDLE=0,
   V28_M30_POST_WICK=1,
   V28_M30_WAIT_RETEST=2,
   V28_M30_WAIT_RETEST_CONFIRM=3,
   V28_M30_CONFIRMED=4,
   V28_M30_INVALID=5,
   V28_M30_EXPIRED=6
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
   setup.setup_id=V28_MakeSetupId(symbol,confirmation_time);
   setup.direction=direction;
   setup.phase=V28_M30_WAIT_RETEST;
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
   setup.reason="Direct M30 close BOS; waiting for mandatory retest";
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
       setup.phase!=V28_M30_WAIT_RETEST_CONFIRM))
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
         setup.phase=V28_M30_WAIT_RETEST_CONFIRM;
         setup.reason="On-time first retest recorded; awaiting confirmation";
      }
      else if(closed_bar.time+PeriodSeconds(PERIOD_M30)>setup.expiry_time)
      {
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
