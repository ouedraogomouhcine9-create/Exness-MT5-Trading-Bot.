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

//+------------------------------------------------------------------+
//| Read rates as a series: index 0 is the current, still-open bar.  |
//+------------------------------------------------------------------+
bool V28_LoadRates(const string symbol,
                   const ENUM_TIMEFRAMES timeframe,
                   const int requested_bars,
                   MqlRates &rates[])
{
   if(symbol=="" || requested_bars<3)
      return false;

   ArraySetAsSeries(rates,true);
   ResetLastError();
   const int copied=CopyRates(symbol,timeframe,0,requested_bars,rates);
   if(copied<requested_bars)
   {
      PrintFormat("V28 DATA ERROR | %s | TF=%d | copied=%d/%d | error=%d",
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
      double atr[];
      ArraySetAsSeries(atr,true);
      const int copied=CopyBuffer(handle,0,1,1,atr);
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
      double atr[];
      ArraySetAsSeries(atr,true);
      const int copied=CopyBuffer(handle,0,1,1,atr);
      IndicatorRelease(handle);
      if(copied!=1 || atr[0]<=0.0) return false;
      threshold-=atr_buffer_multiple*atr[0];
   }

   if(low_price<level && close_price>=level)
      wick_only=true;

   return (close_price<threshold);
}

#endif // V28_EA_STRUCTURE_ANALYSIS_MQH
