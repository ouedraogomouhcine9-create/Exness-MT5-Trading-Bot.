//| EA_RiskManagement.mqh                                            |
//| v28: position sizing, aggregate risk and broker-entry guards     |
//| Inputs are explicit; this module never sends an order.           |
//+------------------------------------------------------------------+
#ifndef V28_EA_RISK_MANAGEMENT_MQH
#define V28_EA_RISK_MANAGEMENT_MQH

struct V28_RiskDecision
{
   bool allowed;
   double equity;
   double trade_risk_budget;
   double aggregate_risk_before;
   double aggregate_risk_after;
   double risk_per_lot;
   double volume;
   double estimated_risk_money;
   double required_margin;
   string reason;
};

//+------------------------------------------------------------------+
//| Count only positions owned by this EA across all symbols.        |
//+------------------------------------------------------------------+
//+------------------------------------------------------------------+
//| Validate fresh quotes, symbol trade mode and spread.             |
//+------------------------------------------------------------------+
bool V28_CheckMarketConditions(const string symbol,
                               const ENUM_ORDER_TYPE order_type,
                               const double max_allowed_spread_points,
                               const int max_quote_age_seconds,
                               string &reason)
{
   reason="";
   if(symbol=="" || max_allowed_spread_points<=0.0 ||
      max_quote_age_seconds<=0)
   {
      reason="Invalid market-condition parameters";
      return false;
   }

   if(!SymbolSelect(symbol,true))
   {
      reason="SymbolSelect failed";
      return false;
   }

   MqlTick tick;
   if(!SymbolInfoTick(symbol,tick) || tick.bid<=0.0 ||
      tick.ask<=0.0 || tick.ask<tick.bid || tick.time<=0)
   {
      reason="Quote is missing or invalid";
      return false;
   }

   const datetime now=TimeCurrent();
   const long quote_age_seconds=(long)(now-(datetime)tick.time);
   if(now<=0 || quote_age_seconds<0 ||
      quote_age_seconds>max_quote_age_seconds)
   {
      reason=StringFormat("Quote is stale or clock-inconsistent (%I64d s; max %d s)",
                          quote_age_seconds,max_quote_age_seconds);
      return false;
   }

   const double point=SymbolInfoDouble(symbol,SYMBOL_POINT);
   if(point<=0.0)
   {
      reason="Symbol point size unavailable";
      return false;
   }

   const double spread_points=(tick.ask-tick.bid)/point;
   if(spread_points>max_allowed_spread_points)
   {
      reason=StringFormat("Spread %.1f points exceeds the active mode ceiling %.1f",
                          spread_points,max_allowed_spread_points);
      return false;
   }

   const ENUM_SYMBOL_TRADE_MODE trade_mode=(ENUM_SYMBOL_TRADE_MODE)
      SymbolInfoInteger(symbol,SYMBOL_TRADE_MODE);
   if(trade_mode==SYMBOL_TRADE_MODE_DISABLED ||
      trade_mode==SYMBOL_TRADE_MODE_CLOSEONLY)
   {
      reason="Symbol does not allow new positions";
      return false;
   }

   if(order_type==ORDER_TYPE_BUY && trade_mode==SYMBOL_TRADE_MODE_SHORTONLY)
   {
      reason="Symbol is short-only";
      return false;
   }
   if(order_type==ORDER_TYPE_SELL && trade_mode==SYMBOL_TRADE_MODE_LONGONLY)
   {
      reason="Symbol is long-only";
      return false;
   }

   reason="Market conditions acceptable";
   return true;
}

