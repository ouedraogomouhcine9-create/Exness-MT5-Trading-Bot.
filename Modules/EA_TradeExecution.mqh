//+------------------------------------------------------------------+
//| EA_TradeExecution.mqh                                            |
//| v28: guarded market execution and missing-SL emergency handling  |
//| Depends on EA_TradeReconciliation.mqh and EA_RiskManagement.mqh. |
//+------------------------------------------------------------------+
#ifndef V28_EA_TRADE_EXECUTION_MQH
#define V28_EA_TRADE_EXECUTION_MQH
#include "EA_TradeReconciliation.mqh"
#include "EA_RiskManagement.mqh"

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
   double filled_volume;
   double average_fill_price;
   string reason;
};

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

   const ENUM_POSITION_TYPE position_type=(ENUM_POSITION_TYPE)
      PositionGetInteger(POSITION_TYPE);
   const double current_tp=PositionGetDouble(POSITION_TP);
   double observed_sl=0.0;

   if(V28_CheckPositionProtection(position_ticket,symbol,magic_number,
                                  observed_sl))
   {
      outcome.protection_confirmed=true;
      outcome.reason="Server-side SL verified on live position";
      return true;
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
            outcome.protection_confirmed=true;
            outcome.reason="Missing SL repaired and verified on server";
            return true;
         }
      }
      outcome.reason=StringFormat(
         "SL repair failed or unverified; retcode=%u error=%d",
         modify_result.retcode,GetLastError());
   }

   // Emergency close: never leave an unprotected position intentionally.
   if(!PositionSelectByTicket(position_ticket))
   {
      outcome.emergency_close_confirmed=true;
      outcome.block_new_entries=false;
      outcome.reason="Position no longer exists after protection attempt";
      return true;
   }

   const double volume=PositionGetDouble(POSITION_VOLUME);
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
   close_request.position=position_ticket;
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
   close_request.comment="V28 emergency close";

   ResetLastError();
   const bool close_sent=OrderSend(close_request,close_result);
   outcome.retcode=close_result.retcode;

   // Re-read actual account state. A successful send is not enough.
   if(!PositionSelectByTicket(position_ticket))
   {
      outcome.emergency_close_confirmed=true;
      outcome.block_new_entries=false;
      outcome.reason="Unprotected position emergency-closed and absence verified";
      return true;
   }

   double remaining_sl=0.0;
   if(V28_CheckPositionProtection(position_ticket,symbol,magic_number,
                                  remaining_sl))
   {
      outcome.protection_confirmed=true;
      outcome.reason="Emergency close was incomplete, but remaining position is protected";
      return true;
   }

   outcome.block_new_entries=true;
   outcome.reason=StringFormat(
      "CRITICAL: position remains without verified SL; close_sent=%s retcode=%u error=%d. "
      "New entries must remain blocked.",
      (close_sent ? "true" : "false"),close_result.retcode,GetLastError());
   Print(outcome.reason);
   return false;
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

   const double volume=PositionGetDouble(POSITION_VOLUME);
   const ENUM_POSITION_TYPE type=(ENUM_POSITION_TYPE)
      PositionGetInteger(POSITION_TYPE);
   MqlTick tick;
   ENUM_ORDER_TYPE_FILLING filling;
   if(volume<=0.0 || !SymbolInfoTick(symbol,tick) ||
      tick.bid<=0.0 || tick.ask<=0.0 ||
      !V28_SelectFillingPolicy(symbol,filling))
   {
      reason="Emergency risk close prerequisites unavailable";
      return false;
   }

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
   request.comment="V28 risk-overrun close";

   ResetLastError();
   const bool sent=OrderSend(request,result);
   if(!PositionSelectByTicket(position_ticket))
   {
      reason="Risk-overrun position closed; absence verified";
      return true;
   }

   reason=StringFormat(
      "Risk-overrun emergency close not confirmed; sent=%s retcode=%u error=%d",
      (sent ? "true" : "false"),result.retcode,GetLastError());
   return false;
}

