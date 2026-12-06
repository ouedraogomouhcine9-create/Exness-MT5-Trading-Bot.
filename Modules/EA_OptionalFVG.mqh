//+------------------------------------------------------------------+
//| EA_OptionalFVG.mqh                                               |
//| v28: optional fair-value-gap confluence; structure remains base  |
//| No order block logic is included or required.                    |
//+------------------------------------------------------------------+
#ifndef V28_EA_OPTIONAL_FVG_MQH
#define V28_EA_OPTIONAL_FVG_MQH
#include "EA_StructureAnalysis.mqh"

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
