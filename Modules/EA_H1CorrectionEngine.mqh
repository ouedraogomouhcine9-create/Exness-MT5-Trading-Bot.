//+------------------------------------------------------------------+
//| EA_H1CorrectionEngine.mqh                                        |
//| v28: H1 correction detection and end-confirmation variants A/B   |
//| Depends on EA_StructureAnalysis.mqh.                              |
//+------------------------------------------------------------------+
#ifndef V28_EA_H1_CORRECTION_ENGINE_MQH
#define V28_EA_H1_CORRECTION_ENGINE_MQH
#include "EA_StructureAnalysis.mqh"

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
   V28_MarketBias h4_bias;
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
                           const V28_MarketBias bias)
{
   state.symbol=symbol;
   state.h4_bias=bias;
   state.phase=V28_H1_WAIT_CORRECTION;
   state.wick_time=0;
   state.wick_extreme=0.0;
   state.correction_start_time=0;
   state.choch_time=0;
   state.choch_extreme=0.0;
   state.correction_end_time=0;
   state.reason="Waiting for H1 correction in H4 direction";
}

// Process one CLOSED H1 candle. correction_end_method:
// 1 = close beyond latest opposing swing; 2 = CHoCH + confirmed HL/LH
bool V28_ProcessH1Correction(const string symbol,
                             const V28_MarketBias h4_bias,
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

   if(h4_bias==V28_BIAS_NEUTRAL)
   {
      state.phase=V28_H1_PAUSED;
      state.reason="H4 neutral: pause new H1 validation";
      return false;
   }

   if(state.symbol!=symbol || state.h4_bias!=h4_bias)
      V28_ResetH1Correction(state,symbol,h4_bias);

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

   const bool bullish=(h4_bias==V28_BIAS_BULLISH);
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
