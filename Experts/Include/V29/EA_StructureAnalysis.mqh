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
bool g_v29_m5_history_wait=false;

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
// -1 = history unavailable, 0 = insufficient confirmed pivots, 1 = ready.
int V28_GetLastTwoPivotsStatus(const string symbol,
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
      return -1;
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
      if(found==0) { latest=point; found=1; }
      else { previous=point; return 1; }
   }
   return 0;
}

bool V28_GetLastTwoPivots(const string symbol,
                          const ENUM_TIMEFRAMES timeframe,
                          const bool want_high,
                          const int left_bars,
                          const int right_bars,
                          const int lookback,
                          V28_SwingPoint &latest,
                          V28_SwingPoint &previous)
{
   return (V28_GetLastTwoPivotsStatus(symbol,timeframe,want_high,
      left_bars,right_bars,lookback,latest,previous)==1);
}

//+------------------------------------------------------------------+
//| Read the most recent CLOSED candle close for a timeframe.        |
//+------------------------------------------------------------------+
//+------------------------------------------------------------------+
//| Close-only break of a confirmed level; wick-only is not a BOS.   |
//+------------------------------------------------------------------+
#endif // V28_EA_STRUCTURE_ANALYSIS_MQH
