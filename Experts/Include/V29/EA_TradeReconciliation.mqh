//| EA_TradeReconciliation.mqh                                       |
//| v28: reconcile server orders, deals and live positions           |
//| A request result alone is never treated as proof of execution.   |
//+------------------------------------------------------------------+
#ifndef V28_EA_TRADE_RECONCILIATION_MQH
#define V28_EA_TRADE_RECONCILIATION_MQH

enum V28_ExecutionState
{
   V28_EXEC_UNKNOWN = 0,
   V28_EXEC_PENDING = 1,
   V28_EXEC_REJECTED = 2,
   V28_EXEC_CANCELLED = 3,
   V28_EXEC_FILLED = 4,
   V28_EXEC_PARTIAL = 5
};

#define V28_MAX_EXECUTION_POSITIONS 32

struct V28_ExecutionSnapshot
{
   ulong order_ticket;
   ulong first_deal_ticket;
   // Keep every distinct POSITION_IDENTIFIER returned by opening deals.
   // Legacy singular fields remain for callers that handle one position.
   ulong position_identifiers[V28_MAX_EXECUTION_POSITIONS];
   int position_count;
   ulong position_identifier;
   ulong live_position_ticket;
   ENUM_POSITION_TYPE live_position_type;
   double live_position_volume;
   double live_position_sl;
   // Every currently open position created by the reconciled order.
   ulong live_position_tickets[V28_MAX_EXECUTION_POSITIONS];
   ENUM_POSITION_TYPE live_position_types[V28_MAX_EXECUTION_POSITIONS];
   double live_position_volumes[V28_MAX_EXECUTION_POSITIONS];
   double live_position_sls[V28_MAX_EXECUTION_POSITIONS];
   ulong live_position_identifiers[V28_MAX_EXECUTION_POSITIONS];
   int live_position_count;
   string symbol;
   long magic;
   ENUM_ORDER_TYPE order_type;
   ENUM_ORDER_STATE server_order_state;
   double requested_volume;
   double filled_volume;
   double remaining_volume;
   double average_fill_price;
   V28_ExecutionState state;
   bool order_found;
   bool deal_found;
   bool position_found;
   bool reliable;
   string reason;
};

bool V28_AddExecutionPositionIdentifier(V28_ExecutionSnapshot &snapshot,
                                        const ulong identifier)
{
   if(identifier==0)
      return false;
   for(int i=0;i<snapshot.position_count;i++)
      if(snapshot.position_identifiers[i]==identifier)
         return true;
   if(snapshot.position_count<0 ||
      snapshot.position_count>=V28_MAX_EXECUTION_POSITIONS)
      return false;
   snapshot.position_identifiers[snapshot.position_count]=identifier;
   snapshot.position_count++;
   return true;
}

//+------------------------------------------------------------------+
//| Find a live position by its stable POSITION_IDENTIFIER.          |
//+------------------------------------------------------------------+
bool V28_FindPositionByIdentifier(const ulong identifier,
                                  ulong &ticket_out,
                                  bool &scan_reliable)
{
   ticket_out=0;
   scan_reliable=true;
   if(identifier==0)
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

      const ulong current_id=(ulong)PositionGetInteger(POSITION_IDENTIFIER);
      if(current_id==identifier)
      {
         ticket_out=ticket;
         return true;
      }
   }
   return false;
}

//+------------------------------------------------------------------+
//| Read and validate a live position found by POSITION_IDENTIFIER.  |
//| A matching identifier alone is not enough: symbol and Magic must |
//| also match the request before the position is trusted.           |
//+------------------------------------------------------------------+
bool V28_ReadLivePosition(const ulong identifier,
                          const string expected_symbol,
                          const ulong expected_magic,
                          ulong &ticket_out,
                          ENUM_POSITION_TYPE &type_out,
                          double &volume_out,
                          double &sl_out,
                          bool &scan_reliable)
{
   ticket_out=0;
   volume_out=0.0;
   sl_out=0.0;
   type_out=(ENUM_POSITION_TYPE)-1;
   scan_reliable=true;
   if(identifier==0 || expected_symbol=="" || expected_magic==0)
   {
      scan_reliable=false;
      return false;
   }
   ulong ticket=0;
   if(!V28_FindPositionByIdentifier(identifier,ticket,scan_reliable))
      return false;
   if(!PositionSelectByTicket(ticket))
   {
      scan_reliable=false;
      return false;
   }

   if((ulong)PositionGetInteger(POSITION_IDENTIFIER)!=identifier ||
      PositionGetString(POSITION_SYMBOL)!=expected_symbol ||
      (ulong)PositionGetInteger(POSITION_MAGIC)!=expected_magic)
   {
      scan_reliable=false;
      return false;
   }

   type_out=(ENUM_POSITION_TYPE)PositionGetInteger(POSITION_TYPE);
   volume_out=PositionGetDouble(POSITION_VOLUME);
   sl_out=PositionGetDouble(POSITION_SL);
   if(volume_out<=0.0 ||
      (type_out!=POSITION_TYPE_BUY && type_out!=POSITION_TYPE_SELL))
   {
      scan_reliable=false;
      return false;
   }

   ticket_out=ticket;
   return true;
}

