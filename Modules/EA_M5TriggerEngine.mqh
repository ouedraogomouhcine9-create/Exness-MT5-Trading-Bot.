//+------------------------------------------------------------------+
//| EA_M5TriggerEngine.mqh                                           |
//| v28: strict 3/3 M5 trigger state and structural stop calculation |
//| Depends on EA_StructureAnalysis.mqh.                              |
//+------------------------------------------------------------------+
#ifndef V28_EA_M5_TRIGGER_ENGINE_MQH
#define V28_EA_M5_TRIGGER_ENGINE_MQH
#include "EA_StructureAnalysis.mqh"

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
   ulong m30_setup_id;
   int direction;
   V28_M5State state;
   datetime activation_time;
   datetime last_processed_bar;
   datetime wick_time;
   double wick_extreme;
   datetime corrective_pivot_time;
   double corrective_pivot_price;
   datetime signal_time;
   double signal_close;
   double trigger_level;
   string reason;
};

void V28_ResetM5Trigger(V28_M5Trigger &trigger,
                        const string symbol,
                        const ulong m30_setup_id,
                        const int direction,
                        const datetime activation_time)
{
   trigger.symbol=symbol;
   trigger.m30_setup_id=m30_setup_id;
   trigger.direction=direction;
   trigger.state=V28_M5_WAIT_STRUCTURE;
   trigger.activation_time=activation_time;
   trigger.last_processed_bar=0;
   trigger.wick_time=0;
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

// Return latest confirmed M5 pivot and its close-confirmation time.
bool V28_M5_GetLatestPivot(const string symbol,
                           const bool want_high,
                           const int pivot_size,
                           const int lookback,
                           V28_SwingPoint &pivot)
{
   V28_SwingPoint previous;
   return V28_GetLastTwoPivots(
      symbol,PERIOD_M5,want_high,pivot_size,pivot_size,lookback,
      pivot,previous);
}

// Process exactly one CLOSED M5 bar per call.
bool V28_ProcessM5Trigger(const string symbol,
                          const ulong active_m30_setup_id,
                          const int direction,
                          const datetime m30_activation_time,
                          const MqlRates &closed_bar,
                          const int pivot_size,
                          const int lookback,
                          const double atr_m5,
                          const double break_buffer_atr,
                          V28_M5Trigger &trigger)
{
   if(symbol=="" || active_m30_setup_id==0 ||
      (direction!=1 && direction!=-1) ||
      pivot_size<1 || lookback<30 || atr_m5<=0.0 ||
      break_buffer_atr<0.0)
      return false;

   if(trigger.m30_setup_id!=active_m30_setup_id ||
      trigger.symbol!=symbol || trigger.direction!=direction)
   {
      V28_ResetM5Trigger(trigger,symbol,active_m30_setup_id,
                         direction,m30_activation_time);
   }

   if(trigger.state==V28_M5_SIGNAL_CONFIRMED ||
      trigger.state==V28_M5_CANCELLED)
      return false;

   if(closed_bar.time<=0 ||
      closed_bar.time<=trigger.last_processed_bar)
      return false;
   trigger.last_processed_bar=closed_bar.time;

   const double buffer=break_buffer_atr*atr_m5;

   // POST-WICK branch: a more extreme sweep resets the correction wait.
   if(trigger.state==V28_M5_POST_WICK)
   {
      if(direction==1 && closed_bar.high>trigger.wick_extreme)
      {
         trigger.wick_extreme=closed_bar.high;
         trigger.wick_time=closed_bar.time;
         trigger.corrective_pivot_time=0;
         trigger.corrective_pivot_price=0.0;
         trigger.reason="New lower sweep; corrective pivot wait reset";
         return false;
      }
      if(direction==-1 && closed_bar.low<trigger.wick_extreme)
      {
         trigger.wick_extreme=closed_bar.low;
         trigger.wick_time=closed_bar.time;
         trigger.corrective_pivot_time=0;
         trigger.corrective_pivot_price=0.0;
         trigger.reason="New higher sweep; corrective pivot wait reset";
         return false;
      }

      V28_SwingPoint corrective,previous_corrective;
      if(trigger.corrective_pivot_time==0)
      {
         const bool have_corrective=V28_GetLastTwoPivots(
            symbol,PERIOD_M5,(direction==-1),
            pivot_size,pivot_size,lookback,
            corrective,previous_corrective);
         const bool is_valid_hl_lh=(have_corrective ?
            (direction==1 ?
               corrective.price>previous_corrective.price :
               corrective.price<previous_corrective.price) : false);

         if(have_corrective && is_valid_hl_lh &&
            corrective.pivot_time>trigger.wick_time &&
            corrective.confirmation_time<=closed_bar.time)
         {
            trigger.corrective_pivot_time=corrective.pivot_time;
            trigger.corrective_pivot_price=corrective.price;
            trigger.reason="Post-wick confirmed HL/LH recorded";
         }
      }
      else
      {
         // If the corrective pivot is invalidated, wait for a new one.
         if((direction==1 && closed_bar.close<trigger.corrective_pivot_price) ||
            (direction==-1 && closed_bar.close>trigger.corrective_pivot_price))
         {
            trigger.corrective_pivot_time=0;
            trigger.corrective_pivot_price=0.0;
            trigger.reason="Corrective pivot invalidated; waiting for a new pivot";
            return false;
         }
      }

      if(trigger.corrective_pivot_time>0)
      {
         if(direction==1 && closed_bar.close>trigger.wick_extreme+buffer)
         {
            trigger.state=V28_M5_SIGNAL_CONFIRMED;
            trigger.signal_time=closed_bar.time;
            trigger.signal_close=closed_bar.close;
            trigger.trigger_level=trigger.wick_extreme;
            trigger.reason="Bullish post-wick M5 trigger confirmed";
            return true;
         }
         if(direction==-1 && closed_bar.close<trigger.wick_extreme-buffer)
         {
            trigger.state=V28_M5_SIGNAL_CONFIRMED;
            trigger.signal_time=closed_bar.time;
            trigger.signal_close=closed_bar.close;
            trigger.trigger_level=trigger.wick_extreme;
            trigger.reason="Bearish post-wick M5 trigger confirmed";
            return true;
         }
      }
      return false;
   }

   V28_SwingPoint pivot;
   const bool want_high=(direction==1);
   if(!V28_M5_GetLatestPivot(symbol,want_high,pivot_size,lookback,pivot))
   {
      trigger.reason="No confirmed M5 pivot available";
      return false;
   }

   // The pivot must be new relative to the M30 setup activation.
   if(pivot.confirmation_time<=trigger.activation_time)
   {
      trigger.reason="Waiting for an M5 pivot formed after M30 activation";
      return false;
   }

   if(V28_M5_PivotConsumed(symbol,want_high,pivot.price,pivot.shift,pivot_size,lookback))
   {
      trigger.reason="M5 pivot was broken during confirmation; no late signal";
      return false;
   }

   trigger.trigger_level=pivot.price;
   trigger.state=V28_M5_WATCH_BREAK;

   // Wick-only break starts the post-wick branch; it is not a signal.
   if(direction==1 && closed_bar.high>pivot.price &&
      closed_bar.close<=pivot.price)
   {
      trigger.state=V28_M5_POST_WICK;
      trigger.wick_time=closed_bar.time;
      trigger.wick_extreme=closed_bar.high;
      trigger.corrective_pivot_time=0;
      trigger.corrective_pivot_price=0.0;
      trigger.reason="Bullish wick-only sweep; waiting for a new HL";
      return false;
   }
   if(direction==-1 && closed_bar.low<pivot.price &&
      closed_bar.close>=pivot.price)
   {
      trigger.state=V28_M5_POST_WICK;
      trigger.wick_time=closed_bar.time;
      trigger.wick_extreme=closed_bar.low;
      trigger.corrective_pivot_time=0;
      trigger.corrective_pivot_price=0.0;
      trigger.reason="Bearish wick-only sweep; waiting for a new LH";
      return false;
   }

   // Direct method: only a close beyond a confirmed, unconsumed pivot.
   if(direction==1 && closed_bar.close>pivot.price+buffer)
   {
      trigger.state=V28_M5_SIGNAL_CONFIRMED;
      trigger.signal_time=closed_bar.time;
      trigger.signal_close=closed_bar.close;
      trigger.reason="Bullish direct M5 close-break confirmed";
      return true;
   }
   if(direction==-1 && closed_bar.close<pivot.price-buffer)
   {
      trigger.state=V28_M5_SIGNAL_CONFIRMED;
      trigger.signal_time=closed_bar.time;
      trigger.signal_close=closed_bar.close;
      trigger.reason="Bearish direct M5 close-break confirmed";
      return true;
   }

   trigger.reason="Waiting for M5 close beyond the latest confirmed pivot";
   return false;
}

// Structural stop: latest relevant confirmed 3/3 swing +/- 0.20 ATR.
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
                             pivot_size,lookback,swing))
      return false;

   if(swing.confirmation_time>signal_time)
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