//+------------------------------------------------------------------+
//| Structural SL must respect the broker's minimum stop distance.   |
//+------------------------------------------------------------------+
bool V28_CheckBrokerStopDistance(const string symbol,
                                 const ENUM_ORDER_TYPE order_type,
                                 const double stop_loss,
                                 string &reason)
{
   reason="";
   if(symbol=="" || stop_loss<=0.0 ||
      (order_type!=ORDER_TYPE_BUY && order_type!=ORDER_TYPE_SELL))
   {
      reason="Invalid symbol, order type or stop loss";
      return false;
   }

   MqlTick tick;
   if(!SymbolInfoTick(symbol,tick) || tick.bid<=0.0 || tick.ask<=0.0)
   {
      reason="No valid quote for stop-distance check";
      return false;
   }

   const double point=SymbolInfoDouble(symbol,SYMBOL_POINT);
   const long stops_level=SymbolInfoInteger(symbol,SYMBOL_TRADE_STOPS_LEVEL);
   if(point<=0.0 || stops_level<0)
   {
      reason="Broker minimum stop-level information unavailable";
      return false;
   }

   // FREEZE_LEVEL restricts operations on existing orders/positions;
   // it is not the minimum distance for attaching the initial SL.
   const double min_distance=(double)stops_level*point;
   if(order_type==ORDER_TYPE_BUY)
   {
      if(stop_loss>=tick.bid || tick.bid-stop_loss+point*1e-8<min_distance)
      {
         reason=StringFormat("BUY structural SL violates STOPS_LEVEL (%d points)",
                             (int)stops_level);
         return false;
      }
   }
   else
   {
      if(stop_loss<=tick.ask || stop_loss-tick.ask+point*1e-8<min_distance)
      {
         reason=StringFormat("SELL structural SL violates STOPS_LEVEL (%d points)",
                             (int)stops_level);
         return false;
      }
   }

   reason="Initial SL side and broker STOPS_LEVEL acceptable";
   return true;
}