//+------------------------------------------------------------------+
//| Rebuild execution facts from server history and live positions.  |
//| Call after a trade request and again on transaction callbacks.   |
//+------------------------------------------------------------------+
bool V28_ReconcileOrder(const ulong order_ticket,
                        const ulong fallback_deal_ticket,
                        const string expected_symbol,
                        const ulong expected_magic,
                        V28_ExecutionSnapshot &snapshot)
{
   ZeroMemory(snapshot);
   snapshot.order_ticket=order_ticket;
   snapshot.symbol=expected_symbol;
   snapshot.magic=(long)expected_magic;
   snapshot.state=V28_EXEC_UNKNOWN;
   snapshot.reliable=false;
   snapshot.reason="No conclusive server evidence";

   if(expected_symbol=="" || expected_magic==0)
   {
      snapshot.reason="Invalid expected symbol or Magic Number";
      return false;
   }

   const datetime now=TimeCurrent();
   if(now<=0 || !HistorySelect(now-86400*30,now+60))
   {
      snapshot.reason="HistorySelect failed; execution state unknown";
      return false;
   }

   ulong effective_order=order_ticket;
   if(effective_order==0 && fallback_deal_ticket>0)
   {
      // Resolve the fallback deal from the already selected history list.
      // Do not call HistoryDealSelect here: it replaces the selected deal
      // list and could hide sibling deals from a partial execution.
      const int initial_deals=HistoryDealsTotal();
      for(int i=0;i<initial_deals;i++)
      {
         const ulong candidate=HistoryDealGetTicket(i);
         if(candidate==fallback_deal_ticket)
         {
            effective_order=(ulong)HistoryDealGetInteger(
               candidate,DEAL_ORDER);
            break;
         }
      }
   }

   // First inspect active orders; market requests may still be live.
   if(effective_order>0)
   {
      const int active_total=OrdersTotal();
      for(int i=0;i<active_total;i++)
      {
         const ulong active_ticket=OrderGetTicket(i);
         if(active_ticket!=effective_order) continue;

         snapshot.order_found=true;
         snapshot.order_ticket=active_ticket;
         snapshot.symbol=OrderGetString(ORDER_SYMBOL);
         snapshot.magic=OrderGetInteger(ORDER_MAGIC);
         snapshot.order_type=(ENUM_ORDER_TYPE)OrderGetInteger(ORDER_TYPE);
         snapshot.server_order_state=(ENUM_ORDER_STATE)OrderGetInteger(ORDER_STATE);
         snapshot.requested_volume=OrderGetDouble(ORDER_VOLUME_INITIAL);
         snapshot.remaining_volume=OrderGetDouble(ORDER_VOLUME_CURRENT);
         break;
      }
   }

   // If not active, inspect the server's historical order record.
   if(effective_order>0 && !snapshot.order_found &&
      HistoryOrderSelect(effective_order))
   {
      snapshot.order_found=true;
      snapshot.order_ticket=effective_order;
      snapshot.symbol=HistoryOrderGetString(effective_order,ORDER_SYMBOL);
      snapshot.magic=HistoryOrderGetInteger(effective_order,ORDER_MAGIC);
      snapshot.order_type=(ENUM_ORDER_TYPE)HistoryOrderGetInteger(
         effective_order,ORDER_TYPE);
      snapshot.server_order_state=(ENUM_ORDER_STATE)HistoryOrderGetInteger(
         effective_order,ORDER_STATE);
      snapshot.requested_volume=HistoryOrderGetDouble(
         effective_order,ORDER_VOLUME_INITIAL);
      snapshot.remaining_volume=HistoryOrderGetDouble(
         effective_order,ORDER_VOLUME_CURRENT);
   }

   if(snapshot.order_found &&
      (snapshot.symbol!=expected_symbol ||
       (ulong)snapshot.magic!=expected_magic ||
       snapshot.requested_volume<=0.0 ||
       snapshot.remaining_volume<0.0))
   {
      snapshot.reason="Order identity or volume does not match request";
      return false;
   }

   // Sum actual entry deals attached to this order. A placed order or
   // a successful OrderSend return is not counted as a fill.
   double filled=0.0;
   double weighted_price=0.0;
   ulong first_deal=0;
   const int deals_total=HistoryDealsTotal();

   for(int i=0;i<deals_total;i++)
   {
      const ulong deal_ticket=HistoryDealGetTicket(i);
      if(deal_ticket==0) continue;

      const ulong deal_order=(ulong)HistoryDealGetInteger(
         deal_ticket,DEAL_ORDER);
      if(effective_order==0 || deal_order!=effective_order)
         continue;

      const string deal_symbol=HistoryDealGetString(
         deal_ticket,DEAL_SYMBOL);
      const long deal_magic=HistoryDealGetInteger(
         deal_ticket,DEAL_MAGIC);
      const ENUM_DEAL_ENTRY deal_entry=(ENUM_DEAL_ENTRY)
         HistoryDealGetInteger(deal_ticket,DEAL_ENTRY);

      if(deal_symbol!=expected_symbol ||
         (ulong)deal_magic!=expected_magic)
      {
         snapshot.reason="Deal identity does not match request";
         return false;
      }

      if(deal_entry!=DEAL_ENTRY_IN && deal_entry!=DEAL_ENTRY_INOUT)
         continue;

      const ENUM_DEAL_TYPE deal_type=(ENUM_DEAL_TYPE)
         HistoryDealGetInteger(deal_ticket,DEAL_TYPE);
      if(deal_type!=DEAL_TYPE_BUY && deal_type!=DEAL_TYPE_SELL)
      {
         snapshot.reason="Entry deal has an unsupported deal direction";
         return false;
      }
      if(snapshot.order_found &&
         ((snapshot.order_type==ORDER_TYPE_BUY && deal_type!=DEAL_TYPE_BUY) ||
          (snapshot.order_type==ORDER_TYPE_SELL && deal_type!=DEAL_TYPE_SELL)))
      {
         snapshot.reason="Entry deal direction conflicts with the server order";
         return false;
      }

      const double deal_volume=HistoryDealGetDouble(
         deal_ticket,DEAL_VOLUME);
      const double deal_price=HistoryDealGetDouble(
         deal_ticket,DEAL_PRICE);
      if(deal_volume<=0.0 || deal_price<=0.0)
      {
         snapshot.reason="Invalid fill volume or price in deal history";
         return false;
      }

      filled+=deal_volume;
      weighted_price+=deal_volume*deal_price;
      if(first_deal==0) first_deal=deal_ticket;
      const ulong deal_position_id=(ulong)HistoryDealGetInteger(
         deal_ticket,DEAL_POSITION_ID);
      if(!V28_AddExecutionPositionIdentifier(snapshot,deal_position_id))
      {
         snapshot.reason="Entry deal has an invalid position identifier or execution exceeds the bounded position capacity";
         return false;
      }
   }

   snapshot.filled_volume=filled;
   snapshot.first_deal_ticket=first_deal;
   snapshot.position_identifier=(snapshot.position_count>0 ?
      snapshot.position_identifiers[0] : 0);
   snapshot.deal_found=(filled>0.0 && first_deal>0);

   if(filled>0.0)
      snapshot.average_fill_price=weighted_price/filled;

   // Resolve every distinct position identifier. Hedging accounts can
   // expose several live positions for one order; netting normally maps
   // the opening deals to one aggregate position identifier.
   snapshot.position_found=false;
   snapshot.live_position_count=0;
   for(int p=0;p<snapshot.position_count;p++)
   {
      ulong live_ticket=0;
      ENUM_POSITION_TYPE live_type=(ENUM_POSITION_TYPE)-1;
      double live_volume=0.0;
      double live_sl=0.0;
      bool position_scan_reliable=true;
      const bool is_live=V28_ReadLivePosition(
         snapshot.position_identifiers[p],
         expected_symbol,
         expected_magic,
         live_ticket,
         live_type,
         live_volume,
         live_sl,
         position_scan_reliable);
      if(!position_scan_reliable)
      {
         snapshot.reason="Live position inventory could not be read reliably during multi-position reconciliation";
         return false;
      }
      if(!is_live)
         continue; // reliably absent: this identifier may already be closed
      if(snapshot.live_position_count>=V28_MAX_EXECUTION_POSITIONS)
      {
         snapshot.reason="Live position count exceeds bounded reconciliation capacity";
         return false;
      }
      const int slot=snapshot.live_position_count;
      snapshot.live_position_tickets[slot]=live_ticket;
      snapshot.live_position_identifiers[slot]=snapshot.position_identifiers[p];
      snapshot.live_position_types[slot]=live_type;
      snapshot.live_position_volumes[slot]=live_volume;
      snapshot.live_position_sls[slot]=live_sl;
      snapshot.live_position_count++;
      if(!snapshot.position_found)
      {
         snapshot.live_position_ticket=live_ticket;
         snapshot.live_position_type=live_type;
         snapshot.live_position_volume=live_volume;
         snapshot.live_position_sl=live_sl;
         snapshot.position_found=true;
      }
   }
   // A filled deal can belong to a position that has already been closed.
   // Absence is accepted only after every identifier was scanned reliably.

   if(!snapshot.order_found && !snapshot.deal_found)
   {
      snapshot.state=V28_EXEC_UNKNOWN;
      snapshot.reason="No matching order or entry deal found";
      return false;
   }

   if(snapshot.order_found)
   {
      if(snapshot.server_order_state==ORDER_STATE_REJECTED)
      {
         snapshot.state=V28_EXEC_REJECTED;
         snapshot.reliable=true;
         snapshot.reason="Server confirms order rejected";
         return true;
      }

      if(snapshot.server_order_state==ORDER_STATE_CANCELED ||
         snapshot.server_order_state==ORDER_STATE_EXPIRED)
      {
         snapshot.state=(filled>0.0 ? V28_EXEC_PARTIAL : V28_EXEC_CANCELLED);
         snapshot.reliable=true;
         snapshot.reason=(filled>0.0 ?
            "Order ended after a partial fill" :
            "Server confirms order cancelled or expired");
         return true;
      }

      if(snapshot.server_order_state==ORDER_STATE_STARTED ||
         snapshot.server_order_state==ORDER_STATE_PLACED ||
         snapshot.server_order_state==ORDER_STATE_REQUEST_ADD ||
         snapshot.server_order_state==ORDER_STATE_REQUEST_MODIFY ||
         snapshot.server_order_state==ORDER_STATE_REQUEST_CANCEL)
      {
         snapshot.state=(filled>0.0 ? V28_EXEC_PARTIAL : V28_EXEC_PENDING);
         snapshot.reliable=true;
         snapshot.reason="Order remains active or pending";
         return true;
      }

      if(snapshot.server_order_state==ORDER_STATE_FILLED)
      {
         const double volume_step=SymbolInfoDouble(
            expected_symbol,SYMBOL_VOLUME_STEP);
         const double tolerance=MathMax(volume_step*0.5,0.0000001);

         if(filled<=0.0 || MathAbs(filled-snapshot.requested_volume)>tolerance)
         {
            snapshot.state=V28_EXEC_UNKNOWN;
            snapshot.reason="Order says filled but deal volume is inconsistent";
            return false;
         }

         snapshot.state=V28_EXEC_FILLED;
         snapshot.reliable=true;
         snapshot.reason="Server order and entry deals confirm full fill";
         return true;
      }

      if(snapshot.server_order_state==ORDER_STATE_PARTIAL)
      {
         if(filled<=0.0 || filled>=snapshot.requested_volume)
         {
            snapshot.state=V28_EXEC_UNKNOWN;
            snapshot.reason="Partial order state conflicts with deal volume";
            return false;
         }
         snapshot.state=V28_EXEC_PARTIAL;
         snapshot.reliable=true;
         snapshot.reason="Server confirms partial fill";
         return true;
      }
   }

   // Deal evidence without an order record can occur during history
   // synchronization. Do not infer full execution from that alone.
   if(snapshot.deal_found && !snapshot.order_found)
   {
      snapshot.state=V28_EXEC_UNKNOWN;
      snapshot.reason="Entry deal found but order record is unavailable";
      return false;
   }

   snapshot.state=V28_EXEC_UNKNOWN;
   snapshot.reason="Unrecognized or inconsistent server state";
   return false;
}