bool V28_SendProtectedMarketOrder(const string symbol,
                                  const ENUM_ORDER_TYPE order_type,
                                  const double volume,
                                  const double stop_loss,
                                  const double take_profit,
                                  const double worst_fill_price,
                                  const double max_risk_money,
                                  const ulong magic_number,
                                  const int deviation_points,
                                  const ulong setup_id,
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
   outcome.filled_volume=0.0;
   outcome.average_fill_price=0.0;
   outcome.reason="Execution not started";

   if(symbol=="" || volume<=0.0 || stop_loss<=0.0 ||
      magic_number==0 || setup_id==0 || max_risk_money<=0.0 ||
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
   request.comment=StringFormat("V28 S%I64u",setup_id);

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

   // Keep the exact checked quote in the request. Refreshing it after
   // OrderCheck would invalidate the check and reset the deviation anchor.
   // From this point onward, a transport failure may leave the server
   // outcome uncertain; keep the global entry gate closed until reconciled.
   outcome.block_new_entries=true;
   ResetLastError();
   const bool sent=OrderSend(request,result);
   outcome.request_sent=sent;
   outcome.retcode=result.retcode;
   outcome.order_ticket=result.order;
   outcome.deal_ticket=result.deal;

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
      outcome.reason="Execution reconciliation uncertain: "+execution.reason;
      outcome.block_new_entries=true;
      return false;
   }

   outcome.execution_reliable=true;
   outcome.filled_volume=execution.filled_volume;
   outcome.average_fill_price=execution.average_fill_price;

   if(execution.state==V28_EXEC_REJECTED ||
      execution.state==V28_EXEC_CANCELLED ||
      execution.state==V28_EXEC_PENDING)
   {
      outcome.reason="No confirmed market fill: "+execution.reason;
      outcome.block_new_entries=(execution.state==V28_EXEC_PENDING);
      return false;
   }

   if(execution.state!=V28_EXEC_FILLED &&
      execution.state!=V28_EXEC_PARTIAL)
   {
      outcome.reason="Unexpected execution state; entries blocked";
      outcome.block_new_entries=true;
      return false;
   }

   if(!execution.position_found ||
      !V28_FindPositionByIdentifier(execution.position_identifier,
                                    outcome.position_ticket))
   {
      outcome.reason="Fill reported but live position cannot be reconciled";
      outcome.block_new_entries=true;
      return false;
   }

   if(!V28_ProtectOrEmergencyClose(outcome.position_ticket,symbol,
                                   magic_number,stop_loss,
                                   deviation_points,outcome))
   {
      outcome.block_new_entries=true;
      return false;
   }

   // Market/Exchange Execution may ignore request.price and deviation.
   // Therefore verify the actual server fill against the risk budget after
   // the position has a confirmed server-side SL.
   if(!PositionSelectByTicket(outcome.position_ticket))
   {
      outcome.reason="Position disappeared before post-fill risk verification";
      outcome.block_new_entries=true;
      return false;
   }
   const ENUM_POSITION_TYPE live_type=(ENUM_POSITION_TYPE)
      PositionGetInteger(POSITION_TYPE);
   const ENUM_ORDER_TYPE live_order_type=(live_type==POSITION_TYPE_BUY ?
      ORDER_TYPE_BUY : ORDER_TYPE_SELL);
   const double live_volume=PositionGetDouble(POSITION_VOLUME);
   const double live_entry=PositionGetDouble(POSITION_PRICE_OPEN);
   double live_pnl_at_sl=0.0;
   if(live_volume<=0.0 || live_entry<=0.0 ||
      !OrderCalcProfit(live_order_type,symbol,live_volume,
                       live_entry,stop_loss,live_pnl_at_sl))
   {
      outcome.reason="Actual fill risk could not be calculated; entries blocked";
      outcome.block_new_entries=true;
      return false;
   }
   const double actual_risk=MathMax(0.0,-live_pnl_at_sl);
   if(actual_risk>max_risk_money+0.01)
   {
      string close_reason;
      const bool closed=V28_ForceClosePosition(
         outcome.position_ticket,symbol,magic_number,
         deviation_points,close_reason);
      outcome.emergency_close_confirmed=closed;
      outcome.block_new_entries=true;
      outcome.reason=StringFormat(
         "Actual fill risk %.2f exceeds approved budget %.2f. %s",
         actual_risk,max_risk_money,close_reason);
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
         PrintFormat("V28 SAFETY SWEEP FAILED | ticket=%I64u | %s",
                     ticket,emergency.reason);
      }
      else
      {
         PrintFormat("V28 SAFETY SWEEP ACTION | ticket=%I64u | %s",
                     ticket,emergency.reason);
      }
   }
   return all_safe;
}

#endif // V28_EA_TRADE_EXECUTION_MQH
