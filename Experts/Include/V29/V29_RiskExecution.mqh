//+------------------------------------------------------------------+
//| V29_RiskExecution.mqh                                           |
//| Consolidation V29-1 — logique existante conservée.              |
//+------------------------------------------------------------------+
#ifndef V29_RISK_EXECUTION_MQH
#define V29_RISK_EXECUTION_MQH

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
      static string last_spread_warning="";
      const string warning=StringFormat(
         "SPREAD WARNING: %.1f points exceeds advisory reference %.1f; "
         "entry remains subject to quote, slippage, margin, SL and R:R checks",
         spread_points,max_allowed_spread_points);
      if(warning!=last_spread_warning)
      {
         Print("V29 "+warning);
         last_spread_warning=warning;
      }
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

// Adapt an already calculated structural SL to the live broker distance.
// The stop can only be extended away from market, never tightened.
bool V28_AdjustStructuralStopForBroker(const string symbol,
                                       const ENUM_ORDER_TYPE order_type,
                                       const double structural_sl,
                                       double &execution_sl,
                                       string &reason)
{
   execution_sl=0.0;
   reason="";
   if(symbol=="" || structural_sl<=0.0 ||
      (order_type!=ORDER_TYPE_BUY && order_type!=ORDER_TYPE_SELL))
   { reason="Invalid structural SL adjustment inputs"; return false; }

   MqlTick tick;
   const double point=SymbolInfoDouble(symbol,SYMBOL_POINT);
   const double tick_size=SymbolInfoDouble(symbol,SYMBOL_TRADE_TICK_SIZE);
   const int digits=(int)SymbolInfoInteger(symbol,SYMBOL_DIGITS);
   const long stops_level=SymbolInfoInteger(symbol,SYMBOL_TRADE_STOPS_LEVEL);
   if(!SymbolInfoTick(symbol,tick) || tick.bid<=0.0 || tick.ask<=0.0 ||
      point<=0.0 || tick_size<=0.0 || digits<0 || stops_level<0)
   { reason="Live quote or broker stop constraints unavailable"; return false; }

   const double min_distance=(double)stops_level*point+tick_size;
   if(order_type==ORDER_TYPE_BUY)
   {
      const double allowed=tick.bid-min_distance;
      if(allowed<=0.0) { reason="No valid BUY SL beyond broker minimum distance"; return false; }
      execution_sl=NormalizeDouble(
         MathMin(structural_sl,MathFloor(allowed/tick_size)*tick_size),digits);
      if(execution_sl>structural_sl+tick_size*0.1 || execution_sl>=tick.bid ||
         tick.bid-execution_sl+point*1e-8<min_distance)
      { reason="Adjusted BUY SL failed outward-only validation"; return false; }
   }
   else
   {
      const double allowed=tick.ask+min_distance;
      execution_sl=NormalizeDouble(
         MathMax(structural_sl,MathCeil(allowed/tick_size)*tick_size),digits);
      if(execution_sl<structural_sl-tick_size*0.1 || execution_sl<=tick.ask ||
         execution_sl-tick.ask+point*1e-8<min_distance)
      { reason="Adjusted SELL SL failed outward-only validation"; return false; }
   }
   reason=(MathAbs(execution_sl-structural_sl)>tick_size*0.1 ?
      "Structural SL extended outward for broker minimum distance" :
      "Structural SL already satisfies broker distance");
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
   // 20% is the normal per-position sizing reference, not a hard cap.
   // A broker-required minimum volume may exceed it when necessary,
   // provided the absolute shared V29 aggregate ceiling is respected.
   const double sizing_risk=MathMin(
      decision.trade_risk_budget,remaining_aggregate);
   const double permitted_risk=remaining_aggregate;
   double raw_volume=sizing_risk/one_lot_loss;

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
      const bool exceeds_aggregate_budget=
         minimum_volume_risk>remaining_aggregate+
            V29_RiskMoneyTolerance(remaining_aggregate);
      if(!exceeds_aggregate_budget)
      {
         // The minimum broker lot may exceed the 20% sizing reference.
         // The aggregate ceiling remains an absolute non-negotiable limit.
         volume=min_volume;
         raw_volume=min_volume;
      }
      else
      {
         const string rejection_class=
            "TEMPORARY: broker minimum volume exceeds remaining aggregate risk";
         decision.reason=StringFormat(
            "%s | equity=%.2f | target_risk=%.2f | aggregate_remaining=%.2f | min_volume=%.4f | min_volume_risk=%.2f | raw_volume=%.6f | volume_step=%.4f | SL_points=%.1f",
            rejection_class,decision.equity,decision.trade_risk_budget,
            remaining_aggregate,min_volume,minimum_volume_risk,
            raw_volume,volume_step,stop_points);
         return false;
      }
   }

   double final_profit=0.0;
   if(!OrderCalcProfit(order_type,symbol,volume,entry_price,stop_loss,
                       final_profit))
   {
      decision.reason="OrderCalcProfit failed for final volume";
      return false;
   }

   const double final_risk=MathMax(0.0,-final_profit);
   if(final_risk<=0.0 || final_risk>remaining_aggregate+
      V29_RiskMoneyTolerance(remaining_aggregate))
   {
      decision.reason="Rounded/minimum volume exceeds remaining aggregate risk budget";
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


struct V28_TradeExecutionResult
{
   bool request_checked;
   bool request_sent;
   bool execution_reliable;
   bool protection_confirmed;
   bool emergency_close_confirmed;
   bool block_new_entries;
   uint retcode;
   ulong order_ticket;
   ulong deal_ticket;
   ulong position_ticket;
   // All live positions created by this one order; risk is aggregated
   // across this array before the execution can be accepted.
   ulong position_tickets[V28_MAX_EXECUTION_POSITIONS];
   ulong position_identifiers[V28_MAX_EXECUTION_POSITIONS];
   int position_count;
   double filled_volume;
   double average_fill_price;
   string reason;
};

// Re-scan the complete live-position inventory by stable identifier after a
// close request. A single failed PositionSelectByTicket is not sufficient
// evidence that the server-side position has disappeared.
bool V29_FindLivePositionByIdentifier(const ulong identifier,
                                      const string symbol,
                                      const ulong magic_number,
                                      ulong &ticket_out,
                                      bool &scan_reliable)
{
   ticket_out=0;
   scan_reliable=true;
   if(identifier==0 || symbol=="" || magic_number==0)
   {
      scan_reliable=false;
      return false;
   }

   const int total=PositionsTotal();
   for(int i=0;i<total;i++)
   {
      const ulong ticket=PositionGetTicket(i);
      if(ticket==0)
      {
         scan_reliable=false;
         return false;
      }
      if((ulong)PositionGetInteger(POSITION_IDENTIFIER)!=identifier)
         continue;
      if(PositionGetString(POSITION_SYMBOL)!=symbol ||
         (ulong)PositionGetInteger(POSITION_MAGIC)!=magic_number)
      {
         scan_reliable=false;
         return false;
      }
      ticket_out=ticket;
      return true;
   }
   return false;
}

// Reconcile the requested close against server-side closing deals and the
// residual live volume. Position absence alone is not proof of full closure.
bool V29_ReconcilePositionCloseVolume(const ulong identifier,
                                      const string symbol,
                                      const ulong magic_number,
                                      const ENUM_POSITION_TYPE original_type,
                                      const double volume_before,
                                      const double volume_remaining,
                                      const long audit_start_msc,
                                      string &reason)
{
   reason="";
   const double step=SymbolInfoDouble(symbol,SYMBOL_VOLUME_STEP);
   const double tolerance=MathMax(step>0.0 ? step*0.5 : 0.0,1e-8);
   if(identifier==0 || symbol=="" || magic_number==0 ||
      volume_before<=0.0 || volume_remaining<0.0 ||
      volume_remaining>volume_before+tolerance || audit_start_msc<=0)
   {
      reason="Invalid close-volume reconciliation inputs";
      return false;
   }

   if(!HistorySelectByPosition(identifier))
   {
      reason="Position deal history is unavailable for close-volume reconciliation";
      return false;
   }

   const ENUM_DEAL_TYPE closing_type=(original_type==POSITION_TYPE_BUY ?
      DEAL_TYPE_SELL : DEAL_TYPE_BUY);
   double observed_closed_volume=0.0;
   for(int i=0;i<HistoryDealsTotal();i++)
   {
      const ulong deal=HistoryDealGetTicket(i);
      if(deal==0)
      {
         reason="A deal ticket could not be read during close-volume reconciliation";
         return false;
      }
      // The stable position identifier is the ownership boundary here.
      // A manual close can carry magic=0 while still closing this exact V29
      // position, so do not discard its closing deal by DEAL_MAGIC.
      if((ulong)HistoryDealGetInteger(deal,DEAL_POSITION_ID)!=identifier ||
         HistoryDealGetString(deal,DEAL_SYMBOL)!=symbol ||
         (long)HistoryDealGetInteger(deal,DEAL_TIME_MSC)<audit_start_msc ||
         (ENUM_DEAL_TYPE)HistoryDealGetInteger(deal,DEAL_TYPE)!=closing_type)
         continue;

      const ENUM_DEAL_ENTRY entry=(ENUM_DEAL_ENTRY)
         HistoryDealGetInteger(deal,DEAL_ENTRY);
      if(entry!=DEAL_ENTRY_OUT && entry!=DEAL_ENTRY_OUT_BY)
         continue;

      const double deal_volume=HistoryDealGetDouble(deal,DEAL_VOLUME);
      if(deal_volume<=0.0)
      {
         reason="A closing deal has an invalid volume";
         return false;
      }
      observed_closed_volume+=deal_volume;
   }

   const double expected_closed_volume=MathMax(0.0,
      volume_before-volume_remaining);
   if(MathAbs(observed_closed_volume-expected_closed_volume)>tolerance)
   {
      reason=StringFormat(
         "Close-volume mismatch: expected_closed=%.8f observed_deals=%.8f remaining=%.8f tolerance=%.8f",
         expected_closed_volume,observed_closed_volume,volume_remaining,tolerance);
      return false;
   }

   reason=StringFormat(
      "Close volume reconciled: before=%.8f closed=%.8f remaining=%.8f",
      volume_before,observed_closed_volume,volume_remaining);
   return true;
}

// Select a filling policy supported by this symbol.
bool V28_SelectFillingPolicy(const string symbol,
                             ENUM_ORDER_TYPE_FILLING &filling)
{
   const long flags=SymbolInfoInteger(symbol,SYMBOL_FILLING_MODE);
   if((flags & SYMBOL_FILLING_FOK)==SYMBOL_FILLING_FOK)
   {
      filling=ORDER_FILLING_FOK;
      return true;
   }
   if((flags & SYMBOL_FILLING_IOC)==SYMBOL_FILLING_IOC)
   {
      filling=ORDER_FILLING_IOC;
      return true;
   }

   const ENUM_SYMBOL_TRADE_EXECUTION execution=
      (ENUM_SYMBOL_TRADE_EXECUTION)SymbolInfoInteger(
         symbol,SYMBOL_TRADE_EXEMODE);
   if(execution!=SYMBOL_TRADE_EXECUTION_MARKET)
   {
      filling=ORDER_FILLING_RETURN;
      return true;
   }
   return false;
}

// Try to attach the intended server-side SL. If that fails, submit a
// full close and verify the position is actually gone.
bool V28_ProtectOrEmergencyClose(const ulong position_ticket,
                                 const string symbol,
                                 const ulong magic_number,
                                 const double intended_sl,
                                 const int deviation_points,
                                 V28_TradeExecutionResult &outcome)
{
   outcome.protection_confirmed=false;
   outcome.emergency_close_confirmed=false;

   if(position_ticket==0 || !PositionSelectByTicket(position_ticket))
   {
      outcome.reason="Filled position cannot be selected; execution state uncertain";
      outcome.block_new_entries=true;
      return false;
   }

   const ulong position_identifier=(ulong)PositionGetInteger(POSITION_IDENTIFIER);
   if(position_identifier==0)
   {
      outcome.reason="Filled position identifier is unavailable for safe emergency-close verification";
      outcome.block_new_entries=true;
      return false;
   }
   const double initial_volume=PositionGetDouble(POSITION_VOLUME);
   MqlTick audit_tick;
   const bool audit_quote_ok=SymbolInfoTick(symbol,audit_tick);
   const long close_audit_start_msc=(audit_quote_ok && audit_tick.time_msc>0 ?
      audit_tick.time_msc : (long)TimeCurrent()*1000);
   if(initial_volume<=0.0 || close_audit_start_msc<=0)
   {
      outcome.reason="Initial position volume or precise server-time reference unavailable for emergency-close reconciliation";
      outcome.block_new_entries=true;
      return false;
   }
   const ENUM_POSITION_TYPE position_type=(ENUM_POSITION_TYPE)
      PositionGetInteger(POSITION_TYPE);
   const double current_tp=PositionGetDouble(POSITION_TP);
   double observed_sl=0.0;

   const double intended_tick_size=SymbolInfoDouble(symbol,SYMBOL_TRADE_TICK_SIZE);
   const double intended_point=SymbolInfoDouble(symbol,SYMBOL_POINT);
   const double sl_tolerance=MathMax(
      (intended_tick_size>0.0 ? intended_tick_size : 0.0),
      (intended_point>0.0 ? intended_point : 0.0));

   if(V28_CheckPositionProtection(position_ticket,symbol,magic_number,
                                  observed_sl))
   {
      // A stop already at break-even or in profit is more protective
      // than the original structural SL. Never roll it back after restart.
      // V28_CheckPositionProtection has already verified it remains on the
      // valid side of the live market price.
      const bool observed_sl_is_not_looser=
         (position_type==POSITION_TYPE_BUY ?
            observed_sl>=intended_sl-sl_tolerance :
            observed_sl<=intended_sl+sl_tolerance);
      if(observed_sl_is_not_looser)
      {
         outcome.protection_confirmed=true;
         outcome.reason="Server-side SL verified; intended structural level met or improved";
         return true;
      }
      outcome.reason="Server-side SL is less protective than intended; attempting repair";
   }

   const ENUM_ORDER_TYPE side=(position_type==POSITION_TYPE_BUY ?
      ORDER_TYPE_BUY : ORDER_TYPE_SELL);
   string stop_reason;
   if(!V28_CheckBrokerStopDistance(symbol,side,intended_sl,stop_reason))
   {
      outcome.reason="Cannot safely attach structural SL: "+stop_reason;
   }
   else
   {
      MqlTradeRequest modify_request;
      MqlTradeResult modify_result;
      ZeroMemory(modify_request);
      ZeroMemory(modify_result);

      modify_request.action=TRADE_ACTION_SLTP;
      modify_request.position=position_ticket;
      modify_request.symbol=symbol;
      modify_request.magic=magic_number;
      modify_request.sl=intended_sl;
      modify_request.tp=current_tp;

      ResetLastError();
      if(OrderSend(modify_request,modify_result) &&
         (modify_result.retcode==TRADE_RETCODE_DONE ||
          modify_result.retcode==TRADE_RETCODE_NO_CHANGES))
      {
         if(V28_CheckPositionProtection(position_ticket,symbol,magic_number,
                                        observed_sl))
         {
            if(PositionSelectByTicket(position_ticket))
            {
               const double repaired_entry=PositionGetDouble(POSITION_PRICE_OPEN);
               const bool repaired_sl_is_safe=
                  (position_type==POSITION_TYPE_BUY ?
                     (observed_sl>=intended_sl-sl_tolerance &&
                      observed_sl<repaired_entry) :
                     (observed_sl<=intended_sl+sl_tolerance &&
                      observed_sl>repaired_entry));
               if(repaired_sl_is_safe)
               {
                  outcome.protection_confirmed=true;
                  outcome.reason="Structural SL repaired or verified at intended level";
                  return true;
               }
            }
         }
      }
      outcome.reason=StringFormat(
         "SL repair failed or unverified; retcode=%u error=%d",
         modify_result.retcode,GetLastError());
   }

   // Emergency close: never leave an unprotected position intentionally.
   ulong live_ticket=0;
   bool live_scan_reliable=true;
   const bool position_still_live=V29_FindLivePositionByIdentifier(
      position_identifier,symbol,magic_number,live_ticket,live_scan_reliable);
   if(!live_scan_reliable)
   {
      outcome.reason="Could not reliably rescan the position inventory after protection attempt";
      outcome.block_new_entries=true;
      return false;
   }
   if(!position_still_live)
   {
      string close_audit_reason;
      if(!V29_ReconcilePositionCloseVolume(position_identifier,symbol,
            magic_number,position_type,initial_volume,0.0,
            close_audit_start_msc,close_audit_reason))
      {
         outcome.reason="Position disappeared but server close volume is not reconciled: "+close_audit_reason;
         outcome.block_new_entries=true;
         return false;
      }
      outcome.emergency_close_confirmed=true;
      outcome.block_new_entries=false;
      outcome.reason="Position closure and full deal volume reconciled: "+close_audit_reason;
      return true;
   }
   if(!PositionSelectByTicket(live_ticket))
   {
      outcome.reason="Position was found in inventory but could not be selected for emergency close";
      outcome.block_new_entries=true;
      return false;
   }

   const double volume=PositionGetDouble(POSITION_VOLUME);
   string partial_close_audit_reason;
   if(!V29_ReconcilePositionCloseVolume(position_identifier,symbol,
         magic_number,position_type,initial_volume,volume,
         close_audit_start_msc,partial_close_audit_reason))
   {
      outcome.reason="Residual position volume is not reconciled after emergency-close attempt: "+partial_close_audit_reason;
      outcome.block_new_entries=true;
      return false;
   }
   const ENUM_POSITION_TYPE live_type=(ENUM_POSITION_TYPE)
      PositionGetInteger(POSITION_TYPE);
   MqlTick tick;
   ENUM_ORDER_TYPE_FILLING filling;
   if(volume<=0.0 || !SymbolInfoTick(symbol,tick) ||
      tick.bid<=0.0 || tick.ask<=0.0 ||
      !V28_SelectFillingPolicy(symbol,filling))
   {
      outcome.reason+="; emergency close prerequisites unavailable";
      outcome.block_new_entries=true;
      return false;
   }

   MqlTradeRequest close_request;
   MqlTradeResult close_result;
   ZeroMemory(close_request);
   ZeroMemory(close_result);

   close_request.action=TRADE_ACTION_DEAL;
   close_request.position=live_ticket;
   close_request.symbol=symbol;
   close_request.magic=magic_number;
   close_request.volume=volume;
   close_request.type=(live_type==POSITION_TYPE_BUY ?
      ORDER_TYPE_SELL : ORDER_TYPE_BUY);
   close_request.price=(live_type==POSITION_TYPE_BUY ?
      tick.bid : tick.ask);
   close_request.deviation=(ulong)MathMax(0,deviation_points);
   close_request.type_filling=filling;
   close_request.type_time=ORDER_TIME_GTC;
   close_request.comment="V29 emergency close";

   ResetLastError();
   const bool close_sent=OrderSend(close_request,close_result);
   outcome.retcode=close_result.retcode;

   // Re-read the full live inventory by stable identifier. A successful
   // send, or one failed ticket selection, is not enough to confirm closure.
   live_ticket=0;
   live_scan_reliable=true;
   const bool remains_live=V29_FindLivePositionByIdentifier(
      position_identifier,symbol,magic_number,live_ticket,live_scan_reliable);
   if(!live_scan_reliable)
   {
      outcome.block_new_entries=true;
      outcome.reason="Emergency-close result is uncertain: full position inventory could not be verified";
      return false;
   }
   double remaining_volume=0.0;
   if(remains_live)
   {
      if(live_ticket==0 || !PositionSelectByTicket(live_ticket))
      {
         outcome.block_new_entries=true;
         outcome.reason="Emergency-close inventory found a live position that cannot be selected for volume reconciliation";
         return false;
      }
      remaining_volume=PositionGetDouble(POSITION_VOLUME);
   }

   string post_close_audit_reason;
   if(!V29_ReconcilePositionCloseVolume(position_identifier,symbol,
         magic_number,position_type,initial_volume,remaining_volume,
         close_audit_start_msc,post_close_audit_reason))
   {
      outcome.block_new_entries=true;
      outcome.reason="Emergency-close result is not reconciled against server deals and residual volume: "+post_close_audit_reason;
      return false;
   }

   if(!remains_live && remaining_volume<=0.0)
   {
      outcome.emergency_close_confirmed=true;
      outcome.block_new_entries=false;
      outcome.reason="Emergency closure confirmed by full inventory scan and reconciled server deal volume: "+post_close_audit_reason;
      return true;
   }

   double remaining_sl=0.0;
   if(V28_CheckPositionProtection(live_ticket,symbol,magic_number,
                                  remaining_sl) &&
      PositionSelectByTicket(live_ticket))
   {
      const double remaining_entry=PositionGetDouble(POSITION_PRICE_OPEN);
      const bool remaining_sl_meets_intended=
         (live_type==POSITION_TYPE_BUY ?
            (remaining_sl>=intended_sl-sl_tolerance &&
             remaining_sl<remaining_entry) :
            (remaining_sl<=intended_sl+sl_tolerance &&
             remaining_sl>remaining_entry));
      if(remaining_sl_meets_intended)
      {
         outcome.protection_confirmed=true;
         outcome.reason="Emergency close incomplete; remaining volume retains intended structural SL";
         return true;
      }
   }

   outcome.block_new_entries=true;
   outcome.reason=StringFormat(
      "CRITICAL: position remains without verified SL; close_sent=%s retcode=%u error=%d. "
      "New entries must remain blocked.",
      (close_sent ? "true" : "false"),close_result.retcode,GetLastError());
   Print(outcome.reason);
   return false;
}

enum V29_IntentState
{
   V29_INTENT_PREPARED=1,
   V29_INTENT_SENT=2,
   V29_INTENT_FILLED=3,
   V29_INTENT_REJECTED=4,
   V29_INTENT_UNCERTAIN=5,
   // Durable marker written immediately before OrderSend. If the last
   // persisted state is PREPARED_SAFE, no server request was issued.
   V29_INTENT_PREPARED_SAFE=6,
   V29_INTENT_SUBMITTING=7
};

struct V29_ExecutionIntent
{
   string symbol;
   ulong setup_id;
   datetime signal_time;
   int direction;
   double volume;
   double stop_loss;
   double take_profit;
   double worst_fill_price;
   double request_price; // Exact quote submitted to OrderSend; zero only for legacy snapshots.
   double max_risk_money;
   double aggregate_cap_percent;
   int tp_mode;
   double be_trigger_r;
   bool trailing_enabled;
   double trailing_atr_multiple;
   datetime created_at;
   ulong order_ticket;
   ulong deal_ticket;
   uint retcode;
   int state;
};

string V29_IntentFileName(const string symbol,
                          const ulong setup_id,
                          const datetime signal_time)
{
   return V29_StateFileName("INTENT",symbol,
      StringFormat("%I64u_%I64d",setup_id,(long)signal_time));
}

bool V29_SaveExecutionIntent(const V29_ExecutionIntent &intent)
{
   if(intent.symbol=="" || intent.setup_id==0 || intent.signal_time<=0 ||
      (intent.direction!=1 && intent.direction!=-1) ||
      intent.volume<=0.0 || intent.stop_loss<=0.0 ||
      intent.worst_fill_price<=0.0 || intent.request_price<0.0 ||
      intent.max_risk_money<=0.0 ||
      intent.aggregate_cap_percent<=0.0 || intent.aggregate_cap_percent>100.0 ||
      intent.created_at<=0 ||
      intent.state<V29_INTENT_PREPARED ||
      intent.state>V29_INTENT_SUBMITTING)
      return false;
   const string body=StringFormat(
      "%s|%I64u|%I64d|%d|%.17g|%.17g|%.17g|%.17g|%.17g|%.17g|%.17g|%d|%.17g|%d|%.17g|%I64d|%I64u|%I64u|%u|%d",
      intent.symbol,intent.setup_id,(long)intent.signal_time,intent.direction,
      intent.volume,intent.stop_loss,intent.take_profit,
      intent.worst_fill_price,intent.request_price,intent.max_risk_money,intent.aggregate_cap_percent,
      intent.tp_mode,intent.be_trigger_r,
      (intent.trailing_enabled ? 1 : 0),intent.trailing_atr_multiple,
      (long)intent.created_at,intent.order_ticket,intent.deal_ticket,
      intent.retcode,intent.state);
   return V29_WriteAtomicRecord(V29_IntentFileName(
      intent.symbol,intent.setup_id,intent.signal_time),body);
}

int V29_LoadExecutionIntent(const string symbol,
                            const ulong setup_id,
                            const datetime signal_time,
                            V29_ExecutionIntent &intent)
{
   string body;
   const int status=V29_ReadAtomicRecord(
      V29_IntentFileName(symbol,setup_id,signal_time),body);
   if(status!=1) return status;
   string fields[];
   const int count=StringSplit(body,'|',fields);
   if((count!=19 && count!=20) || fields[0]!=symbol ||
      (ulong)StringToInteger(fields[1])!=setup_id ||
      (datetime)StringToInteger(fields[2])!=signal_time)
   {
      g_v29_persistence_corrupt=true;
      g_v29_persistence_reason="Execution-intent snapshot fields or identity are invalid";
      return -1;
   }
   const bool has_request_price=(count==20);
   intent.symbol=fields[0];
   intent.setup_id=(ulong)StringToInteger(fields[1]);
   intent.signal_time=(datetime)StringToInteger(fields[2]);
   intent.direction=(int)StringToInteger(fields[3]);
   intent.volume=StringToDouble(fields[4]);
   intent.stop_loss=StringToDouble(fields[5]);
   intent.take_profit=StringToDouble(fields[6]);
   intent.worst_fill_price=StringToDouble(fields[7]);
   intent.request_price=(has_request_price ? StringToDouble(fields[8]) : 0.0);
   const int offset=(has_request_price ? 1 : 0);
   intent.max_risk_money=StringToDouble(fields[8+offset]);
   intent.aggregate_cap_percent=StringToDouble(fields[9+offset]);
   intent.tp_mode=(int)StringToInteger(fields[10+offset]);
   intent.be_trigger_r=StringToDouble(fields[11+offset]);
   intent.trailing_enabled=(StringToInteger(fields[12+offset])!=0);
   intent.trailing_atr_multiple=StringToDouble(fields[13+offset]);
   intent.created_at=(datetime)StringToInteger(fields[14+offset]);
   intent.order_ticket=(ulong)StringToInteger(fields[15+offset]);
   intent.deal_ticket=(ulong)StringToInteger(fields[16+offset]);
   intent.retcode=(uint)StringToInteger(fields[17+offset]);
   intent.state=(int)StringToInteger(fields[18+offset]);
   if((intent.direction!=1 && intent.direction!=-1) ||
      intent.volume<=0.0 || intent.stop_loss<=0.0 ||
      intent.worst_fill_price<=0.0 || intent.request_price<0.0 ||
      intent.max_risk_money<=0.0 ||
      intent.aggregate_cap_percent<=0.0 || intent.aggregate_cap_percent>100.0 ||
      intent.created_at<=0 ||
      intent.state<V29_INTENT_PREPARED ||
      intent.state>V29_INTENT_SUBMITTING)
   {
      g_v29_persistence_corrupt=true;
      g_v29_persistence_reason="Execution-intent snapshot failed semantic validation";
      return -1;
   }
   return 1;
}

bool V29_AddUniqueIntentOrder(const ulong ticket,
                              ulong &candidate_orders[],
                              int &candidate_count)
{
   if(ticket==0) return true;
   for(int i=0;i<candidate_count;i++)
      if(candidate_orders[i]==ticket) return true;
   if(candidate_count>=8) return false;
   if(ArrayResize(candidate_orders,candidate_count+1)!=candidate_count+1)
      return false;
   candidate_orders[candidate_count++]=ticket;
   return true;
}

bool V29_IntentOrderFieldsMatch(const double volume,
                                  const double order_price,
                                  const double stop_loss,
                                  const double take_profit,
                                  const string comment,
                                  const datetime setup_time,
                                  const V29_ExecutionIntent &intent,
                                  const string expected_comment,
                                  const datetime from_time)
{
   if(setup_time<from_time || setup_time>TimeCurrent())
      return false;
   if(comment==expected_comment)
      return true;

   // A changed broker comment is accepted only when the persisted request
   // quote and every independent order attribute identify this intent.
   if(intent.request_price<=0.0 || volume<=0.0 || order_price<=0.0 ||
      stop_loss<=0.0 || take_profit<=0.0)
      return false;
   const double point=SymbolInfoDouble(intent.symbol,SYMBOL_POINT);
   const double tick_size=SymbolInfoDouble(intent.symbol,SYMBOL_TRADE_TICK_SIZE);
   const double volume_step=SymbolInfoDouble(intent.symbol,SYMBOL_VOLUME_STEP);
   if(point<=0.0 || volume_step<=0.0)
      return false;
   const double price_tolerance=MathMax(point*2.0,tick_size*2.0);
   const double volume_tolerance=MathMax(volume_step*0.5,1.0e-8);
   const bool price_within_authorized_range=
      (intent.direction==1 ?
         (order_price>=intent.request_price-price_tolerance &&
          order_price<=intent.worst_fill_price+price_tolerance) :
         (order_price<=intent.request_price+price_tolerance &&
          order_price>=intent.worst_fill_price-price_tolerance));
   if(MathAbs(volume-intent.volume)>volume_tolerance ||
      !price_within_authorized_range ||
      MathAbs(stop_loss-intent.stop_loss)>price_tolerance ||
      MathAbs(take_profit-intent.take_profit)>price_tolerance)
      return false;
   return true;
}

bool V29_HistoryOrderMatchesIntent(const ulong ticket,
                                   const V29_ExecutionIntent &intent,
                                   const string expected_comment,
                                   const datetime from_time)
{
   if(ticket==0 ||
      (ulong)HistoryOrderGetInteger(ticket,ORDER_MAGIC)!=EA_MAGIC_NUMBER ||
      HistoryOrderGetString(ticket,ORDER_SYMBOL)!=intent.symbol ||
      (ENUM_ORDER_TYPE)HistoryOrderGetInteger(ticket,ORDER_TYPE)!=
         (intent.direction==1 ? ORDER_TYPE_BUY : ORDER_TYPE_SELL))
      return false;
   return V29_IntentOrderFieldsMatch(
      HistoryOrderGetDouble(ticket,ORDER_VOLUME_INITIAL),
      HistoryOrderGetDouble(ticket,ORDER_PRICE_OPEN),
      HistoryOrderGetDouble(ticket,ORDER_SL),
      HistoryOrderGetDouble(ticket,ORDER_TP),
      HistoryOrderGetString(ticket,ORDER_COMMENT),
      (datetime)HistoryOrderGetInteger(ticket,ORDER_TIME_SETUP),
      intent,expected_comment,from_time);
}

// Rebuild a lost/corrupt intent only from one unique server order whose
// exact V29 comment embeds the M5 setup ID and signal timestamp. A broad
// symbol/magic/time match is deliberately insufficient for reconstruction.
bool V29_RebuildExecutionIntentFromServer(const string symbol,
                                          const ulong setup_id,
                                          const datetime signal_time,
                                          const int direction,
                                          const double aggregate_cap_percent,
                                          const int tp_mode,
                                          const double be_trigger_r,
                                          const bool trailing_enabled,
                                          const double trailing_atr_multiple,
                                          V29_ExecutionIntent &intent)
{
   const datetime now=TimeCurrent();
   const datetime from_time=signal_time-30;
   if(symbol=="" || setup_id==0 || signal_time<=0 || now<=0 ||
      from_time<=0 || (direction!=1 && direction!=-1) ||
      aggregate_cap_percent<=0.0 || aggregate_cap_percent>100.0 ||
      !HistorySelect(from_time,now))
      return false;

   const ENUM_ORDER_TYPE wanted=(direction==1 ? ORDER_TYPE_BUY : ORDER_TYPE_SELL);
   const string expected_comment=StringFormat("V29%I64u%I64d",
      setup_id,(long)signal_time);
   ulong candidates[];
   ArrayResize(candidates,0);
   int candidate_count=0;

   // Exact comment + symbol + Magic + direction + time. No heuristic fallback.
   for(int i=0;i<OrdersTotal();i++)
   {
      const ulong ticket=OrderGetTicket(i);
      if(ticket==0) return false;
      if((ulong)OrderGetInteger(ORDER_MAGIC)!=EA_MAGIC_NUMBER ||
         OrderGetString(ORDER_SYMBOL)!=symbol ||
         (ENUM_ORDER_TYPE)OrderGetInteger(ORDER_TYPE)!=wanted ||
         OrderGetString(ORDER_COMMENT)!=expected_comment)
         continue;
      const datetime order_time=(datetime)OrderGetInteger(ORDER_TIME_SETUP);
      if(order_time<from_time || order_time>now ||
         !V29_AddUniqueIntentOrder(ticket,candidates,candidate_count))
         return false;
   }

   for(int i=0;i<HistoryOrdersTotal();i++)
   {
      const ulong ticket=HistoryOrderGetTicket(i);
      if(ticket==0) return false;
      if((ulong)HistoryOrderGetInteger(ticket,ORDER_MAGIC)!=EA_MAGIC_NUMBER ||
         HistoryOrderGetString(ticket,ORDER_SYMBOL)!=symbol ||
         (ENUM_ORDER_TYPE)HistoryOrderGetInteger(ticket,ORDER_TYPE)!=wanted ||
         HistoryOrderGetString(ticket,ORDER_COMMENT)!=expected_comment)
         continue;
      const datetime order_time=(datetime)HistoryOrderGetInteger(ticket,ORDER_TIME_SETUP);
      if(order_time<from_time || order_time>now ||
         !V29_AddUniqueIntentOrder(ticket,candidates,candidate_count))
         return false;
   }

   if(candidate_count!=1)
      return false;

   const ulong order_ticket=candidates[0];
   double volume=0.0,price=0.0,sl=0.0,tp=0.0;
   datetime order_time=0;
   if(OrderSelect(order_ticket))
   {
      volume=OrderGetDouble(ORDER_VOLUME_INITIAL);
      price=OrderGetDouble(ORDER_PRICE_OPEN);
      sl=OrderGetDouble(ORDER_SL);
      tp=OrderGetDouble(ORDER_TP);
      order_time=(datetime)OrderGetInteger(ORDER_TIME_SETUP);
   }
   else if(HistoryOrderSelect(order_ticket))
   {
      volume=HistoryOrderGetDouble(order_ticket,ORDER_VOLUME_INITIAL);
      price=HistoryOrderGetDouble(order_ticket,ORDER_PRICE_OPEN);
      sl=HistoryOrderGetDouble(order_ticket,ORDER_SL);
      tp=HistoryOrderGetDouble(order_ticket,ORDER_TP);
      order_time=(datetime)HistoryOrderGetInteger(order_ticket,ORDER_TIME_SETUP);
   }
   else
      return false;

   if(volume<=0.0 || price<=0.0 || sl<=0.0 || order_time<from_time ||
      (direction==1 && sl>=price) || (direction==-1 && sl<=price))
      return false;

   double pnl_at_sl=0.0;
   if(!OrderCalcProfit(wanted,symbol,volume,price,sl,pnl_at_sl) ||
      pnl_at_sl>=0.0 || !MathIsValidNumber(pnl_at_sl))
      return false;

   intent.symbol=symbol;
   intent.setup_id=setup_id;
   intent.signal_time=signal_time;
   intent.direction=direction;
   intent.volume=volume;
   intent.stop_loss=sl;
   intent.take_profit=tp;
   intent.worst_fill_price=price;
   intent.request_price=price;
   intent.max_risk_money=MathAbs(pnl_at_sl);
   intent.aggregate_cap_percent=aggregate_cap_percent;
   intent.tp_mode=tp_mode;
   intent.be_trigger_r=be_trigger_r;
   intent.trailing_enabled=trailing_enabled;
   intent.trailing_atr_multiple=trailing_atr_multiple;
   intent.created_at=order_time;
   intent.order_ticket=order_ticket;
   intent.deal_ticket=0;
   intent.retcode=0;
   intent.state=V29_INTENT_SUBMITTING;

   // Restore one matching opening deal when present; absence is resolved by
   // the normal order/deal/position reconciler, never treated as a rejection.
   for(int i=0;i<HistoryDealsTotal();i++)
   {
      const ulong deal=HistoryDealGetTicket(i);
      if(deal==0) return false;
      if((ulong)HistoryDealGetInteger(deal,DEAL_ORDER)==order_ticket &&
         (ulong)HistoryDealGetInteger(deal,DEAL_MAGIC)==EA_MAGIC_NUMBER &&
         HistoryDealGetString(deal,DEAL_SYMBOL)==symbol &&
         (ENUM_DEAL_TYPE)HistoryDealGetInteger(deal,DEAL_TYPE)==
            (direction==1 ? DEAL_TYPE_BUY : DEAL_TYPE_SELL))
      {
         intent.deal_ticket=deal;
         break;
      }
   }
   return true;
}

bool V29_FindOrderForIntent(V29_ExecutionIntent &intent)
{
   const datetime from_time=intent.created_at-30;
   const datetime now=TimeCurrent();
   if(now<=0 || from_time<=0 || !HistorySelect(from_time,now))
      return false;
   const ENUM_ORDER_TYPE wanted=(intent.direction==1 ?
      ORDER_TYPE_BUY : ORDER_TYPE_SELL);
   const ENUM_DEAL_TYPE wanted_deal=(intent.direction==1 ?
      DEAL_TYPE_BUY : DEAL_TYPE_SELL);
   const ENUM_POSITION_TYPE wanted_position=(intent.direction==1 ?
      POSITION_TYPE_BUY : POSITION_TYPE_SELL);
   const string expected_comment=StringFormat("V29%I64u%I64d",
      intent.setup_id,(long)intent.signal_time);
   ulong candidate_orders[];
   ArrayResize(candidate_orders,0);
   int candidate_count=0;

   // Active orders: exact comment OR a strict multi-field fallback.
   for(int i=0;i<OrdersTotal();i++)
   {
      const ulong ticket=OrderGetTicket(i);
      if(ticket==0) return false;
      if((ulong)OrderGetInteger(ORDER_MAGIC)!=EA_MAGIC_NUMBER ||
         OrderGetString(ORDER_SYMBOL)!=intent.symbol ||
         (ENUM_ORDER_TYPE)OrderGetInteger(ORDER_TYPE)!=wanted)
         continue;
      if(!V29_IntentOrderFieldsMatch(
         OrderGetDouble(ORDER_VOLUME_INITIAL),
         OrderGetDouble(ORDER_PRICE_OPEN),
         OrderGetDouble(ORDER_SL),OrderGetDouble(ORDER_TP),
         OrderGetString(ORDER_COMMENT),
         (datetime)OrderGetInteger(ORDER_TIME_SETUP),
         intent,expected_comment,from_time))
         continue;
      if(!V29_AddUniqueIntentOrder(ticket,candidate_orders,candidate_count))
         return false;
   }

   // Historical orders are the primary recovery path after a completed fill.
   for(int i=0;i<HistoryOrdersTotal();i++)
   {
      const ulong ticket=HistoryOrderGetTicket(i);
      if(ticket==0) return false;
      if(!V29_HistoryOrderMatchesIntent(
         ticket,intent,expected_comment,from_time))
         continue;
      if(!V29_AddUniqueIntentOrder(ticket,candidate_orders,candidate_count))
         return false;
   }

   // A deal can identify its parent order even if its own comment was changed.
   for(int i=0;i<HistoryDealsTotal();i++)
   {
      const ulong deal=HistoryDealGetTicket(i);
      if(deal==0) return false;
      if((ulong)HistoryDealGetInteger(deal,DEAL_MAGIC)!=EA_MAGIC_NUMBER ||
         HistoryDealGetString(deal,DEAL_SYMBOL)!=intent.symbol ||
         (ENUM_DEAL_TYPE)HistoryDealGetInteger(deal,DEAL_TYPE)!=wanted_deal ||
         (datetime)HistoryDealGetInteger(deal,DEAL_TIME)<from_time)
         continue;
      const ulong order=(ulong)HistoryDealGetInteger(deal,DEAL_ORDER);
      if(order==0 || !HistoryOrderSelect(order))
         return false;
      if(!V29_HistoryOrderMatchesIntent(
         order,intent,expected_comment,from_time))
         continue;
      if(!V29_AddUniqueIntentOrder(order,candidate_orders,candidate_count))
         return false;
   }

   // A live position is linked through its opening deals and their parent orders.
   for(int i=0;i<PositionsTotal();i++)
   {
      const ulong position_ticket=PositionGetTicket(i);
      if(position_ticket==0) return false;
      if((ulong)PositionGetInteger(POSITION_MAGIC)!=EA_MAGIC_NUMBER ||
         PositionGetString(POSITION_SYMBOL)!=intent.symbol ||
         (ENUM_POSITION_TYPE)PositionGetInteger(POSITION_TYPE)!=wanted_position ||
         (datetime)PositionGetInteger(POSITION_TIME)<from_time)
         continue;
      const ulong position_id=(ulong)PositionGetInteger(POSITION_IDENTIFIER);
      if(position_id==0 || !HistorySelectByPosition(position_id))
         return false;
      for(int j=0;j<HistoryDealsTotal();j++)
      {
         const ulong deal=HistoryDealGetTicket(j);
         if(deal==0) return false;
         if((ulong)HistoryDealGetInteger(deal,DEAL_MAGIC)!=EA_MAGIC_NUMBER ||
            HistoryDealGetString(deal,DEAL_SYMBOL)!=intent.symbol ||
            (ENUM_DEAL_TYPE)HistoryDealGetInteger(deal,DEAL_TYPE)!=wanted_deal ||
            (ulong)HistoryDealGetInteger(deal,DEAL_POSITION_ID)!=position_id)
            continue;
         const ulong order=(ulong)HistoryDealGetInteger(deal,DEAL_ORDER);
         if(order==0 || !HistoryOrderSelect(order))
            return false;
         if(!V29_HistoryOrderMatchesIntent(
            order,intent,expected_comment,from_time))
            continue;
         if(!V29_AddUniqueIntentOrder(order,candidate_orders,candidate_count))
            return false;
      }
   }

   if(candidate_count!=1)
      return false;
   intent.order_ticket=candidate_orders[0];

   // Restore the full history window after HistorySelectByPosition calls.
   if(!HistorySelect(from_time,now))
      return false;
   for(int i=0;i<HistoryDealsTotal();i++)
   {
      const ulong deal=HistoryDealGetTicket(i);
      if(deal==0) return false;
      if((ulong)HistoryDealGetInteger(deal,DEAL_ORDER)==intent.order_ticket &&
         (ulong)HistoryDealGetInteger(deal,DEAL_MAGIC)==EA_MAGIC_NUMBER &&
         HistoryDealGetString(deal,DEAL_SYMBOL)==intent.symbol &&
         (ENUM_DEAL_TYPE)HistoryDealGetInteger(deal,DEAL_TYPE)==wanted_deal)
      {
         intent.deal_ticket=deal;
         break;
      }
   }
   return true;
}

// Send a market order only after all upstream checks and while the
// caller owns the shared entry lock. This function never releases it.
// Close a position by ticket and verify that the server removed it.
// Used only when the actual fill exceeds the pre-authorized risk budget.
bool V28_ForceClosePosition(const ulong position_ticket,
                            const string symbol,
                            const ulong magic_number,
                            const int deviation_points,
                            string &reason)
{
   reason="";
   if(position_ticket==0 || !PositionSelectByTicket(position_ticket) ||
      PositionGetString(POSITION_SYMBOL)!=symbol ||
      (ulong)PositionGetInteger(POSITION_MAGIC)!=magic_number)
   {
      reason="Position identity unavailable for emergency risk close";
      return false;
   }

   const ulong position_identifier=(ulong)PositionGetInteger(POSITION_IDENTIFIER);
   if(position_identifier==0)
   {
      reason="Position identifier unavailable for emergency-close verification";
      return false;
   }
   const double volume=PositionGetDouble(POSITION_VOLUME);
   const ENUM_POSITION_TYPE type=(ENUM_POSITION_TYPE)
      PositionGetInteger(POSITION_TYPE);
   MqlTick tick;
   ENUM_ORDER_TYPE_FILLING filling;
   if(volume<=0.0 || !SymbolInfoTick(symbol,tick) ||
      tick.bid<=0.0 || tick.ask<=0.0 || tick.time_msc<=0 ||
      !V28_SelectFillingPolicy(symbol,filling))
   {
      reason="Emergency risk close prerequisites unavailable";
      return false;
   }
   const long close_audit_start_msc=tick.time_msc;

   MqlTradeRequest request;
   MqlTradeResult result;
   ZeroMemory(request);
   ZeroMemory(result);
   request.action=TRADE_ACTION_DEAL;
   request.position=position_ticket;
   request.symbol=symbol;
   request.magic=magic_number;
   request.volume=volume;
   request.type=(type==POSITION_TYPE_BUY ? ORDER_TYPE_SELL : ORDER_TYPE_BUY);
   request.price=(type==POSITION_TYPE_BUY ? tick.bid : tick.ask);
   request.deviation=(ulong)MathMax(0,deviation_points);
   request.type_filling=filling;
   request.type_time=ORDER_TIME_GTC;
   request.comment="V29 risk-overrun close";

   ResetLastError();
   const bool sent=OrderSend(request,result);
   ulong live_ticket=0;
   bool scan_reliable=true;
   const bool remains_live=V29_FindLivePositionByIdentifier(
      position_identifier,symbol,magic_number,live_ticket,scan_reliable);
   if(!scan_reliable)
   {
      reason="Risk-overrun emergency close result uncertain: live inventory scan failed";
      return false;
   }
   double remaining_volume=0.0;
   if(remains_live)
   {
      if(live_ticket==0 || !PositionSelectByTicket(live_ticket))
      {
         reason="Risk-overrun close inventory found a position that cannot be selected";
         return false;
      }
      remaining_volume=PositionGetDouble(POSITION_VOLUME);
   }
   string close_audit_reason;
   if(!V29_ReconcilePositionCloseVolume(position_identifier,symbol,
         magic_number,type,volume,remaining_volume,
         close_audit_start_msc,close_audit_reason))
   {
      reason="Risk-overrun close volume is not reconciled: "+close_audit_reason;
      return false;
   }
   if(!remains_live && remaining_volume<=0.0)
   {
      reason="Risk-overrun position fully closed and deal volume reconciled: "+close_audit_reason;
      return true;
   }

   reason=StringFormat(
      "Risk-overrun emergency close incomplete; remaining=%.8f sent=%s retcode=%u error=%d | %s",
      remaining_volume,(sent ? "true" : "false"),result.retcode,
      GetLastError(),close_audit_reason);
   return false;
}

bool V28_SendProtectedMarketOrder(const string symbol,
                                  const ENUM_ORDER_TYPE order_type,
                                  const double volume,
                                  const double stop_loss,
                                  const double take_profit,
                                  const double worst_fill_price,
                                  const double max_risk_money,
                                  const double aggregate_cap_percent,
                                  const ulong magic_number,
                                  const int deviation_points,
                                  const ulong setup_id,
                                  const datetime signal_time,
                                  const int tp_mode,
                                  const double be_trigger_r,
                                  const bool trailing_enabled,
                                  const double trailing_atr_multiple,
                                  V28_TradeExecutionResult &outcome)
{
   outcome.request_checked=false;
   outcome.request_sent=false;
   outcome.execution_reliable=false;
   outcome.protection_confirmed=false;
   outcome.emergency_close_confirmed=false;
   outcome.block_new_entries=false;
   outcome.retcode=0;
   outcome.order_ticket=0;
   outcome.deal_ticket=0;
   outcome.position_ticket=0;
   outcome.position_count=0;
   ArrayInitialize(outcome.position_tickets,0);
   ArrayInitialize(outcome.position_identifiers,0);
   outcome.filled_volume=0.0;
   outcome.average_fill_price=0.0;
   outcome.reason="Execution not started";

   if(symbol=="" || volume<=0.0 || stop_loss<=0.0 ||
      magic_number==0 || setup_id==0 || signal_time<=0 || max_risk_money<=0.0 ||
      aggregate_cap_percent<=0.0 || aggregate_cap_percent>100.0 ||
      (order_type!=ORDER_TYPE_BUY && order_type!=ORDER_TYPE_SELL))
   {
      outcome.reason="Invalid order parameters";
      return false;
   }

   string stop_reason;
   MqlTick tick;
   if(!SymbolInfoTick(symbol,tick) || tick.bid<=0.0 || tick.ask<=0.0)
   {
      outcome.reason="No valid quote at order submission";
      return false;
   }

   const double point=SymbolInfoDouble(symbol,SYMBOL_POINT);
   const double allowed_deviation=(double)MathMax(0,deviation_points);
   if(point<=0.0 || worst_fill_price<=0.0 ||
      (order_type==ORDER_TYPE_BUY &&
       tick.ask+allowed_deviation*point>worst_fill_price+point*0.1) ||
      (order_type==ORDER_TYPE_SELL &&
       tick.bid-allowed_deviation*point<worst_fill_price-point*0.1))
   {
      outcome.reason="Quote moved beyond the risk-sized worst-fill price; no late entry";
      return false;
   }

   ENUM_ORDER_TYPE_FILLING filling;
   if(!V28_SelectFillingPolicy(symbol,filling))
   {
      outcome.reason="No supported filling policy for this symbol";
      return false;
   }

   // Validate broker distance against the same fresh quote used to build
   // the request, then OrderCheck and OrderSend use that unchanged price.
   if(!V28_CheckBrokerStopDistance(symbol,order_type,stop_loss,stop_reason))
   {
      outcome.reason=stop_reason;
      return false;
   }

   MqlTradeRequest request;
   MqlTradeCheckResult check;
   MqlTradeResult result;
   ZeroMemory(request);
   ZeroMemory(check);
   ZeroMemory(result);

   request.action=TRADE_ACTION_DEAL;
   request.symbol=symbol;
   request.magic=magic_number;
   request.volume=volume;
   request.type=order_type;
   request.price=(order_type==ORDER_TYPE_BUY ? tick.ask : tick.bid);
   request.sl=stop_loss;
   request.tp=take_profit;
   request.deviation=(ulong)MathMax(0,deviation_points);
   request.type_filling=filling;
   request.type_time=ORDER_TIME_GTC;
   request.comment=StringFormat("V29%I64u%I64d",setup_id,(long)signal_time);

   ResetLastError();
   if(!OrderCheck(request,check) ||
      check.retcode!=TRADE_RETCODE_DONE)
   {
      outcome.reason=StringFormat(
         "OrderCheck rejected request: retcode=%u comment=%s error=%d",
         check.retcode,check.comment,GetLastError());
      outcome.retcode=check.retcode;
      return false;
   }
   outcome.request_checked=true;

   V29_ExecutionIntent intent;
   intent.symbol=symbol;
   intent.setup_id=setup_id;
   intent.signal_time=signal_time;
   intent.direction=(order_type==ORDER_TYPE_BUY ? 1 : -1);
   intent.volume=volume;
   intent.stop_loss=stop_loss;
   intent.take_profit=take_profit;
   intent.worst_fill_price=worst_fill_price;
   intent.request_price=request.price;
   intent.max_risk_money=max_risk_money;
   intent.aggregate_cap_percent=aggregate_cap_percent;
   intent.tp_mode=tp_mode;
   intent.be_trigger_r=be_trigger_r;
   intent.trailing_enabled=trailing_enabled;
   intent.trailing_atr_multiple=trailing_atr_multiple;
   intent.created_at=TimeCurrent();
   intent.order_ticket=0;
   intent.deal_ticket=0;
   intent.retcode=0;
   intent.state=V29_INTENT_PREPARED_SAFE;
   if(!V29_SaveExecutionIntent(intent))
   {
      outcome.reason="Could not refresh the already prepared execution intent; OrderSend was not called";
      outcome.block_new_entries=false;
      return false;
   }

   // Persist a second phase marker before OrderSend. PREPARED_SAFE means
   // no request has been issued; SUBMITTING means the request may be sent,
   // so a restart must reconcile with the trade server before retrying.
   intent.state=V29_INTENT_SUBMITTING;
   if(!V29_SaveExecutionIntent(intent))
   {
      outcome.reason="Could not persist SUBMITTING marker; OrderSend was not called";
      outcome.block_new_entries=false;
      return false;
   }

   // Keep the exact checked quote in the request. Refreshing it after
   // OrderCheck would invalidate the check and reset the deviation anchor.
   // From this point onward, a transport failure may leave the server
   // outcome uncertain; keep the symbol entry gate closed until reconciled.
   outcome.block_new_entries=true;
   ResetLastError();
   const bool sent=OrderSend(request,result);
   outcome.request_sent=sent;
   outcome.retcode=result.retcode;
   outcome.order_ticket=result.order;
   outcome.deal_ticket=result.deal;
   intent.order_ticket=result.order;
   intent.deal_ticket=result.deal;
   intent.retcode=result.retcode;
   intent.state=(!sent || result.retcode==TRADE_RETCODE_TIMEOUT ||
                 result.retcode==TRADE_RETCODE_CONNECTION ?
                    V29_INTENT_UNCERTAIN : V29_INTENT_SENT);
   if(sent && result.retcode!=TRADE_RETCODE_DONE &&
      result.retcode!=TRADE_RETCODE_DONE_PARTIAL &&
      result.retcode!=TRADE_RETCODE_PLACED &&
      result.retcode!=TRADE_RETCODE_TIMEOUT &&
      result.retcode!=TRADE_RETCODE_CONNECTION)
      intent.state=V29_INTENT_REJECTED;
   if(!V29_SaveExecutionIntent(intent))
   {
      outcome.reason="OrderSend returned, but execution tickets could not be persisted; reconciliation required";
      outcome.block_new_entries=true;
      return false;
   }

   if(!sent || (result.retcode!=TRADE_RETCODE_DONE &&
                result.retcode!=TRADE_RETCODE_DONE_PARTIAL &&
                result.retcode!=TRADE_RETCODE_PLACED))
   {
      // A clear server rejection is safe to retry only with a fresh
      // signal. Timeout/connection failures remain uncertain.
      if(sent && result.retcode!=TRADE_RETCODE_TIMEOUT &&
         result.retcode!=TRADE_RETCODE_CONNECTION)
         outcome.block_new_entries=false;
      outcome.reason=StringFormat(
         "OrderSend not accepted: retcode=%u comment=%s error=%d",
         result.retcode,result.comment,GetLastError());
      return false;
   }

   V28_ExecutionSnapshot execution;
   if(!V28_ReconcileOrder(result.order,result.deal,symbol,
                          magic_number,execution) ||
      !execution.reliable)
   {
      intent.state=V29_INTENT_UNCERTAIN;
      V29_SaveExecutionIntent(intent);
      outcome.reason="Execution reconciliation uncertain: "+execution.reason;
      outcome.block_new_entries=true;
      return false;
   }

   const bool active_order_state=
      (execution.server_order_state==ORDER_STATE_STARTED ||
       execution.server_order_state==ORDER_STATE_PLACED ||
       execution.server_order_state==ORDER_STATE_PARTIAL ||
       execution.server_order_state==ORDER_STATE_REQUEST_ADD ||
       execution.server_order_state==ORDER_STATE_REQUEST_MODIFY ||
       execution.server_order_state==ORDER_STATE_REQUEST_CANCEL);
   const double request_volume_tolerance=MathMax(
      SymbolInfoDouble(symbol,SYMBOL_VOLUME_STEP)*0.5,0.0000001);
   if(active_order_state &&
      MathAbs(execution.requested_volume-intent.volume)>
         request_volume_tolerance)
   {
      intent.state=V29_INTENT_UNCERTAIN;
      V29_SaveExecutionIntent(intent);
      outcome.reason="Active server order requested volume conflicts with the durable V29 execution intent";
      outcome.execution_reliable=false;
      outcome.block_new_entries=true;
      return false;
   }

   outcome.execution_reliable=true;
   outcome.filled_volume=execution.filled_volume;
   outcome.average_fill_price=execution.average_fill_price;

   const bool partial_remainder_pending=
      (execution.state==V28_EXEC_PARTIAL &&
       execution.server_order_state==ORDER_STATE_PARTIAL &&
       execution.remaining_volume>
          MathMax(SymbolInfoDouble(symbol,SYMBOL_VOLUME_STEP),0.00000001)*0.5);

   if(execution.state==V28_EXEC_REJECTED ||
      execution.state==V28_EXEC_CANCELLED ||
      execution.state==V28_EXEC_PENDING)
   {
      intent.state=(execution.state==V28_EXEC_PENDING ? V29_INTENT_SENT : V29_INTENT_REJECTED);
      V29_SaveExecutionIntent(intent);
      outcome.reason="No confirmed market fill: "+execution.reason;
      outcome.block_new_entries=(execution.state==V28_EXEC_PENDING);
      return false;
   }

   if(execution.state!=V28_EXEC_FILLED &&
      execution.state!=V28_EXEC_PARTIAL)
   {
      intent.state=V29_INTENT_UNCERTAIN;
      V29_SaveExecutionIntent(intent);
      outcome.reason="Unexpected execution state; entries blocked";
      outcome.block_new_entries=true;
      return false;
   }

   if(execution.live_position_count<=0)
   {
      // A reliable server fill can already be closed by SL/TP/manual action
      // before the immediate position scan. A completed fill is not uncertain
      // merely because no live position remains; a partial server remainder is.
      if(execution.filled_volume>0.0 && !partial_remainder_pending)
      {
         intent.state=V29_INTENT_FILLED;
         if(!V29_SaveExecutionIntent(intent))
         {
            outcome.reason="Confirmed fill has no live position, but FILLED state could not be persisted";
            outcome.block_new_entries=true;
            return false;
         }
         outcome.emergency_close_confirmed=true;
         outcome.reason="Server-confirmed fill already closed; no live position or pending remainder remains";
         outcome.block_new_entries=false;
         return false;
      }
      intent.state=V29_INTENT_UNCERTAIN;
      V29_SaveExecutionIntent(intent);
      outcome.reason="Fill reported but no live position can be reconciled while execution remains incomplete";
      outcome.block_new_entries=true;
      return false;
   }

   double execution_actual_risk=0.0;
   for(int p=0;p<execution.live_position_count;p++)
   {
      const ulong ticket=execution.live_position_tickets[p];
      if(ticket==0 || !PositionSelectByTicket(ticket))
      {
         intent.state=V29_INTENT_UNCERTAIN;
         V29_SaveExecutionIntent(intent);
         outcome.reason="One of the filled positions disappeared before protection";
         outcome.block_new_entries=true;
         return false;
      }
      const ulong identifier=(ulong)PositionGetInteger(POSITION_IDENTIFIER);
      if(identifier==0 ||
         PositionGetString(POSITION_SYMBOL)!=symbol ||
         (ulong)PositionGetInteger(POSITION_MAGIC)!=magic_number)
      {
         intent.state=V29_INTENT_UNCERTAIN;
         V29_SaveExecutionIntent(intent);
         outcome.reason="A reconciled position failed symbol, magic or identifier validation";
         outcome.block_new_entries=true;
         return false;
      }

      V28_TradeExecutionResult protection;
      if(!V28_ProtectOrEmergencyClose(ticket,symbol,magic_number,
                                      stop_loss,deviation_points,protection))
      {
         intent.state=V29_INTENT_UNCERTAIN;
         V29_SaveExecutionIntent(intent);
         outcome.reason="A position could not be protected: "+protection.reason;
         // The current signal remains unresolved and is reconciled separately.
         // A failed repair/emergency close must not create a terminal-wide lock.
         outcome.execution_reliable=false;
         outcome.block_new_entries=false;
         return false;
      }
      if(protection.emergency_close_confirmed)
         continue;
      if(!PositionSelectByTicket(ticket))
      {
         intent.state=V29_INTENT_UNCERTAIN;
         V29_SaveExecutionIntent(intent);
         outcome.reason="A position disappeared after protection verification";
         outcome.block_new_entries=true;
         return false;
      }

      const ENUM_POSITION_TYPE live_type=(ENUM_POSITION_TYPE)
         PositionGetInteger(POSITION_TYPE);
      const ENUM_ORDER_TYPE live_order_type=(live_type==POSITION_TYPE_BUY ?
         ORDER_TYPE_BUY : ORDER_TYPE_SELL);
      const double live_volume=PositionGetDouble(POSITION_VOLUME);
      const double live_entry=PositionGetDouble(POSITION_PRICE_OPEN);
      const double live_sl=PositionGetDouble(POSITION_SL);
      double live_pnl_at_sl=0.0;
      if(live_volume<=0.0 || live_entry<=0.0 || live_sl<=0.0 ||
         !OrderCalcProfit(live_order_type,symbol,live_volume,
                          live_entry,live_sl,live_pnl_at_sl))
      {
         outcome.reason="Actual risk for one filled position could not be calculated; entries blocked";
         outcome.block_new_entries=true;
         return false;
      }
      const bool live_sl_wrong_side=
         (live_type==POSITION_TYPE_BUY && live_sl>=live_entry) ||
         (live_type==POSITION_TYPE_SELL && live_sl<=live_entry);
      if(live_sl_wrong_side)
      {
         outcome.reason="One filled position has a stop loss on the wrong side of its entry";
         outcome.block_new_entries=true;
         return false;
      }
      execution_actual_risk+=MathMax(0.0,-live_pnl_at_sl);
      const int slot=outcome.position_count;
      if(slot>=V28_MAX_EXECUTION_POSITIONS)
      {
         outcome.reason="Execution position result exceeds bounded capacity";
         outcome.block_new_entries=true;
         return false;
      }
      outcome.position_tickets[slot]=ticket;
      outcome.position_identifiers[slot]=identifier;
      outcome.position_count++;
   }
   outcome.position_ticket=(outcome.position_count>0 ?
      outcome.position_tickets[0] : 0);
   outcome.protection_confirmed=(outcome.position_count>0);

   // max_risk_money is the normal sizing reference, not an individual
   // hard cap. A broker-minimum lot may exceed it when the aggregate V29
   // ceiling still permits the exposure. The caller checks the complete
   // account inventory against aggregate_cap_percent and max positions.
   PrintFormat("V29 PER-ORDER RISK INFO | actual=%.2f | sizing_reference=%.2f | aggregate_limit=%.2f%% | no individual hard-cap rejection",
      execution_actual_risk,max_risk_money,aggregate_cap_percent);

   if(outcome.position_count<=0)
   {
      bool all_closed=true;
      string close_reasons="";
      for(int p=0;p<outcome.position_count;p++)
      {
         string close_reason;
         if(!V28_ForceClosePosition(outcome.position_tickets[p],symbol,
               magic_number,deviation_points,close_reason))
         {
            all_closed=false;
            close_reasons+=" | "+close_reason;
         }
      }
      outcome.emergency_close_confirmed=all_closed;
      if(all_closed && partial_remainder_pending)
      {
         outcome.block_new_entries=true;
         intent.state=V29_INTENT_UNCERTAIN;
         V29_SaveExecutionIntent(intent);
         outcome.reason="Current partial-fill positions were closed, but the server order still has an unfilled remainder; new entries remain blocked";
         return false;
      }
      outcome.block_new_entries=!all_closed;
      // The server already confirmed a positive fill. Closing every
      // resulting position for risk/protection reasons does not turn that
      // historical execution into a rejection.
      intent.state=(all_closed && execution.filled_volume>0.0 &&
                    !partial_remainder_pending ?
                       V29_INTENT_FILLED : V29_INTENT_UNCERTAIN);
      if(!V29_SaveExecutionIntent(intent))
      {
         outcome.block_new_entries=true;
         outcome.reason="Emergency-close outcome is known, but execution intent could not be persisted; reconciliation required";
         return false;
      }
      outcome.reason=StringFormat(
         "Server fill confirmed but no live protected position remains after protection/close processing (measured order risk=%.2f; sizing reference=%.2f). %s",
         execution_actual_risk,max_risk_money,close_reasons);
      return false;
   }

   if(partial_remainder_pending)
   {
      intent.state=V29_INTENT_UNCERTAIN;
      V29_SaveExecutionIntent(intent);
      outcome.reason="Partial fill is protected, but the server order still has an unfilled remainder; new entries blocked";
      outcome.block_new_entries=true;
      return false;
   }

   intent.state=V29_INTENT_FILLED;
   if(!V29_SaveExecutionIntent(intent))
   {
      outcome.reason="Position is protected, but final execution-intent state could not be persisted";
      outcome.block_new_entries=true;
      return false;
   }
   outcome.reason=(execution.state==V28_EXEC_PARTIAL ?
      "Partial fill reconciled; remaining position protection verified" :
      "Full fill reconciled; server-side SL protection verified");
   outcome.block_new_entries=false;
   return true;
}

// Run on initialization, ticks and trade-transaction callbacks.
// Any EA-owned live position without a valid server-side SL is closed.
// Existing positions with valid SL continue to be managed normally.
bool V28_SafetySweepUnprotectedPositions(const ulong magic_number,
                                         const int deviation_points)
{
   if(magic_number==0) return false;
   bool all_safe=true;

   for(int i=PositionsTotal()-1;i>=0;i--)
   {
      const ulong ticket=PositionGetTicket(i);
      if(ticket==0)
      {
         all_safe=false;
         continue;
      }

      if((ulong)PositionGetInteger(POSITION_MAGIC)!=magic_number)
         continue;

      const string symbol=PositionGetString(POSITION_SYMBOL);
      double observed_sl=0.0;
      if(V28_CheckPositionProtection(ticket,symbol,magic_number,observed_sl))
         continue;

      V28_TradeExecutionResult emergency;
      emergency.block_new_entries=true;
      if(!V28_ProtectOrEmergencyClose(ticket,symbol,magic_number,0.0,
                                      deviation_points,emergency))
      {
         all_safe=false;
         PrintFormat("V29 SAFETY SWEEP FAILED | ticket=%I64u | %s",
                     ticket,emergency.reason);
      }
      else
      {
         PrintFormat("V29 SAFETY SWEEP ACTION | ticket=%I64u | %s",
                     ticket,emergency.reason);
      }
   }
   return all_safe;
}

#endif // V29_RISK_EXECUTION_MQH