//+------------------------------------------------------------------+
//| Check that a live EA position has a valid server-side stop loss. |
//+------------------------------------------------------------------+
bool V28_CheckPositionProtection(const ulong position_ticket,
                                 const string expected_symbol,
                                 const ulong expected_magic,
                                 double &stop_loss_out)
{
   stop_loss_out=0.0;
   if(position_ticket==0 || !PositionSelectByTicket(position_ticket))
      return false;

   if(PositionGetString(POSITION_SYMBOL)!=expected_symbol ||
      (ulong)PositionGetInteger(POSITION_MAGIC)!=expected_magic)
      return false;

   stop_loss_out=PositionGetDouble(POSITION_SL);
   if(stop_loss_out<=0.0)
      return false;

   const ENUM_POSITION_TYPE type=(ENUM_POSITION_TYPE)
      PositionGetInteger(POSITION_TYPE);
   const double bid=SymbolInfoDouble(expected_symbol,SYMBOL_BID);
   const double ask=SymbolInfoDouble(expected_symbol,SYMBOL_ASK);

   if(bid<=0.0 || ask<=0.0)
      return false;

   if(type==POSITION_TYPE_BUY && stop_loss_out>=bid)
      return false;
   if(type==POSITION_TYPE_SELL && stop_loss_out<=ask)
      return false;

   return true;
}

#endif // V28_EA_TRADE_RECONCILIATION_MQH