//+------------------------------------------------------------------+
//| Size a position from equity risk and the exact proposed SL.      |
//| Unknown existing risk or unreliable inventory blocks the trade. |
//+------------------------------------------------------------------+
bool V28_CalculateRiskVolume(const string symbol,
                             const ENUM_ORDER_TYPE order_type,
                             const double entry_price,
                             const double stop_loss,
                             const double risk_percent,
                             const double aggregate_risk_before,
                             const double aggregate_cap_percent,
                             const bool inventory_reliable,
                             const double max_margin_fraction,
                             V28_RiskDecision &decision)
{
   decision.allowed=false;
   decision.equity=AccountInfoDouble(ACCOUNT_EQUITY);
   decision.trade_risk_budget=0.0;
   decision.aggregate_risk_before=aggregate_risk_before;
   decision.aggregate_risk_after=aggregate_risk_before;
   decision.risk_per_lot=0.0;
   decision.volume=0.0;
   decision.estimated_risk_money=0.0;
   decision.required_margin=0.0;
   decision.reason="Risk sizing not completed";

   if(!inventory_reliable)
   {
      decision.reason="EA position inventory is unreliable";
      return false;
   }

   if(decision.equity<=0.0 || risk_percent<=0.0 ||
      aggregate_cap_percent<=0.0 || aggregate_risk_before<0.0 ||
      max_margin_fraction<=0.0 || max_margin_fraction>1.0 ||
      entry_price<=0.0 || stop_loss<=0.0 ||
      (order_type!=ORDER_TYPE_BUY && order_type!=ORDER_TYPE_SELL))
   {
      decision.reason="Invalid risk inputs or account equity";
      return false;
   }

   // Reject a structurally inverted SL before OrderCalcProfit: otherwise
   // a profitable stop can be clamped to zero loss and corrupt sizing.
   if((order_type==ORDER_TYPE_BUY && stop_loss>=entry_price) ||
      (order_type==ORDER_TYPE_SELL && stop_loss<=entry_price))
   {
      decision.reason="Stop loss is on the wrong side of the risk-sized entry";
      return false;
   }

   decision.trade_risk_budget=decision.equity*risk_percent/100.0;
   const double aggregate_cap=decision.equity*aggregate_cap_percent/100.0;
   const double remaining_aggregate=aggregate_cap-aggregate_risk_before;
   if(remaining_aggregate<=0.0)
   {
      decision.reason="Aggregate EA risk cap already reached";
      return false;
   }

   double one_lot_result=0.0;
   if(!OrderCalcProfit(order_type,symbol,1.0,entry_price,stop_loss,
                       one_lot_result))
   {
      decision.reason="OrderCalcProfit failed for one lot";
      return false;
   }

   const double one_lot_loss=MathMax(0.0,-one_lot_result);
   if(one_lot_loss<=0.0)
   {
      decision.reason="SL does not represent a positive loss";
      return false;
   }

   decision.risk_per_lot=one_lot_loss;
   const double permitted_risk=MathMin(
      decision.trade_risk_budget,remaining_aggregate);
   double raw_volume=permitted_risk/one_lot_loss;

   const double min_volume=SymbolInfoDouble(symbol,SYMBOL_VOLUME_MIN);
   const double max_volume=SymbolInfoDouble(symbol,SYMBOL_VOLUME_MAX);
   const double volume_step=SymbolInfoDouble(symbol,SYMBOL_VOLUME_STEP);
   if(min_volume<=0.0 || max_volume<min_volume || volume_step<=0.0)
   {
      decision.reason="Broker volume constraints unavailable";
      return false;
   }

   raw_volume=MathMin(raw_volume,max_volume);
   double volume=MathFloor(raw_volume/volume_step+1e-10)*volume_step;

   // Derive decimal precision from the broker's volume step.
   int volume_digits=0;
   double step_probe=volume_step;
   while(volume_digits<8 &&
         MathAbs(step_probe-MathRound(step_probe))>1e-8)
   {
      step_probe*=10.0;
      volume_digits++;
   }
   volume=NormalizeDouble(volume,volume_digits);

   if(volume<min_volume)
   {
      double minimum_volume_profit=0.0;
      if(!OrderCalcProfit(order_type,symbol,min_volume,entry_price,stop_loss,
                          minimum_volume_profit))
      {
         decision.reason="OrderCalcProfit failed for broker minimum volume";
         return false;
      }
      const double minimum_volume_risk=MathMax(0.0,-minimum_volume_profit);
      if(minimum_volume_risk<=0.0)
      {
         decision.reason="Broker minimum volume does not produce a valid positive SL loss";
         return false;
      }
      const double point=SymbolInfoDouble(symbol,SYMBOL_POINT);
      const double stop_points=(point>0.0 ?
         MathAbs(entry_price-stop_loss)/point : 0.0);
      const double minimum_required_equity=(risk_percent>0.0 ?
         minimum_volume_risk/(risk_percent/100.0) : 0.0);
      const bool exceeds_trade_budget=
         minimum_volume_risk>decision.trade_risk_budget+
            V29_RiskMoneyTolerance(decision.trade_risk_budget);
      const bool exceeds_aggregate_budget=
         minimum_volume_risk>remaining_aggregate+
            V29_RiskMoneyTolerance(remaining_aggregate);
      const string rejection_class=(exceeds_trade_budget ?
         "PERMANENT: minimum volume exceeds per-trade risk budget" :
         (exceeds_aggregate_budget ?
          "TEMPORARY: minimum volume exceeds remaining aggregate risk" :
          "PERMANENT: broker minimum volume/step is inconsistent with calculated risk sizing"));
      decision.reason=StringFormat(
         "%s | equity=%.2f | risk_budget=%.2f | aggregate_remaining=%.2f | permitted=%.2f | min_volume=%.4f | min_volume_risk=%.2f | min_equity_for_trade_risk=%.2f | raw_volume=%.6f | volume_step=%.4f | SL_points=%.1f",
         rejection_class,decision.equity,decision.trade_risk_budget,
         remaining_aggregate,permitted_risk,min_volume,minimum_volume_risk,
         minimum_required_equity,raw_volume,volume_step,stop_points);
      return false;
   }

   double final_profit=0.0;
   if(!OrderCalcProfit(order_type,symbol,volume,entry_price,stop_loss,
                       final_profit))
   {
      decision.reason="OrderCalcProfit failed for final volume";
      return false;
   }

   const double final_risk=MathMax(0.0,-final_profit);
   if(final_risk<=0.0 || final_risk>permitted_risk+V29_RiskMoneyTolerance(permitted_risk))
   {
      decision.reason="Rounded volume exceeds permitted risk";
      return false;
   }

   double margin=0.0;
   if(!OrderCalcMargin(order_type,symbol,volume,entry_price,margin) ||
      margin<=0.0)
   {
      decision.reason="OrderCalcMargin failed";
      return false;
   }

   const double free_margin=AccountInfoDouble(ACCOUNT_MARGIN_FREE);
   if(free_margin<=0.0 || margin>free_margin*max_margin_fraction)
   {
      decision.reason="Required margin exceeds configured free-margin limit";
      return false;
   }

   decision.volume=volume;
   decision.estimated_risk_money=final_risk;
   decision.aggregate_risk_after=aggregate_risk_before+final_risk;
   decision.required_margin=margin;
   decision.allowed=true;
   decision.reason="Risk and margin checks passed";
   return true;
}

#endif // V28_EA_RISK_MANAGEMENT_MQH
