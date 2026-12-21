//+------------------------------------------------------------------+
//| V29_Persistence.mqh                                             |
//| Consolidation V29-1 — logique existante conservée.              |
//+------------------------------------------------------------------+
#ifndef V29_PERSISTENCE_MQH
#define V29_PERSISTENCE_MQH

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
      const double volume_step=SymbolInfoDouble(
         expected_symbol,SYMBOL_VOLUME_STEP);
      const double volume_tolerance=MathMax(volume_step*0.5,0.0000001);

      if(snapshot.server_order_state==ORDER_STATE_REJECTED)
      {
         // A rejected state cannot erase positive execution evidence.
         // If deals exist, wait for the server order/deal history to settle.
         if(filled>volume_tolerance)
         {
            snapshot.state=V28_EXEC_UNKNOWN;
            snapshot.reason="Rejected order state conflicts with positive executed deal volume";
            return false;
         }
         snapshot.state=V28_EXEC_REJECTED;
         snapshot.reliable=true;
         snapshot.reason="Server confirms order rejected with no executed volume";
         return true;
      }

      if(snapshot.server_order_state==ORDER_STATE_CANCELED ||
         snapshot.server_order_state==ORDER_STATE_EXPIRED)
      {
         // For historical canceled/expired orders, ORDER_VOLUME_CURRENT is
         // not a reliable live remainder: MQL5 documents it as equal to the
         // initial volume outside ORDER_STATE_PARTIAL. The order is terminal,
         // so its unfilled balance is canceled, not still pending.
         if(filled>snapshot.requested_volume+volume_tolerance)
         {
            snapshot.state=V28_EXEC_UNKNOWN;
            snapshot.reason="Canceled/expired order has executed deal volume greater than its recorded requested volume";
            return false;
         }
         if(filled>volume_tolerance)
         {
            snapshot.state=(filled>=snapshot.requested_volume-volume_tolerance ?
               V28_EXEC_FILLED : V28_EXEC_PARTIAL);
            snapshot.reliable=true;
            snapshot.reason=(snapshot.state==V28_EXEC_FILLED ?
               "Canceled/expired order has a fully matched executed volume; no remainder remains active" :
               "Order ended after a confirmed partial fill; unfilled remainder is terminally canceled");
         }
         else
         {
            snapshot.state=V28_EXEC_CANCELLED;
            snapshot.reliable=true;
            snapshot.reason="Server confirms order cancelled or expired with no executed volume";
         }
         return true;
      }

      if(snapshot.server_order_state==ORDER_STATE_STARTED ||
         snapshot.server_order_state==ORDER_STATE_PLACED ||
         snapshot.server_order_state==ORDER_STATE_REQUEST_ADD ||
         snapshot.server_order_state==ORDER_STATE_REQUEST_MODIFY ||
         snapshot.server_order_state==ORDER_STATE_REQUEST_CANCEL)
      {
         // A live non-PARTIAL order must have no entry deals yet and its
         // remaining volume must still equal the requested volume. If either
         // differs, the server snapshot is transitional/inconsistent.
         if(filled>volume_tolerance ||
            MathAbs(snapshot.remaining_volume-snapshot.requested_volume)>
               volume_tolerance)
         {
            snapshot.state=V28_EXEC_UNKNOWN;
            snapshot.reason="Active non-partial order conflicts with executed, remaining or requested volume";
            return false;
         }
         snapshot.state=V28_EXEC_PENDING;
         snapshot.reliable=true;
         snapshot.reason="Order remains active with zero executed volume and full requested volume remaining";
         return true;
      }

      if(snapshot.server_order_state==ORDER_STATE_FILLED)
      {
         const double volume_step=SymbolInfoDouble(
            expected_symbol,SYMBOL_VOLUME_STEP);
         const double tolerance=MathMax(volume_step*0.5,0.0000001);

         if(filled<=0.0 ||
            MathAbs(filled-snapshot.requested_volume)>tolerance ||
            snapshot.remaining_volume>tolerance)
         {
            snapshot.state=V28_EXEC_UNKNOWN;
            snapshot.reason="Order says filled but deal/remaining volume is inconsistent";
            return false;
         }

         snapshot.state=V28_EXEC_FILLED;
         snapshot.reliable=true;
         snapshot.reason="Server order and entry deals confirm full fill";
         return true;
      }

      if(snapshot.server_order_state==ORDER_STATE_PARTIAL)
      {
         const double volume_step=SymbolInfoDouble(
            expected_symbol,SYMBOL_VOLUME_STEP);
         const double tolerance=MathMax(volume_step*0.5,0.0000001);
         if(filled<=0.0 || filled>=snapshot.requested_volume ||
            snapshot.remaining_volume<=tolerance ||
            MathAbs((filled+snapshot.remaining_volume)-
                    snapshot.requested_volume)>tolerance)
         {
            snapshot.state=V28_EXEC_UNKNOWN;
            snapshot.reason="Partial order state conflicts with filled, remaining or requested server volume";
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


// Dépendances intégrées dans un ordre sans dépendance circulaire.
#include "V29_MarketContext.mqh"
#include "V29_M5Signals.mqh"
#include "V29_RiskExecution.mqh"
#include "V29_PositionManagement.mqh"


enum V29_M30RetestToleranceMode
{
   V29_RETEST_TOLERANCE_010_ATR=0, // 0.10 ATR — valeur intermédiaire par défaut
   V29_RETEST_TOLERANCE_EXACT=1, // toucher exact du niveau
   V29_RETEST_TOLERANCE_020_ATR=2  // 0.20 ATR — zone plus large
};

input string InpSymbol="EURUSDm";
input bool   InpEnableNewEntries=true;
input double InpRiskPercent=20.00; // Normal per-position sizing reference; not a hard individual cap
input double InpAggregateRiskCapPercent=60.00; // Fixed maximum aggregate EA risk across all open positions
input int    InpMaxOpenPositions=3; // Maximum three concurrent EA positions
// EURUSDm spread tiers (5-digit quotes): 10 points = 1.0 pip.
input double InpMaxSpreadNormalPoints=20.0; // provisional 2.0-pip ceiling for the reported Standard-account spread; validate on demo
input double InpMaxSpreadNewsPoints=25.0; // Advisory spread reference during NEWS mode
input int    InpMaxQuoteAgeSeconds=3; // provisional freshness ceiling; validate on demo
input double InpMaxMarginFraction=0.50;

input int    InpMaxDeviationPoints=10;

input int    InpH4PivotLeft=3;
input int    InpH4PivotRight=3;
input int    InpH1PivotSize=3;
input int    InpM30PivotSize=3;
input int    InpM5PivotSize=2; // Réglage M5 retenu : pivot principal 2/2
input int    InpM5InternalPivotSize=1; // Variante initiale interne après balayage ; profondeur à comparer en test
input double InpM5MinPivotSwingATR=0.00; // Filtre expérimental désactivé par défaut ; 0.25 ATR à tester séparément
input int    InpStructureLookback=240;
input int    InpM5TriggerExpiryBars=24; // Expiration M5 unique : 24 bougies = 2 heures
input double InpM5BreakBufferATR=0.10;
input double InpM5MinSweepATR=0.05; // Experimental minimum distance beyond pivot
input double InpM5MinWickRangeRatio=0.35; // Experimental minimum wick/range ratio
input double InpM5MinReclaimATR=0.02; // Experimental close reclaim beyond pivot
input double InpM5SL_ATR_Margin=0.20; // Marge structurelle de référence du Cahier maître

input bool   InpUseOptionalFVG=false;
input double InpFVGMinimumGapATR=0.10;

input int    InpNewsLeadMinutes=30;
input int    InpNewsPostMinutes=30;
input int    InpLossPauseAfter=3;
input int    InpHistoryLookbackDays=365;

input V28_TPMode InpTakeProfitMode=V28_TP_2R; // Référence initiale 2R ; autres modes restent comparables
input double InpBreakEvenTriggerR=1.0;
input bool   InpEnableATRTrailing=false;
input double InpTrailingATRMultiple=1.0;

// Equity compounding: risk budget is recalculated on every entry from current
// ACCOUNT_EQUITY and the exact structural stop-loss distance.
double V29_GetEffectiveAggregateRiskCapPercent()
{
   if(InpAggregateRiskCapPercent>0.0)
      return InpAggregateRiskCapPercent;
   return 60.0;
}

// Tiny relative tolerance only for floating-point comparison. A fixed one-cent
// allowance would materially exceed small-account risk budgets.
double V29_RiskMoneyTolerance(const double amount)
{
   return MathMax(0.000001,MathAbs(amount)*0.000001);
}

V28_AccountIdentity g_account;
V28_M5Trigger g_m5;
V28_M5Trigger g_m5_by_direction[2];
int g_entry_status_by_direction[2]={V28_ENTRY_UNPROCESSED,V28_ENTRY_UNPROCESSED};
datetime g_restored_activation_by_direction[2]={0,0};
datetime g_last_entry_signal_time_by_direction[2]={0,0};
int g_entry_count_by_direction[2]={0,0};
datetime g_pending_entry_signal_time_by_direction[2]={0,0};
datetime g_last_entry_signal_time=0;
int g_entry_count=0;
datetime g_pending_entry_signal_time=0;
int g_active_setup_direction=0;
V28_MarketBias g_h4_bias=V28_BIAS_NEUTRAL;

datetime g_last_h1_closed_bar=0;
datetime g_last_m30_closed_bar=0;
datetime g_last_m5_closed_bar[2]={0,0};
bool g_block_new_entries=false;
bool g_magic_approved=false;
int g_setup_entry_status=V28_ENTRY_UNPROCESSED;
datetime g_restored_activation_time=0;
datetime g_last_entry_wait_log_by_direction[2]={0,0};
string g_last_entry_wait_reason_by_direction[2]={"",""};

// The processing engine uses one active context at a time. BUY and SELL
// retain independent setup, trigger, status and restart-activation state.
int V28_DirectionIndex(const int direction)
{
   return (direction==V28_SETUP_BUY ? 0 : 1);
}

void V28_ActivateDirection(const int direction)
{
   const int index=V28_DirectionIndex(direction);
   g_m5=g_m5_by_direction[index];
   g_setup_entry_status=g_entry_status_by_direction[index];
   g_restored_activation_time=g_restored_activation_by_direction[index];
   g_last_entry_signal_time=g_last_entry_signal_time_by_direction[index];
   g_entry_count=g_entry_count_by_direction[index];
   g_pending_entry_signal_time=g_pending_entry_signal_time_by_direction[index];
   g_active_setup_direction=direction;
}

void V28_StoreActiveDirection()
{
   if(g_active_setup_direction!=V28_SETUP_BUY &&
      g_active_setup_direction!=V28_SETUP_SELL)
      return;
   const int index=V28_DirectionIndex(g_active_setup_direction);
   g_m5_by_direction[index]=g_m5;
   g_entry_status_by_direction[index]=g_setup_entry_status;
   g_restored_activation_by_direction[index]=g_restored_activation_time;
   g_last_entry_signal_time_by_direction[index]=g_last_entry_signal_time;
   g_entry_count_by_direction[index]=g_entry_count;
   g_pending_entry_signal_time_by_direction[index]=g_pending_entry_signal_time;
}

void V28_BlockNewEntries(const string reason)
{
   g_block_new_entries=true;
   // Event journaling is best-effort only. A missing journal file, lock
   // contention, or CSV write failure must never alter this gate decision
   // or delay any independent signal/execution path.
   V29_LogTradingEvent(InpSymbol,g_m5.m5_setup_id,g_active_setup_direction,
       PERIOD_CURRENT,"GLOBAL_GATE","BLOCKED",reason,
      "new entries disabled; open-position management remains active");
   if(!V28_SetGlobalEntryBlock(reason))
      Print("V29 CRITICAL: could not persist global entry block: "+reason);
}

//+------------------------------------------------------------------+
//| Data helpers                                                     |
//+------------------------------------------------------------------+
bool V28_GetClosedATR(const string symbol,
                      const ENUM_TIMEFRAMES timeframe,
                      const int period,
                      double &value)
{
   value=0.0;
   if(period<2) return false;
   ResetLastError();
   const int handle=iATR(symbol,timeframe,period);
   if(handle==INVALID_HANDLE)
   {
      PrintFormat("V29 ATR DATA ERROR | %s | TF=%d | period=%d | handle invalid | error=%d",
                  symbol,(int)timeframe,period,GetLastError());
      return false;
   }
   const int shift=(g_v29_analysis_cutoff>0 ?
      V29_GetAnalysisShift(symbol,timeframe) : 1);
   if(shift<0)
   {
      PrintFormat("V29 ATR ALIGNMENT ERROR | %s | TF=%d | cutoff=%s",
                  symbol,(int)timeframe,
                  TimeToString(g_v29_analysis_cutoff,TIME_DATE|TIME_SECONDS));
      IndicatorRelease(handle);
      return false;
   }
   double buffer[];
   ArraySetAsSeries(buffer,true);
   ResetLastError();
   const int copied=CopyBuffer(handle,0,shift,1,buffer);
   const int copy_error=GetLastError();
   IndicatorRelease(handle);
   if(copied!=1 || buffer[0]<=0.0)
   {
      PrintFormat("V29 ATR DATA ERROR | %s | TF=%d | shift=%d | copied=%d | error=%d",
                  symbol,(int)timeframe,shift,copied,copy_error);
      return false;
   }
   value=buffer[0];
   return true;
}

bool V28_GetStructuralTarget(const int direction,
                              const datetime signal_time,
                              const double entry,
                              double &target)
{
   target=0.0;
   if((direction!=1 && direction!=-1) || signal_time<=0 || entry<=0.0)
      return false;

   V28_SwingPoint target_pivot;
   const bool want_high=(direction==1);
   if(!V28_M5_GetLatestPivot(InpSymbol,want_high,InpM5PivotSize,
                             InpStructureLookback,signal_time,target_pivot))
      return false;

   // Only a confirmed opposite M5 swing beyond entry is a valid target.
   if(direction==1 && target_pivot.price<=entry)
      return false;
   if(direction==-1 && target_pivot.price>=entry)
      return false;

   target=target_pivot.price;
   return true;
}

bool V28_BuildOwnedInventory(double &risk_money,int &count)
{
   risk_money=0.0;
   count=0;
   const int total=PositionsTotal();
   for(int i=0;i<total;i++)
   {
      const ulong ticket=PositionGetTicket(i);
      if(ticket==0) return false;
      if((ulong)PositionGetInteger(POSITION_MAGIC)!=EA_MAGIC_NUMBER)
         continue;

      const string symbol=PositionGetString(POSITION_SYMBOL);
      const ENUM_POSITION_TYPE type=(ENUM_POSITION_TYPE)
         PositionGetInteger(POSITION_TYPE);
      const double volume=PositionGetDouble(POSITION_VOLUME);
      const double entry=PositionGetDouble(POSITION_PRICE_OPEN);
      const double sl=PositionGetDouble(POSITION_SL);
      if(symbol=="" || volume<=0.0 || entry<=0.0 || sl<=0.0)
         return false;

      ENUM_ORDER_TYPE order_type;
      if(type==POSITION_TYPE_BUY) order_type=ORDER_TYPE_BUY;
      else if(type==POSITION_TYPE_SELL) order_type=ORDER_TYPE_SELL;
      else return false;

      double pnl_at_sl=0.0;
      if(!OrderCalcProfit(order_type,symbol,volume,entry,sl,pnl_at_sl))
         return false;
      risk_money+=MathMax(0.0,-pnl_at_sl);
      count++;
   }
   return true;
}

// Diagnostic overload used by startup reconciliation. Keep the two-argument
// API for existing entry paths while exposing a reason to recovery callers.
bool V28_BuildOwnedInventory(double &risk_money,int &count,string &reason)
{
   reason="";
   if(!V28_BuildOwnedInventory(risk_money,count))
   {
      reason="Could not read every owned position or calculate its risk at the server SL";
      return false;
   }
   return true;
}

void V28_LogTemporaryEntryBlock(const string reason)
{
   const int index=V28_DirectionIndex(g_active_setup_direction);
   const datetime now=TimeCurrent();
   const bool reason_changed=(reason!=g_last_entry_wait_reason_by_direction[index]);
   const bool interval_elapsed=(now>0 &&
      (g_last_entry_wait_log_by_direction[index]<=0 ||
       now-g_last_entry_wait_log_by_direction[index]>=60));
   if(reason_changed || interval_elapsed)
   {
      const string side=(g_active_setup_direction==V28_SETUP_BUY ? "BUY" : "SELL");
      Print("V29 "+side+" entry waiting (signal remains eligible): "+reason);
      V29_LogTradingEvent(InpSymbol,g_m5.m5_setup_id,g_m5.direction,
         PERIOD_M5,"ENTRY_GATE","WAIT",reason,
         "direction-specific throttle; confirmed signal remains eligible only while fresh");
      g_last_entry_wait_reason_by_direction[index]=reason;
      if(now>0)
         g_last_entry_wait_log_by_direction[index]=now;
   }
}

// Call only after acquiring the shared entry lock and before any order
// request has been sent. Preserve the signal for retry if this save works.
bool V28_KeepSignalPendingForRetry(const string reason)
{
   // No request is pending at the server. Clear the IN_PROGRESS timestamp
   // when returning this signal to the retryable UNPROCESSED state.
   g_setup_entry_status=V28_ENTRY_UNPROCESSED;
   g_pending_entry_signal_time=0;
   if(!V29_SaveM5TriggerSnapshot(g_m5,g_setup_entry_status,
         g_entry_count,g_last_entry_signal_time,g_pending_entry_signal_time))
   {
      V28_BlockNewEntries("Could not persist retryable M5 signal state");
      Print("V29 CRITICAL: retryable M5 signal state could not be persisted.");
      return false;
   }
   V28_StoreActiveDirection();
   V28_LogTemporaryEntryBlock(reason);
   return true;
}

// Advance to a new M5 setup after a signal has been definitively consumed.
// A fresh ID is required because the persistence layer forbids cursor regression
// within the same setup ID.
bool V29_AdvanceM5SetupAfterConsumption(const ulong old_setup_id,
                                        const int direction,
                                        const datetime consumed_signal_time,
                                        const string event_step,
                                        const string reason)
{
   const datetime previous_activation=g_m5.activation_time;
   const datetime now=TimeCurrent();
   if(old_setup_id==0 || g_m5.m5_setup_id!=old_setup_id ||
      g_m5.direction!=direction || consumed_signal_time<=0 ||
      previous_activation<=0 || now<=previous_activation ||
      (direction!=V28_SETUP_BUY && direction!=V28_SETUP_SELL))
   {
      V28_BlockNewEntries("Cannot safely advance consumed M5 signal: invalid identity or clock");
      return false;
   }

   const ulong next_id=V29_CreateM5SetupId(now,direction);
   if(next_id==0 || next_id==old_setup_id)
   {
      V28_BlockNewEntries("Cannot create a distinct M5 setup after signal consumption");
      return false;
   }

   if(consumed_signal_time>g_last_entry_signal_time)
      g_last_entry_signal_time=consumed_signal_time;
   g_pending_entry_signal_time=0;
   g_setup_entry_status=V28_ENTRY_UNPROCESSED;
   V28_ResetM5Trigger(g_m5,InpSymbol,next_id,direction,now);

   if(!V29_SaveM5TriggerSnapshot(g_m5,g_setup_entry_status,
         g_entry_count,g_last_entry_signal_time,g_pending_entry_signal_time))
   {
      V28_BlockNewEntries("Consumed M5 signal/new setup could not be persisted");
      Print("V29 CRITICAL: consumed M5 signal could not be durably advanced to a new setup.");
      return false;
   }

   V28_StoreActiveDirection();
   V29_LogTradingEvent(InpSymbol,old_setup_id,direction,PERIOD_M5,
      event_step,"INFORMATION",reason,
      StringFormat("consumed signal %s; new M5 setup=%I64u activated at %s",
         TimeToString(consumed_signal_time,TIME_DATE|TIME_MINUTES),
         next_id,TimeToString(now,TIME_DATE|TIME_SECONDS)));
   return true;
}

// Repair a legacy M5 snapshot where a terminal REJECTED status was
// persisted beside a still-confirmed/cancelled trigger. Never repair an
// IN_PROGRESS or pending-intent state automatically: its server outcome may
// be uncertain and must remain fail-closed.
bool V29_RepairRejectedM5Snapshot(const int direction)
{
   const int side=V28_DirectionIndex(direction);
   if(side<0 || side>1)
      return false;
   if(g_entry_status_by_direction[side]!=V28_ENTRY_REJECTED)
      return true;

   const ulong old_id=g_m5_by_direction[side].m5_setup_id;
   if(g_pending_entry_signal_time_by_direction[side]>0)
   {
      V29_LogTradingEvent(InpSymbol,old_id,direction,PERIOD_M5,
         "M5_STATE_RECOVERY","BLOCKED",
         "Rejected snapshot still contains a pending execution timestamp",
         "manual reconciliation required; no automatic reset");
      V28_BlockNewEntries("Rejected M5 snapshot contains a pending execution timestamp; execution outcome is uncertain");
      return false;
   }

   const V28_M5State old_state=g_m5_by_direction[side].state;
   if(old_state==V28_M5_SIGNAL_CONFIRMED ||
      old_state==V28_M5_CANCELLED ||
      old_state==V28_M5_INACTIVE)
   {
      const datetime now=TimeCurrent();
      if(now<=0 || now<=g_m5_by_direction[side].activation_time)
      {
         V28_BlockNewEntries("Cannot safely re-arm a legacy rejected M5 snapshot: server clock/activation is invalid");
         return false;
      }
      const ulong new_id=V29_CreateM5SetupId(now,direction);
      if(new_id==0 || new_id==old_id)
      {
         V28_BlockNewEntries("Cannot create a distinct M5 setup while repairing a rejected snapshot");
         return false;
      }
      V28_ResetM5Trigger(g_m5_by_direction[side],InpSymbol,
                         new_id,direction,now);
   }

   g_entry_status_by_direction[side]=V28_ENTRY_UNPROCESSED;
   g_pending_entry_signal_time_by_direction[side]=0;
   if(!V29_SaveM5TriggerSnapshot(g_m5_by_direction[side],
         g_entry_status_by_direction[side],
         g_entry_count_by_direction[side],
         g_last_entry_signal_time_by_direction[side],
         g_pending_entry_signal_time_by_direction[side]))
   {
      V28_BlockNewEntries("Legacy rejected M5 snapshot repair could not be persisted");
      return false;
   }

   V29_LogTradingEvent(InpSymbol,old_id,direction,PERIOD_M5,
      "M5_STATE_RECOVERY","INFORMATION",
      "Legacy REJECTED status repaired without replaying a rejected signal",
      StringFormat("new_setup=%I64u | trigger_state=%d",
         g_m5_by_direction[side].m5_setup_id,
         (int)g_m5_by_direction[side].state));
   return true;
}

bool V29_ConsumeRejectedIntent(V29_ExecutionIntent &intent,
                                   const int direction,
                                   const datetime pending_time,
                                   const string reason,
                                   const bool keep_global_block)
{
   if(g_m5.m5_setup_id==0 || g_m5.direction!=direction ||
      intent.setup_id!=g_m5.m5_setup_id ||
      intent.signal_time!=pending_time || intent.direction!=direction)
   {
      g_v29_unresolved_intent=true;
      V28_BlockNewEntries("Execution or account state uncertain: rejected intent does not match the active M5 identity");
      return false;
   }

   intent.state=V29_INTENT_REJECTED;
   if(!V29_SaveExecutionIntent(intent))
   {
      g_v29_unresolved_intent=true;
      V28_BlockNewEntries("Execution or account state uncertain: rejected execution intent could not be persisted");
      return false;
   }

   // Consume only this M5 signal; M30 remains analytical.
   const ulong m5_id=g_m5.m5_setup_id;
   if(!V29_AdvanceM5SetupAfterConsumption(m5_id,direction,pending_time,
         "ORDER_RECOVERY",reason))
   {
      g_v29_unresolved_intent=true;
      V28_BlockNewEntries("Execution or account state uncertain: rejected M5 signal could not be committed");
      return false;
   }

   g_v29_reconciliation_resolved=true;
   if(keep_global_block)
      V28_BlockNewEntries(reason);
   Print("V29 recovered execution was rejected and the M5 signal was consumed: "+reason);
   return true;
}

// Record a server-confirmed fill that has no remaining live position because
// it was closed by SL/TP, manual action, or the emergency-protection path.
// A filled order must never be relabeled REJECTED merely because no position
// remains after recovery.
bool V29_ConsumeCompletedFill(V29_ExecutionIntent &intent,
                              const int direction,
                              const datetime pending_time,
                              const string reason)
{
   if(g_m5.m5_setup_id==0 || g_m5.direction!=direction ||
      intent.setup_id!=g_m5.m5_setup_id ||
      intent.signal_time!=pending_time || intent.direction!=direction ||
      pending_time<=0)
   {
      g_v29_unresolved_intent=true;
      V28_BlockNewEntries("Execution or account state uncertain: completed fill does not match the active M5 identity");
      return false;
   }

   intent.state=V29_INTENT_FILLED;
   if(!V29_SaveExecutionIntent(intent))
   {
      g_v29_unresolved_intent=true;
      V28_BlockNewEntries("Execution or account state uncertain: completed-fill intent status could not be persisted");
      return false;
   }

   const ulong m5_id=g_m5.m5_setup_id;
   g_entry_count++;
   if(!V29_AdvanceM5SetupAfterConsumption(m5_id,direction,pending_time,
         "ORDER_RECOVERY",reason))
   {
      g_v29_unresolved_intent=true;
      V28_BlockNewEntries("Execution or account state uncertain: completed-fill M5 signal could not be committed");
      return false;
   }

   g_v29_reconciliation_resolved=true;
   PrintFormat("V29 recovered completed fill | M5_setup=%I64u | order=%I64u | signal=%s | %s",
      m5_id,intent.order_ticket,
      TimeToString(pending_time,TIME_DATE|TIME_MINUTES),reason);
   return true;
}

bool V29_ReconcilePendingIntentUnlocked(const int direction)
{
   V28_ActivateDirection(direction);
   if(g_setup_entry_status!=V28_ENTRY_IN_PROGRESS)
      return true;

   const datetime pending_time=g_pending_entry_signal_time;
   if(pending_time<=0 || g_m5.m5_setup_id==0 || g_m5.direction!=direction || g_m5.signal_time!=pending_time)
   {
      g_v29_unresolved_intent=true;
      V28_BlockNewEntries("Execution or account state uncertain: pending M5 signal identity is missing");
      return false;
   }

   V29_ExecutionIntent intent;
   const bool persistence_was_corrupt=g_v29_persistence_corrupt;
   const int intent_status=V29_LoadExecutionIntent(
      InpSymbol,g_m5.m5_setup_id,pending_time,intent);
   if(intent_status!=1)
   {
      const string intent_file_name=V29_IntentFileName(
         InpSymbol,g_m5.m5_setup_id,pending_time);
      const bool recoverable_intent_corruption=
         (intent_status<0 &&
          (g_v29_persistence_reason=="Execution-intent snapshot fields or identity are invalid" ||
           g_v29_persistence_reason=="Execution-intent snapshot failed semantic validation" ||
           (intent_file_name!="" &&
            StringFind(g_v29_persistence_reason,intent_file_name)>=0)));
      const bool intent_rebuilt=
         (intent_status==0 || recoverable_intent_corruption) &&
         V29_RebuildExecutionIntentFromServer(
            InpSymbol,g_m5.m5_setup_id,pending_time,direction,
            InpAggregateRiskCapPercent,(int)InpTakeProfitMode,
            InpBreakEvenTriggerR,InpEnableATRTrailing,
            InpTrailingATRMultiple,intent) &&
         V29_SaveExecutionIntent(intent);
      if(!intent_rebuilt)
      {
         g_v29_unresolved_intent=true;
         V28_BlockNewEntries("Execution or account state uncertain: durable intent is missing/corrupt and no unique exact-comment server order could be rebuilt");
         return false;
      }

      // Clear only the corruption flag created by this exact intent record.
      // Never clear a pre-existing or unrelated persistence failure.
      if(!persistence_was_corrupt && recoverable_intent_corruption &&
         (g_v29_persistence_reason=="Execution-intent snapshot fields or identity are invalid" ||
          g_v29_persistence_reason=="Execution-intent snapshot failed semantic validation"))
      {
         g_v29_persistence_corrupt=false;
         g_v29_persistence_reason="";
      }
      PrintFormat("V29 recovered missing/corrupt execution intent from one exact server order | setup=%I64u | order=%I64u | direction=%s",
         intent.setup_id,intent.order_ticket,
         (direction==V28_SETUP_BUY ? "BUY" : "SELL"));
   }

   // PREPARED_SAFE is durably written before the M5 IN_PROGRESS snapshot.
   // The sender must persist SUBMITTING before calling OrderSend. Therefore
   // this state proves that no server request was issued and the M5 signal
   // can safely return to UNPROCESSED after a restart.
   if(intent.state==V29_INTENT_PREPARED_SAFE)
   {
      const int previous_status=g_setup_entry_status;
      const datetime previous_pending=g_pending_entry_signal_time;
      g_setup_entry_status=V28_ENTRY_UNPROCESSED;
      g_pending_entry_signal_time=0;
      if(!V29_SaveM5TriggerSnapshot(g_m5,g_setup_entry_status,
            g_entry_count,g_last_entry_signal_time,
            g_pending_entry_signal_time))
      {
         g_setup_entry_status=previous_status;
         g_pending_entry_signal_time=previous_pending;
         V28_StoreActiveDirection();
         g_v29_unresolved_intent=true;
         V28_BlockNewEntries("Execution or account state uncertain: safe pre-send M5 reset could not be persisted");
         return false;
      }
      V28_StoreActiveDirection();
      g_v29_reconciliation_resolved=true;
      PrintFormat("V29 recovered a safe pre-send interruption; M5 signal restored to retryable state | direction=%s | setup=%I64u",
         (direction==V28_SETUP_BUY ? "BUY" : "SELL"),g_m5.m5_setup_id);
      return true;
   }

   if(intent.order_ticket==0)
   {
      if(!V29_FindOrderForIntent(intent) ||
         !V29_SaveExecutionIntent(intent))
      {
         g_v29_unresolved_intent=true;
         V28_BlockNewEntries("Execution or account state uncertain: no unique server order can be linked to the intent");
         return false;
      }
   }

   V28_ExecutionSnapshot snapshot;
   if(!V28_ReconcileOrder(intent.order_ticket,intent.deal_ticket,
                          InpSymbol,EA_MAGIC_NUMBER,snapshot) ||
      !snapshot.reliable)
   {
      g_v29_unresolved_intent=true;
      V28_BlockNewEntries("Execution or account state uncertain: server reconciliation is incomplete");
      return false;
   }

   const bool active_order_state=
      (snapshot.server_order_state==ORDER_STATE_STARTED ||
       snapshot.server_order_state==ORDER_STATE_PLACED ||
       snapshot.server_order_state==ORDER_STATE_PARTIAL ||
       snapshot.server_order_state==ORDER_STATE_REQUEST_ADD ||
       snapshot.server_order_state==ORDER_STATE_REQUEST_MODIFY ||
       snapshot.server_order_state==ORDER_STATE_REQUEST_CANCEL);
   const double request_volume_tolerance=MathMax(
      SymbolInfoDouble(InpSymbol,SYMBOL_VOLUME_STEP)*0.5,0.0000001);
   if(active_order_state &&
      MathAbs(snapshot.requested_volume-intent.volume)>
         request_volume_tolerance)
   {
      g_v29_unresolved_intent=true;
      V28_BlockNewEntries("Execution or account state uncertain: active server requested volume conflicts with the durable V29 execution intent");
      return false;
   }

   const bool partial_remainder_pending=
      (snapshot.state==V28_EXEC_PARTIAL &&
       snapshot.server_order_state==ORDER_STATE_PARTIAL &&
       snapshot.remaining_volume>SymbolInfoDouble(InpSymbol,SYMBOL_VOLUME_STEP)*0.5);

   if(snapshot.state==V28_EXEC_FILLED ||
      snapshot.state==V28_EXEC_PARTIAL)
   {
      if(intent.state==V29_INTENT_REJECTED &&
         !snapshot.position_found && snapshot.filled_volume>0.0 &&
         !partial_remainder_pending)
         return V29_ConsumeCompletedFill(intent,direction,pending_time,
            "Legacy rejected marker corrected: server history confirms a completed fill already closed before restart");
      if(snapshot.position_found)
      {
         if(snapshot.live_position_count<=0)
         {
            g_v29_unresolved_intent=true;
            V28_BlockNewEntries("Execution or account state uncertain: live position count is missing");
            return false;
         }
         double recovered_execution_risk=0.0;
         bool position_validation_ok=true;
         string validation_reason="";
         int protected_live_count=0;
         for(int p=0;p<snapshot.live_position_count;p++)
         {
            const ulong ticket=snapshot.live_position_tickets[p];
            const ulong identifier=snapshot.live_position_identifiers[p];
            if(ticket==0 || identifier==0 || !PositionSelectByTicket(ticket))
            {
               position_validation_ok=false;
               validation_reason="A recovered position ticket/identifier cannot be selected";
               break;
            }
            if((ulong)PositionGetInteger(POSITION_IDENTIFIER)!=identifier ||
               PositionGetString(POSITION_SYMBOL)!=InpSymbol ||
               (ulong)PositionGetInteger(POSITION_MAGIC)!=EA_MAGIC_NUMBER ||
               (PositionGetInteger(POSITION_TYPE)==POSITION_TYPE_BUY ? 1 : -1)!=intent.direction)
            {
               position_validation_ok=false;
               validation_reason="A recovered position identity does not match its durable intent";
               break;
            }
            V28_TradeExecutionResult protection;
            const bool protected_ok=V28_ProtectOrEmergencyClose(
               ticket,InpSymbol,EA_MAGIC_NUMBER,intent.stop_loss,
               InpMaxDeviationPoints,protection);
            if(protection.emergency_close_confirmed) continue;
            if(!protected_ok || !protection.protection_confirmed ||
               !PositionSelectByTicket(ticket))
            {
               position_validation_ok=false;
               validation_reason="A recovered position has no confirmed server-side protection: "+protection.reason;
               break;
            }
            const ENUM_POSITION_TYPE position_type=(ENUM_POSITION_TYPE)
               PositionGetInteger(POSITION_TYPE);
            const ENUM_ORDER_TYPE order_type=(position_type==POSITION_TYPE_BUY ?
               ORDER_TYPE_BUY : ORDER_TYPE_SELL);
            const double live_volume=PositionGetDouble(POSITION_VOLUME);
            const double live_entry=PositionGetDouble(POSITION_PRICE_OPEN);
            const double live_sl=PositionGetDouble(POSITION_SL);
            double pnl_at_sl=0.0;
            if(live_volume<=0.0 || live_entry<=0.0 || live_sl<=0.0 ||
               !OrderCalcProfit(order_type,InpSymbol,live_volume,
                  live_entry,live_sl,pnl_at_sl))
            {
               position_validation_ok=false;
               validation_reason="Actual risk of one recovered position could not be calculated";
               break;
            }
            // A recovered SL beyond break-even is valid and more
            // protective, not a wrong-side stop. OrderCalcProfit returns a
            // nonnegative result there, so its remaining downside risk is zero.
            recovered_execution_risk+=MathMax(0.0,-pnl_at_sl);
            protected_live_count++;
         }
         double inventory_risk=0.0;
         int inventory_count=0;
         string inventory_reason="";
         const bool inventory_ok=V28_BuildOwnedInventory(
            inventory_risk,inventory_count,inventory_reason);
         const double equity=AccountInfoDouble(ACCOUNT_EQUITY);
         const double aggregate_cap_money=equity*
            intent.aggregate_cap_percent/100.0;
         const double aggregate_tolerance=V29_RiskMoneyTolerance(aggregate_cap_money);
         // intent.max_risk_money is the 20% normal sizing reference, not a
         // per-order hard cap. Broker-minimum volume may exceed it. Recovery
         // therefore enforces the shared aggregate ceiling and position limit,
         // matching the live post-fill path.
         const bool risk_within_budget=(position_validation_ok && inventory_ok &&
            equity>0.0 &&
            inventory_risk<=aggregate_cap_money+aggregate_tolerance &&
            inventory_count<=InpMaxOpenPositions);
         PrintFormat("V29 RECOVERY PER-ORDER RISK INFO | actual=%.2f | sizing_reference=%.2f | aggregate=%.2f/%.2f | positions=%d/%d",
            recovered_execution_risk,intent.max_risk_money,
            inventory_risk,aggregate_cap_money,inventory_count,
            InpMaxOpenPositions);
         if(!risk_within_budget)
         {
            string risk_reason=validation_reason;
            if(risk_reason=="")
            {
               if(!inventory_ok)
                  risk_reason="Owned-position risk inventory is unreliable after restart: "+inventory_reason;
               else if(inventory_risk>aggregate_cap_money+aggregate_tolerance)
                  risk_reason="Recovered execution exceeds the persisted account aggregate risk ceiling";
               else if(inventory_count>InpMaxOpenPositions)
                  risk_reason="Recovered execution exceeds the configured maximum number of concurrent EA positions";
               else
                  risk_reason="Recovered execution risk validation failed";
            }
            bool all_closed=true;
            string close_reason="";
            for(int p=0;p<snapshot.live_position_count;p++)
            {
               const ulong ticket=snapshot.live_position_tickets[p];
               if(ticket==0 || !PositionSelectByTicket(ticket)) continue;
               string one_close_reason;
               if(!V28_ForceClosePosition(ticket,InpSymbol,EA_MAGIC_NUMBER,
                     InpMaxDeviationPoints,one_close_reason))
               {
                  all_closed=false;
                  close_reason+=" | "+one_close_reason;
               }
            }
            double residual_risk=0.0;
            int residual_count=0;
            string residual_reason="";
            const bool residual_ok=V28_BuildOwnedInventory(
               residual_risk,residual_count,residual_reason);
            const bool residual_within=(residual_ok && equity>0.0 &&
               residual_risk<=aggregate_cap_money+aggregate_tolerance);
            if(!all_closed || !residual_within)
            {
               g_v29_unresolved_intent=true;
               Print("V29 POSITION RECOVERY WARNING: emergency close or residual-risk verification needs retry; no global entry lock is created. "+
                  risk_reason+" | "+close_reason+" | "+residual_reason);
               return false;
            }
            if(partial_remainder_pending)
            {
               g_v29_unresolved_intent=true;
               V28_BlockNewEntries("Execution or account state uncertain: recovered positions were closed, but the server order still has an unfilled remainder");
               return false;
            }
            return V29_ConsumeCompletedFill(intent,direction,pending_time,
               "Server fill was emergency-closed during risk recovery: "+risk_reason);
         }
         if(protected_live_count<=0)
         {
            if(partial_remainder_pending)
            {
               g_v29_unresolved_intent=true;
               V28_BlockNewEntries("Execution or account state uncertain: no recovered position remains, but the server order still has an unfilled remainder");
               return false;
            }
            return V29_ConsumeCompletedFill(intent,direction,pending_time,
               "Server fill was already closed or emergency-closed; no live position remains");
         }
         for(int p=0;p<snapshot.live_position_count;p++)
         {
            const ulong ticket=snapshot.live_position_tickets[p];
            if(ticket==0 || !PositionSelectByTicket(ticket)) continue;
            const ulong identifier=(ulong)PositionGetInteger(POSITION_IDENTIFIER);
            V28_PositionPlan plan;
            plan.position_identifier=identifier;
            plan.symbol=InpSymbol;
            plan.direction=intent.direction;
            plan.initial_entry=PositionGetDouble(POSITION_PRICE_OPEN);
            plan.initial_sl=PositionGetDouble(POSITION_SL);
            plan.initial_tp=PositionGetDouble(POSITION_TP);
            plan.initial_volume=PositionGetDouble(POSITION_VOLUME);
            plan.initial_risk_distance=MathAbs(plan.initial_entry-plan.initial_sl);
            plan.tp_mode=intent.tp_mode;
            plan.be_trigger_r=intent.be_trigger_r;
            plan.trailing_enabled=intent.trailing_enabled;
            plan.trailing_atr_multiple=intent.trailing_atr_multiple;
            plan.revision=(long)TimeLocal();
            if(identifier==0 || plan.initial_entry<=0.0 ||
               plan.initial_sl<=0.0 || plan.initial_risk_distance<=0.0 ||
               !V28_SavePositionPlan(EA_MAGIC_NUMBER,plan))
            {
               g_v29_unresolved_intent=true;
               V28_BlockNewEntries("Execution or account state uncertain: one recovered position management plan could not be persisted");
               return false;
            }
         }
      }

      if(partial_remainder_pending)
      {
         g_v29_unresolved_intent=true;
         V28_BlockNewEntries("Execution or account state uncertain: current partial-fill positions are protected and planned, but the server order still has an unfilled remainder");
         return false;
      }

      intent.state=V29_INTENT_FILLED;
      if(!V29_SaveExecutionIntent(intent))
      {
         g_v29_unresolved_intent=true;
         V28_BlockNewEntries("Execution or account state uncertain: filled intent status could not be persisted");
         return false;
      }

      const ulong m5_id=g_m5.m5_setup_id;
      g_entry_count++;
      if(!V29_AdvanceM5SetupAfterConsumption(m5_id,direction,pending_time,
            "ORDER_RECOVERY","M5 signal consumed after recovered server fill"))
      {
         g_v29_unresolved_intent=true;
         V28_BlockNewEntries("Execution or account state uncertain: reconciled fill could not be committed to M5 snapshot");
         return false;
      }
      g_v29_reconciliation_resolved=true;
      PrintFormat("V29 recovered filled execution after restart | M5_setup=%I64u | order=%I64u | signal=%s",
         m5_id,intent.order_ticket,
         TimeToString(pending_time,TIME_DATE|TIME_MINUTES));
      return true;
   }

      // A confirmed fill may already have been closed by SL, TP or a manual
      // action before a restart. If server history is reliable and no live
      // remainder/position exists, consume the M5 signal as a completed fill;
      // do not leave the EA permanently blocked waiting for a vanished position.
      if(!snapshot.position_found &&
         snapshot.filled_volume>0.0 &&
         !partial_remainder_pending)
      {
         return V29_ConsumeCompletedFill(intent,direction,pending_time,
            "Confirmed server fill recovered; no live position remains");
      }

   if(snapshot.state==V28_EXEC_REJECTED ||
      snapshot.state==V28_EXEC_CANCELLED)
      return V29_ConsumeRejectedIntent(intent,direction,pending_time,
         "Server confirmed the entry order was rejected or cancelled without a fill",false);

   g_v29_unresolved_intent=true;
   V28_BlockNewEntries("Execution or account state uncertain: server order is still pending or ambiguous");
   return false;
}

bool V29_ReconcilePendingIntent(const int direction)
{
   V28_ActivateDirection(direction);
   if(g_setup_entry_status!=V28_ENTRY_IN_PROGRESS)
      return true;

   if(!V28_TryAcquireEntryLock(120))
   {
      g_v29_reconciliation_deferred=true;
      Print("V29: startup intent reconciliation deferred because another instance holds the shared entry lock; no permanent block is created for lock contention alone.");
      return false;
   }

   // Reload the authoritative M5 snapshot under the shared entry lock.
   const int side=V28_DirectionIndex(direction);
   int restored_status=V28_ENTRY_UNPROCESSED;
   int restored_count=0;
   datetime consumed_time=0;
   datetime pending_time=0;
   const int restore_status=V29_RestoreM5TriggerSnapshot(
      InpSymbol,direction,g_m5_by_direction[side],restored_status,
      restored_count,consumed_time,pending_time);
   bool reconciled=false;
   if(restore_status!=1 || g_m5_by_direction[side].m5_setup_id==0 ||
      g_m5_by_direction[side].direction!=direction ||
      restored_status!=V28_ENTRY_IN_PROGRESS || pending_time<=0)
   {
      g_v29_unresolved_intent=true;
      V28_ActivateDirection(direction);
      V28_BlockNewEntries("Execution or account state uncertain: authoritative M5 snapshot is missing, corrupt, or has no pending intent");
   }
   else
   {
      g_entry_status_by_direction[side]=restored_status;
      g_entry_count_by_direction[side]=restored_count;
      g_last_entry_signal_time_by_direction[side]=consumed_time;
      g_pending_entry_signal_time_by_direction[side]=pending_time;
      V28_ActivateDirection(direction);
      reconciled=V29_ReconcilePendingIntentUnlocked(direction);
   }

   const bool released=V28_ReleaseEntryLock();
   if(!released)
   {
      g_v29_reconciliation_deferred=true;
      Print("V29 WARNING: startup reconciliation lock release failed; the 120-second lease will expire. No permanent entry block is created for release failure alone.");
   }
   return reconciled;
}

bool V29_ReconcileAllPendingIntents()
{
   g_v29_unresolved_intent=false;
   g_v29_reconciliation_resolved=false;
   g_v29_reconciliation_deferred=false;
   const bool buy_ok=V29_ReconcilePendingIntent(V28_SETUP_BUY);
   const bool sell_ok=V29_ReconcilePendingIntent(V28_SETUP_SELL);
   const bool fully_resolved=(buy_ok && sell_ok &&
      !g_v29_unresolved_intent &&
      !g_v29_reconciliation_deferred &&
      !g_v29_persistence_corrupt);
   if(fully_resolved)
   {
      // Both BUY and SELL snapshots were checked. If neither contains an
      // IN_PROGRESS signal, the absence of pending intents is itself a
      // completed reconciliation and may release an old uncertainty block.
      g_v29_reconciliation_resolved=true;
      Print("V29 startup reconciliation completed: no unresolved BUY/SELL execution intents remain.");
   }
   return fully_resolved;
}

string V29_BarCursorKey(const string symbol,
                          const ENUM_TIMEFRAMES timeframe,
                          const int direction)
{
   return StringFormat("V29.CUR.%I64d.%u.%d.%d",
      AccountInfoInteger(ACCOUNT_LOGIN),V28_SymbolHash(symbol),
      (int)timeframe,direction);
}

datetime V29_LoadBarCursor(const string symbol,
                           const ENUM_TIMEFRAMES timeframe,
                           const int direction)
{
   const string file_name=V29_CursorStateFile(symbol,timeframe,direction);
   string body;
   const int file_status=V29_ReadAtomicRecord(file_name,body);
   if(file_status<0) return 0;
   if(file_status==1)
   {
      string fields[];
      if(StringSplit(body,'|',fields)!=3 ||
         (int)StringToInteger(fields[0])!=(int)timeframe ||
         (int)StringToInteger(fields[1])!=direction)
      {
         g_v29_persistence_corrupt=true;
         g_v29_persistence_reason="Bar cursor snapshot fields are incomplete or mismatched";
         return 0;
      }
      datetime saved=(datetime)StringToInteger(fields[2]);
      if(saved<=0)
      {
         g_v29_persistence_corrupt=true;
         g_v29_persistence_reason="Bar cursor snapshot contains an invalid timestamp";
         return 0;
      }

      // M5 state is committed before its cursor. If the terminal stops
      // between those durable writes, resume from the newer M5 checkpoint.
      if(timeframe==PERIOD_M5)
      {
         const int side=V28_DirectionIndex(direction);
         if(side>=0 && side<2 &&
            g_m5_by_direction[side].last_processed_bar>saved)
         {
            const datetime state_cursor=
               g_m5_by_direction[side].last_processed_bar;
            if(!V29_SaveBarCursor(symbol,timeframe,direction,state_cursor))
            {
               g_v29_persistence_corrupt=true;
               g_v29_persistence_reason=
                  "M5 state checkpoint is newer than cursor but cursor reconciliation failed";
               return 0;
            }
            PrintFormat("V29 M5 cursor reconciled from durable trigger state | direction=%s | old=%s | recovered=%s",
               (direction==V28_SETUP_BUY ? "BUY" : "SELL"),
               TimeToString(saved,TIME_DATE|TIME_MINUTES),
               TimeToString(state_cursor,TIME_DATE|TIME_MINUTES));
            saved=state_cursor;
         }
      }
      const int saved_shift=iBarShift(symbol,timeframe,saved,true);
      if(saved_shift<1)
         PrintFormat("V29 cursor history unavailable | TF=%d | saved=%s",
                     (int)timeframe,TimeToString(saved,TIME_DATE|TIME_MINUTES));
      return saved;
   }

   // If the M5 cursor file is absent but its independent trigger snapshot
   // survived, resume from the last candle committed by that snapshot.
   if(timeframe==PERIOD_M5)
   {
      const int side=V28_DirectionIndex(direction);
      if(side>=0 && side<2 &&
         g_m5_by_direction[side].last_processed_bar>0)
      {
         const datetime state_cursor=
            g_m5_by_direction[side].last_processed_bar;
         if(V29_SaveBarCursor(symbol,timeframe,direction,state_cursor))
         {
            PrintFormat("V29 M5 cursor recovered from durable trigger snapshot | direction=%s | recovered=%s",
               (direction==V28_SETUP_BUY ? "BUY" : "SELL"),
               TimeToString(state_cursor,TIME_DATE|TIME_MINUTES));
            return state_cursor;
         }
         g_v29_persistence_corrupt=true;
         g_v29_persistence_reason=
            "M5 cursor file is missing and recovery from trigger snapshot could not be persisted";
         return 0;
      }
   }

   // One-time migration from the former terminal-global cursor store.
   const string legacy_key=V29_BarCursorKey(symbol,timeframe,direction);
   if(GlobalVariableCheck(legacy_key))
   {
      const datetime legacy=(datetime)GlobalVariableGet(legacy_key);
      if(legacy>0)
      {
         if(!V29_SaveBarCursor(symbol,timeframe,direction,legacy))
         {
            g_v29_persistence_corrupt=true;
            g_v29_persistence_reason="Legacy bar cursor could not be migrated to durable storage";
            return 0;
         }
         return legacy;
      }
   }

   // No durable M5 checkpoint (or genuine first-start state): start at the
   // latest closed bar so a new setup is not backfilled with stale candles.
   const datetime latest=iTime(symbol,timeframe,1);
   if(latest>0 && V29_SaveBarCursor(symbol,timeframe,direction,latest))
      return latest;
   return 0;
}

bool V29_SaveBarCursor(const string symbol,
                       const ENUM_TIMEFRAMES timeframe,
                       const int direction,
                       const datetime bar_time)
{
   if(symbol=="" || bar_time<=0) return false;
   const string key=V29_BarCursorKey(symbol,timeframe,direction);
   const string file_name=V29_CursorStateFile(symbol,timeframe,direction);
   const string lock_base=V28_SetupKey(
      symbol,StringFormat("CUR.%d.%d",(int)timeframe,direction));
   double lease_value=0.0;
   if(!V28_AcquireSetupWriteLock(lock_base,lease_value))
      return false;

   bool saved=false;
   string body;
   const int file_status=V29_ReadAtomicRecord(file_name,body);
   if(file_status<0)
   {
      V28_ReleaseSetupWriteLock(lock_base,lease_value);
      return false;
   }
   if(file_status==1)
   {
      string fields[];
      if(StringSplit(body,'|',fields)!=3 ||
         (int)StringToInteger(fields[0])!=(int)timeframe ||
         (int)StringToInteger(fields[1])!=direction)
      {
         g_v29_persistence_corrupt=true;
         g_v29_persistence_reason="Bar cursor snapshot identity mismatch during write";
         V28_ReleaseSetupWriteLock(lock_base,lease_value);
         return false;
      }
      const datetime current=(datetime)StringToInteger(fields[2]);
      if(current>bar_time)
      {
         PrintFormat("V29 cursor regression rejected | TF=%d | direction=%d | current=%s | incoming=%s",
            (int)timeframe,direction,
            TimeToString(current,TIME_DATE|TIME_MINUTES),
            TimeToString(bar_time,TIME_DATE|TIME_MINUTES));
         V28_ReleaseSetupWriteLock(lock_base,lease_value);
         return false;
      }
      if(current==bar_time)
      {
         V28_ReleaseSetupWriteLock(lock_base,lease_value);
         return true;
      }
   }
   else if(GlobalVariableCheck(key) &&
           (datetime)GlobalVariableGet(key)>bar_time)
   {
      V28_ReleaseSetupWriteLock(lock_base,lease_value);
      return false;
   }

   const string next_body=StringFormat("%d|%d|%I64d",
      (int)timeframe,direction,(long)bar_time);
   saved=V29_WriteAtomicRecord(file_name,next_body);
   if(saved)
   {
      // Keep the old terminal-global value as a cache/rollback aid only.
      if(GlobalVariableSet(key,(double)bar_time)==0)
         Print("V29 WARNING: durable cursor saved, but legacy terminal-global cache could not be updated.");
      else
         GlobalVariablesFlush();
   }
   V28_ReleaseSetupWriteLock(lock_base,lease_value);
   return saved;
}

bool V29_GetNextClosedBarAfter(const string symbol,
                               const ENUM_TIMEFRAMES timeframe,
                               const datetime last_processed,
                               const datetime latest_closed,
                               MqlRates &bar)
{
   if(last_processed<=0 || latest_closed<=last_processed)
      return false;
   const int cursor_shift=iBarShift(symbol,timeframe,last_processed,true);
   if(cursor_shift<2)
   {
      // A missing/too-recent cursor is a data-history problem, not a normal
      // "no new bar" condition. Keep the cursor unchanged and report it
      // periodically so the engine can retry after history synchronization.
      static datetime last_cursor_warning_m5=0;
      static datetime last_cursor_warning_h1=0;
      static datetime last_cursor_warning_m30=0;
      static datetime last_cursor_warning_h4=0;
      static datetime last_cursor_warning_other=0;
      const datetime warning_time=TimeCurrent();
      bool should_warn=false;
      if(timeframe==PERIOD_M5)
      {
         should_warn=(last_cursor_warning_m5==0 || warning_time-last_cursor_warning_m5>=60);
         if(should_warn) last_cursor_warning_m5=(warning_time>0 ? warning_time : 1);
      }
      else if(timeframe==PERIOD_H1)
      {
         should_warn=(last_cursor_warning_h1==0 || warning_time-last_cursor_warning_h1>=60);
         if(should_warn) last_cursor_warning_h1=(warning_time>0 ? warning_time : 1);
      }
      else if(timeframe==PERIOD_M30)
      {
         should_warn=(last_cursor_warning_m30==0 || warning_time-last_cursor_warning_m30>=60);
         if(should_warn) last_cursor_warning_m30=(warning_time>0 ? warning_time : 1);
      }
      else if(timeframe==PERIOD_H4)
      {
         should_warn=(last_cursor_warning_h4==0 || warning_time-last_cursor_warning_h4>=60);
         if(should_warn) last_cursor_warning_h4=(warning_time>0 ? warning_time : 1);
      }
      else
      {
         should_warn=(last_cursor_warning_other==0 || warning_time-last_cursor_warning_other>=60);
         if(should_warn) last_cursor_warning_other=(warning_time>0 ? warning_time : 1);
      }
      if(should_warn)
      {
         PrintFormat("V29 CURSOR HISTORY ERROR | %s | TF=%d | cursor=%s | latest_closed=%s | shift=%d | history must synchronize; cursor not advanced",
            symbol,(int)timeframe,
            TimeToString(last_processed,TIME_DATE|TIME_MINUTES),
            TimeToString(latest_closed,TIME_DATE|TIME_MINUTES),
            cursor_shift);
         if(timeframe==PERIOD_M5)
            V29_LogTradingEvent(symbol,g_m5.m5_setup_id,
               g_active_setup_direction,PERIOD_M5,"M5_CURSOR","WAIT",
               "Last processed M5 candle is missing from synchronized history",
               StringFormat("cursor=%s | latest_closed=%s | shift=%d | cursor unchanged",
                  TimeToString(last_processed,TIME_DATE|TIME_MINUTES),
                  TimeToString(latest_closed,TIME_DATE|TIME_MINUTES),
                  cursor_shift));
      }
      return false;
   }
   const int next_shift=cursor_shift-1;
   if(next_shift<1)
      return false;
   MqlRates rates[];
   ArraySetAsSeries(rates,true);
   if(CopyRates(symbol,timeframe,next_shift,1,rates)!=1)
   {
      if(timeframe==PERIOD_M5)
         V29_LogTradingEvent(symbol,g_m5.m5_setup_id,
            g_active_setup_direction,PERIOD_M5,"M5_DATA","WAIT",
            "Next closed M5 candle could not be loaded from synchronized history",
            StringFormat("cursor=%s | next_shift=%d | cursor unchanged",
               TimeToString(last_processed,TIME_DATE|TIME_MINUTES),
               next_shift));
      return false;
   }
   bar=rates[0];
   return (bar.time>last_processed && bar.time<=latest_closed);
}

//+------------------------------------------------------------------+
//| H4/H1 context classification (informational; never an entry gate) |
//+------------------------------------------------------------------+
bool V28_ProcessH1Bar(const MqlRates &h1bar)
{
   if(h1bar.time<=0)
      return false;

   // H4 is refreshed for context only; it never controls H1 or M5 entries.
   V28_StructureSnapshot h4;
   if(V28_GetH4Bias(InpSymbol,InpH4PivotLeft,InpH4PivotRight,
                    InpStructureLookback,h4) && h4.reliable)
      g_h4_bias=h4.bias;
   else
      g_h4_bias=V28_BIAS_NEUTRAL;

   // H1 is a simple, non-repainting structure label based on confirmed pivots.
   V28_SwingPoint latest_high,previous_high,latest_low,previous_low;
   const int highs_status=V28_GetLastTwoPivotsStatus(
      InpSymbol,PERIOD_H1,true,InpH1PivotSize,InpH1PivotSize,
      InpStructureLookback,latest_high,previous_high);
   const int lows_status=V28_GetLastTwoPivotsStatus(
      InpSymbol,PERIOD_H1,false,InpH1PivotSize,InpH1PivotSize,
      InpStructureLookback,latest_low,previous_low);

   // Missing/unsynchronized history is retryable; valid but sparse history
   // is simply neutral and must not become an entry dependency.
   if(highs_status<0 || lows_status<0)
   {
      PrintFormat("V29 H1 context WAIT | H4=%d | H1 history unavailable/not synchronized; cursor unchanged; M5 independent",
                  (int)g_h4_bias);
      return false;
   }
   if(highs_status==0 || lows_status==0)
   {
      PrintFormat("V29 H1 context | H4=%d | H1=neutral (insufficient confirmed pivots) | informational only; M5 independent",
                  (int)g_h4_bias);
      return true;
   }

   const bool higher_high=latest_high.price>previous_high.price;
   const bool higher_low=latest_low.price>previous_low.price;
   const bool lower_high=latest_high.price<previous_high.price;
   const bool lower_low=latest_low.price<previous_low.price;

   V28_MarketBias h1_bias=V28_BIAS_NEUTRAL;
   if(higher_high && higher_low)
      h1_bias=V28_BIAS_BULLISH;
   else if(lower_high && lower_low)
      h1_bias=V28_BIAS_BEARISH;

   PrintFormat("V29 H1 context | H4=%d | H1=%d | informational only; M5 independent",
               (int)g_h4_bias,(int)h1_bias);
   return true;
}

//+------------------------------------------------------------------+
//| M30 informational structure context (never an entry condition)   |
//+------------------------------------------------------------------+
bool V29_ProcessM30Bar(const MqlRates &bar)
{
   if(bar.time<=0) return false;
   MqlRates m30_history[];
   if(!V28_LoadRates(InpSymbol,PERIOD_M30,InpStructureLookback,m30_history))
   {
      V29_LogTradingEvent(InpSymbol,0,0,PERIOD_M30,"M30_CONTEXT","WAIT",
         "M30 history is unavailable or not synchronized",
         StringFormat("bar=%s | cursor unchanged | M5 remains independent",
            TimeToString(bar.time,TIME_DATE|TIME_MINUTES)));
      return false;
   }
   V28_SwingPoint latest_high,previous_high,latest_low,previous_low;
   const bool have_highs=V28_GetLastTwoPivots(InpSymbol,PERIOD_M30,true,
      InpM30PivotSize,InpM30PivotSize,InpStructureLookback,latest_high,previous_high);
   const bool have_lows=V28_GetLastTwoPivots(InpSymbol,PERIOD_M30,false,
      InpM30PivotSize,InpM30PivotSize,InpStructureLookback,latest_low,previous_low);
   if(!have_highs || !have_lows)
   {
      V29_LogTradingEvent(InpSymbol,0,0,PERIOD_M30,"M30_CONTEXT","INFORMATION",
         "No complete pair of confirmed M30 highs/lows; context is neutral",
         StringFormat("bar=%s | insufficient confirmed pivots | M5 independent",
            TimeToString(bar.time,TIME_DATE|TIME_MINUTES)));
      return true;
   }
   const bool higher_high=latest_high.price>previous_high.price;
   const bool higher_low=latest_low.price>previous_low.price;
   const bool lower_high=latest_high.price<previous_high.price;
   const bool lower_low=latest_low.price<previous_low.price;
   V28_MarketBias m30_bias=V28_BIAS_NEUTRAL;
   if(higher_high && higher_low) m30_bias=V28_BIAS_BULLISH;
   else if(lower_high && lower_low) m30_bias=V28_BIAS_BEARISH;
   const string label=(m30_bias==V28_BIAS_BULLISH ? "bullish" :
      (m30_bias==V28_BIAS_BEARISH ? "bearish" : "neutral"));
   const string detail=StringFormat(
      "bar=%s | latest_high=%.8f | previous_high=%.8f | latest_low=%.8f | previous_low=%.8f | context_only; M5 entry unaffected",
      TimeToString(bar.time,TIME_DATE|TIME_MINUTES),
      latest_high.price,previous_high.price,latest_low.price,previous_low.price);
   PrintFormat("V29 M30 context | bias=%s | informational only; M5 independent",label);
   V29_LogTradingEvent(InpSymbol,0,(int)m30_bias,PERIOD_M30,"M30_CONTEXT","INFORMATION",
      "Confirmed M30 structure classified as "+label,detail);
   return true;
}

//+------------------------------------------------------------------+
//| Entry validation, sizing, execution and persistence              |
//+------------------------------------------------------------------+
// Consume and re-arm a permanently rejected M5 signal through the same
// durable setup-advance path used after fills and server rejections.
bool V29_ConsumeRejectedM5Signal(const string reason)
{
   return V29_AdvanceM5SetupAfterConsumption(g_m5.m5_setup_id,
      g_m5.direction,g_m5.signal_time,"M5_REARM",reason);
}

bool V28_ExecuteConfirmedSignal(const double atr_m5)
{
   if(!InpEnableNewEntries)
   {
      // Keep the confirmed signal pending. If the user enables entries
      // later, OnTick can process it while it is still fresh.
      V28_LogTemporaryEntryBlock("New entries disabled by InpEnableNewEntries=false");
      return false;
   }

   if(g_v29_persistence_corrupt)
   {
      V28_BlockNewEntries(g_v29_persistence_reason);
      return false;
   }
   if(g_v29_reconciliation_deferred)
   {
      V28_LogTemporaryEntryBlock("Startup reconciliation is waiting for the shared entry lock");
      return false;
   }
   if(g_block_new_entries || V28_IsGlobalEntryBlocked())
   {
      V28_LogTemporaryEntryBlock("Global entry gate is active; new entries remain blocked");
      return false;
   }
   if(g_setup_entry_status!=V28_ENTRY_UNPROCESSED)
   {
      string entry_status_reason="M5 signal has a non-retryable execution status";
      switch(g_setup_entry_status)
      {
         case V28_ENTRY_IN_PROGRESS:
            entry_status_reason="M5 signal has an unresolved IN_PROGRESS execution; reconciliation must finish";
            break;
         case V28_ENTRY_EXECUTED:
            entry_status_reason="M5 signal was already executed; a new independent M5 signal is required";
            break;
         case V28_ENTRY_REJECTED:
            entry_status_reason="M5 signal was already rejected; a new independent M5 setup is required";
            break;
         case V28_ENTRY_CANCELLED:
            entry_status_reason="M5 signal was cancelled; a new independent M5 setup is required";
            break;
         case V28_ENTRY_EXPIRED:
            entry_status_reason="M5 signal expired; a new independent M5 setup is required";
            break;
      }
      V29_LogTradingEvent(InpSymbol,g_m5.m5_setup_id,g_m5.direction,
         PERIOD_M5,"ENTRY_STATE","BLOCKED",entry_status_reason,
         StringFormat("entry_status=%d; no new OrderSend request was issued",
            g_setup_entry_status));
      Print("V29 entry state: "+entry_status_reason);
      return false;
   }

   if(g_m5.state!=V28_M5_SIGNAL_CONFIRMED || g_m5.m5_setup_id==0 ||
      (g_m5.direction!=V28_SETUP_BUY && g_m5.direction!=V28_SETUP_SELL))
      return false;
   const int direction=g_m5.direction;
   const ulong m5_id=g_m5.m5_setup_id;

   if(g_account.login<=0 ||
      (ENUM_ACCOUNT_TRADE_MODE)AccountInfoInteger(ACCOUNT_TRADE_MODE)
         !=ACCOUNT_TRADE_MODE_DEMO)
   {
      V29_LogTradingEvent(InpSymbol,m5_id,direction,
         PERIOD_M5,"FINAL_VALIDATION","BLOCKED",
         "Entries are permitted on demo accounts only",
         "no order request was sent");
      Print("V29 SAFETY: entries are permitted on demo accounts only.");
      if(!V29_ConsumeRejectedM5Signal("Account is not demo; no order was sent"))
            return false;
      return false;
   }

   const datetime now=TimeCurrent();
   if(now<=0 || g_m5.signal_time<=0 || now<g_m5.signal_time ||
      now-g_m5.signal_time>=(datetime)(20*60))
   {
      if(!V29_ConsumeRejectedM5Signal("M5 signal exceeded the 20-minute validation window"))
            return false;
      V29_LogTradingEvent(InpSymbol,m5_id,direction,
         PERIOD_M5,"FINAL_VALIDATION","REJECTED",
         "M5 signal exceeded its 20-minute freshness window",
         StringFormat("now=%s | signal=%s",TimeToString(now,TIME_DATE|TIME_MINUTES),
            TimeToString(g_m5.signal_time,TIME_DATE|TIME_MINUTES)));
      Print("V29 entry rejected: M5 signal timing is not reliable.");
      return false;
   }

   // Each confirmed M5 close is consumed once; later independent M5
   // pivots may trigger additional entries in the autonomous M5 cycle.
   if(g_last_entry_signal_time>0 &&
      g_m5.signal_time<=g_last_entry_signal_time)
   {
      V28_LogTemporaryEntryBlock("Duplicate or already-consumed M5 signal rejected.");
      return false;
   }

   string loss_reason;
   V28_RefreshLossPause(EA_MAGIC_NUMBER,InpLossPauseAfter,
                        InpHistoryLookbackDays,loss_reason);
   if(!V28_AllowNewSignalAfterLossPause(
      EA_MAGIC_NUMBER,InpLossPauseAfter,InpHistoryLookbackDays,true,
      loss_reason))
   {
      V28_LogTemporaryEntryBlock("Loss-streak history/pause check: "+loss_reason);
      return false;
   }

   V28_NewsDecision news;
   if(!V28_GetNewsDecision(InpNewsLeadMinutes,InpNewsPostMinutes,news))
   {
      V28_LogTemporaryEntryBlock("News decision could not be computed: "+news.reason);
      return false;
   }
   // NORMAL, ALERT and DANGER are all tradable. News state changes
   // vigilance and the risk multiplier; it is never an entry veto.

   const ENUM_ORDER_TYPE order_type=(direction==1 ?
      ORDER_TYPE_BUY : ORDER_TYPE_SELL);
   const double active_spread_limit=(news.mode==V28_NEWS_MODE_NEWS ?
      InpMaxSpreadNewsPoints : InpMaxSpreadNormalPoints);
   string reason;
   if(!V28_ApplySpreadDanger(InpSymbol,active_spread_limit,news,reason))
   {
      V28_LogTemporaryEntryBlock("Market conditions: "+reason);
      return false;
   }
   if(!V28_CheckMarketConditions(InpSymbol,order_type,
                                 active_spread_limit,
                                 InpMaxQuoteAgeSeconds,reason))
   {
      V28_LogTemporaryEntryBlock("Market conditions: "+reason);
      return false;
   }

   if(!V28_CheckAccountModeForEntry(g_account,InpSymbol,
                                    direction,reason))
   {
      V28_LogTemporaryEntryBlock("Account mode/position conflict: "+reason);
      return false;
   }

   int owned_count=0;
   double aggregate_risk=0.0;
   if(!V28_BuildOwnedInventory(aggregate_risk,owned_count))
   {
      // No new order can be risk-sized while inventory is unreadable, but
      // this is a retryable per-attempt condition, not a persistent global lock.
      V28_LogTemporaryEntryBlock("EA position inventory/risk is temporarily unavailable; retrying on the next tick.");
      return false;
   }
   if(owned_count>=InpMaxOpenPositions)
   {
      V28_LogTemporaryEntryBlock("Global EA position cap reached.");
      return false;
   }

   double stop_loss=0.0;
   if(!V28_BuildStructuralStop(g_m5,InpM5PivotSize,
                               InpStructureLookback,atr_m5,
                               InpM5SL_ATR_Margin,stop_loss))
   {
      V28_LogTemporaryEntryBlock("Structural M5 stop/data not available yet.");
      return false;
   }

   double execution_stop_loss=0.0;
   string stop_adjustment_reason;
   if(!V28_AdjustStructuralStopForBroker(
         InpSymbol,order_type,stop_loss,execution_stop_loss,
         stop_adjustment_reason))
   {
      V28_LogTemporaryEntryBlock(
         "Structural SL cannot be reconciled with broker: "+stop_adjustment_reason);
      return false;
   }
   if(MathAbs(execution_stop_loss-stop_loss)>
      SymbolInfoDouble(InpSymbol,SYMBOL_TRADE_TICK_SIZE)*0.1)
      Print("V29 SL adjustment: "+stop_adjustment_reason);

   V28_FVGZone fvg;
   // The optional entry filter is always evaluated on M5. A higher
   // timeframe FVG must never become a hidden M30/H1/H4 entry dependency.
   if(!V28_PassOptionalFVG(InpUseOptionalFVG,InpSymbol,
                           PERIOD_M5,direction,
                           InpStructureLookback,InpFVGMinimumGapATR,
                           14,fvg))
   {
      V29_LogTradingEvent(InpSymbol,m5_id,direction,
         PERIOD_M5,"OPTIONAL_FVG","REJECTED",
         "Optional FVG filter did not pass",
         "the optional filter rejected this M5 signal");
      Print("V29 entry rejected: optional FVG filter did not pass.");
      if(!V29_ConsumeRejectedM5Signal("Optional FVG filter rejected the M5 setup"))
            return false;
      return false;
   }

   MqlTick tick;
   if(!SymbolInfoTick(InpSymbol,tick) || tick.bid<=0.0 || tick.ask<=0.0)
   {
      V28_LogTemporaryEntryBlock("No valid live quote; retrying while signal is fresh.");
      return false;
   }
   const double entry=(order_type==ORDER_TYPE_BUY ? tick.ask : tick.bid);
   const double point=SymbolInfoDouble(InpSymbol,SYMBOL_POINT);
   if(point<=0.0)
   {
      V28_LogTemporaryEntryBlock("Symbol point size unavailable; retrying.");
      return false;
   }
   // Size and target from the worst fill permitted by the deviation limit.
   const double risk_entry=(order_type==ORDER_TYPE_BUY ?
      entry+InpMaxDeviationPoints*point :
      entry-InpMaxDeviationPoints*point);
   if(risk_entry<=0.0)
   {
      V28_LogTemporaryEntryBlock("Risk-sized entry price is invalid; retrying.");
      return false;
   }

   double structural_target=0.0;
   if(InpTakeProfitMode==V28_TP_STRUCTURAL &&
      !V28_GetStructuralTarget(direction,g_m5.signal_time,
                               risk_entry,structural_target))
   {
      V29_LogTradingEvent(InpSymbol,m5_id,direction,
         PERIOD_M5,"FINAL_VALIDATION","REJECTED",
         "No confirmed M5 structural target beyond entry",
         "structural TP mode selected; no order request was sent");
      Print("V29 entry rejected: no confirmed M5 structural target beyond entry.");
      if(!V29_ConsumeRejectedM5Signal("No confirmed M5 structural target beyond entry"))
            return false;
      return false;
   }

   double take_profit=0.0;
   if(!V28_ComputeTakeProfit(InpSymbol,direction,risk_entry,execution_stop_loss,
                             InpTakeProfitMode,structural_target,1.0,take_profit))
   {
      V29_LogTradingEvent(InpSymbol,m5_id,direction,
         PERIOD_M5,"FINAL_VALIDATION","REJECTED",
         "Take-profit calculation failed","no order request was sent");
      Print("V29 entry rejected: take-profit calculation failed.");
      if(!V29_ConsumeRejectedM5Signal("Take-profit calculation failed"))
            return false;
      return false;
   }

   V28_RiskDecision risk;
   if(!V28_CalculateRiskVolume(
      InpSymbol,order_type,risk_entry,execution_stop_loss,
      InpRiskPercent*news.risk_multiplier,
      aggregate_risk,V29_GetEffectiveAggregateRiskCapPercent(),true,
      InpMaxMarginFraction,risk) || !risk.allowed)
   {
      V28_LogTemporaryEntryBlock("Risk sizing temporarily unavailable: "+risk.reason);
      return false;
   }

   if(!V28_TryAcquireEntryLock(120))
   {
      V29_LogTradingEvent(InpSymbol,m5_id,direction,
         PERIOD_M5,"ENTRY_LOCK","BLOCKED",
         "Shared entry lock is unavailable",
         "no order request was sent");
      Print("V29 entry blocked: global entry lock unavailable.");
      return false;
   }

   // Re-read the durable setup record only after acquiring the shared lock.
   // This prevents a second EA instance with stale RAM state from submitting
   // the same setup after a lease takeover or terminal scheduling delay.
   // Reload the authoritative M5 snapshot under the shared entry lock.
   const int side=V28_DirectionIndex(direction);
   V28_M5Trigger persisted_m5;
   int persisted_status=V28_ENTRY_UNPROCESSED;
   int persisted_count=0;
   datetime persisted_consumed=0;
   datetime persisted_pending=0;
   const int restore_result=V29_RestoreM5TriggerSnapshot(
      InpSymbol,direction,persisted_m5,persisted_status,
      persisted_count,persisted_consumed,persisted_pending);
   if(restore_result!=1 || persisted_m5.m5_setup_id!=m5_id ||
      persisted_m5.direction!=direction ||
      persisted_m5.signal_time!=g_m5.signal_time)
   {
      V28_BlockNewEntries("Persisted M5 snapshot missing or inconsistent under entry lock");
      V28_ReleaseEntryLock();
      return false;
   }
   if(persisted_consumed>=g_m5.signal_time && persisted_consumed>0)
   {
      g_last_entry_signal_time=persisted_consumed;
      g_entry_count=persisted_count;
      V28_ReleaseEntryLock();
      V28_LogTemporaryEntryBlock("M5 signal was already consumed by another instance.");
      return false;
   }
   if(persisted_status!=V28_ENTRY_UNPROCESSED)
   {
      // The locked server snapshot is authoritative over this instance's RAM.
      // Import it before returning so a peer-discovered IN_PROGRESS intent is
      // visible to OnTimer and can be reconciled automatically after releasing
      // the shared order-serialization lock.
      g_m5_by_direction[side]=persisted_m5;
      g_entry_status_by_direction[side]=persisted_status;
      g_entry_count_by_direction[side]=persisted_count;
      g_last_entry_signal_time_by_direction[side]=persisted_consumed;
      g_pending_entry_signal_time_by_direction[side]=persisted_pending;
      V28_ActivateDirection(direction);

      if(persisted_status==V28_ENTRY_IN_PROGRESS)
      {
         // This is a per-symbol deferred reconciliation, not a persistent
         // circuit-breaker. OnTimer retries the server check after lock release.
         g_v29_reconciliation_deferred=true;
         V28_LogTemporaryEntryBlock(
            "This M5 direction has an IN_PROGRESS server intent in the durable snapshot; automatic reconciliation is queued.");
      }
      else
      {
         V29_LogTradingEvent(InpSymbol,m5_id,direction,PERIOD_M5,
            "PERSISTED_M5","WAIT",
            "Persisted M5 entry status is not UNPROCESSED",
            StringFormat("persisted_entry_status=%d; no duplicate order request was sent",
               (int)persisted_status));
      }
      V28_ReleaseEntryLock();
      return false;
   }
   g_m5_by_direction[side]=persisted_m5;
   g_entry_status_by_direction[side]=persisted_status;
   g_entry_count_by_direction[side]=persisted_count;
   g_last_entry_signal_time_by_direction[side]=persisted_consumed;
   g_pending_entry_signal_time_by_direction[side]=persisted_pending;
   V28_ActivateDirection(direction);

   // M30, H1 and H4 are informational only; none can veto M5 execution.

   bool success=false;
   // Keep the durable setup UNPROCESSED while validating. The shared lease
   // itself prevents duplicate submissions; IN_PROGRESS is written only
   // after the final lock renewal, immediately before OrderSend.

   // Recheck the core conditions after acquiring the shared lock.
   int rechecked_count=0;
   double rechecked_risk=0.0;
   if(!V28_BuildOwnedInventory(rechecked_risk,rechecked_count))
   {
      reason="Final position inventory/risk recheck is temporarily unavailable";
      V28_KeepSignalPendingForRetry(reason);
   }
   else if(rechecked_count>=InpMaxOpenPositions)
   {
      reason="Global EA position cap reached during final locked recheck";
      V28_KeepSignalPendingForRetry(reason);
   }
   else if(!V28_CheckAccountModeForEntry(g_account,InpSymbol,
                                         direction,reason))
   {
      V28_KeepSignalPendingForRetry("Final locked account check: "+reason);
   }
   else
   {
      V28_NewsDecision final_news;
      MqlTick final_tick;
      ZeroMemory(final_tick);
      V28_RiskDecision final_risk;
      final_risk.reason="Final risk calculation not completed";
      double final_tp=0.0;
      const bool final_news_ok=V28_GetNewsDecision(
         InpNewsLeadMinutes,InpNewsPostMinutes,final_news);
      // Final locked validation preserves the same advisory-only news policy.
      const double final_spread_limit=(final_news.mode==V28_NEWS_MODE_NEWS ?
         InpMaxSpreadNewsPoints : InpMaxSpreadNormalPoints);
      const bool final_spread_ok=(!final_news_ok ||
         V28_ApplySpreadDanger(InpSymbol,final_spread_limit,final_news,reason));
      const bool final_quote_ok=SymbolInfoTick(InpSymbol,final_tick) &&
         final_tick.bid>0.0 && final_tick.ask>0.0;
      const bool final_market_ok=(final_spread_ok &&
         V28_CheckMarketConditions(InpSymbol,order_type,final_spread_limit,
                                   InpMaxQuoteAgeSeconds,reason));
      const double final_entry=(order_type==ORDER_TYPE_BUY ?
         final_tick.ask : final_tick.bid);
      double final_stop_loss=execution_stop_loss;
      string final_stop_reason;
      const bool final_stop_ok=final_quote_ok &&
         V28_AdjustStructuralStopForBroker(InpSymbol,order_type,
            execution_stop_loss,final_stop_loss,final_stop_reason);
      const double final_risk_entry=(order_type==ORDER_TYPE_BUY ?
         final_entry+InpMaxDeviationPoints*point :
         final_entry-InpMaxDeviationPoints*point);
      double final_structural_target=0.0;
      const bool final_target_ok=(InpTakeProfitMode!=V28_TP_STRUCTURAL ||
         V28_GetStructuralTarget(direction,g_m5.signal_time,
                                  final_risk_entry,final_structural_target));

      const bool final_risk_ok=(final_stop_ok && final_risk_entry>0.0 &&
         V28_CalculateRiskVolume(
            InpSymbol,order_type,final_risk_entry,final_stop_loss,
            InpRiskPercent*final_news.risk_multiplier,
            rechecked_risk,V29_GetEffectiveAggregateRiskCapPercent(),true,
            InpMaxMarginFraction,final_risk) && final_risk.allowed);

      if(!final_news_ok || !final_quote_ok || !final_market_ok ||
         !final_stop_ok || final_risk_entry<=0.0 || !final_risk_ok)
      {
         if(!final_news_ok)
            reason="Final news decision could not be computed";
         else if(!final_quote_ok)
            reason="Final quote unavailable";
         else if(!final_market_ok)
            reason="Final market conditions blocked entry";
         else if(!final_stop_ok)
            reason="Final SL/broker-distance check failed: "+final_stop_reason;
         else if(!final_risk_ok)
            reason="Final risk sizing unavailable: "+final_risk.reason;
         else
            reason="Final risk-sized entry price is invalid";

         V28_KeepSignalPendingForRetry(reason);
      }
      else if(!final_target_ok ||
              !V28_ComputeTakeProfit(InpSymbol,direction,final_risk_entry,
                                     final_stop_loss,InpTakeProfitMode,final_structural_target,1.0,final_tp))
      {
         reason="Final structural target or take-profit calculation failed";
         if(!V29_ConsumeRejectedM5Signal("Final locked target/TP validation failed"))
            V28_BlockNewEntries("Final locked M5 rejection could not be persisted");
         V29_LogTradingEvent(InpSymbol,m5_id,direction,
         PERIOD_M5,"FINAL_VALIDATION","REJECTED",reason,
         "final locked validation failed before OrderSend");
      Print("V29 final permanent signal check failed: "+reason);
      }
      else if(!V28_RenewEntryLock(120))
      {
         // No request has been sent and the durable setup is still UNPROCESSED.
         // Do not write after losing the lease; another owner can safely retry.
         reason="Entry lock ownership lost before OrderSend; signal remains pending";
         V28_LogTemporaryEntryBlock(reason);
      }
      else if(g_block_new_entries || V28_IsGlobalEntryBlocked())
      {
         // Recheck the durable account gate after acquiring/renewing the
         // shared entry lock, immediately before persisting IN_PROGRESS.
         reason="Global entry block became active during final locked validation";
         V29_LogTradingEvent(InpSymbol,m5_id,direction,
            PERIOD_M5,"FINAL_VALIDATION","BLOCKED",reason,
            "no OrderSend request was issued");
      }
      else
      {
      // Persist the full execution intent BEFORE marking the M5 setup
      // IN_PROGRESS. A restart between these writes can therefore identify
      // a safe pre-send state instead of creating an orphan pending signal.
      V29_ExecutionIntent prepared_intent;
      prepared_intent.symbol=InpSymbol;
      prepared_intent.setup_id=m5_id;
      prepared_intent.signal_time=g_m5.signal_time;
      prepared_intent.direction=direction;
      prepared_intent.volume=final_risk.volume;
      prepared_intent.stop_loss=final_stop_loss;
      prepared_intent.take_profit=final_tp;
      prepared_intent.worst_fill_price=final_risk_entry;
      prepared_intent.request_price=0.0;
      prepared_intent.max_risk_money=final_risk.estimated_risk_money;
      prepared_intent.aggregate_cap_percent=V29_GetEffectiveAggregateRiskCapPercent();
      prepared_intent.tp_mode=(int)InpTakeProfitMode;
      prepared_intent.be_trigger_r=InpBreakEvenTriggerR;
      prepared_intent.trailing_enabled=InpEnableATRTrailing;
      prepared_intent.trailing_atr_multiple=InpTrailingATRMultiple;
      prepared_intent.created_at=TimeCurrent();
      prepared_intent.order_ticket=0;
      prepared_intent.deal_ticket=0;
      prepared_intent.retcode=0;
      prepared_intent.state=V29_INTENT_PREPARED_SAFE;
      if(!V29_SaveExecutionIntent(prepared_intent))
      {
         V28_ReleaseEntryLock();
         V28_LogTemporaryEntryBlock(
            "Durable execution intent could not be prepared; no M5 IN_PROGRESS marker and no OrderSend were issued.");
         return false;
      }

      g_pending_entry_signal_time=g_m5.signal_time;
      g_setup_entry_status=V28_ENTRY_IN_PROGRESS;
      if(!V29_SaveM5TriggerSnapshot(g_m5,g_setup_entry_status,g_entry_count,g_last_entry_signal_time,g_pending_entry_signal_time))
      {
         // SUBMITTING was never persisted and OrderSend is not called below.
         // PREPARED_SAFE proves that this attempt cannot have reached the server.
         // Restore the in-memory signal to retryable state; do not create a
         // persistent execution-uncertainty block for a known pre-send failure.
         g_setup_entry_status=V28_ENTRY_UNPROCESSED;
         g_pending_entry_signal_time=0;
         V28_StoreActiveDirection();
         V28_LogTemporaryEntryBlock(
            "Could not persist M5 IN_PROGRESS marker; no OrderSend was issued, signal remains retryable.");
         Print("V29 WARNING: M5 IN_PROGRESS snapshot could not be persisted; request not sent and signal remains retryable.");
      }
      else
      {
      V28_TradeExecutionResult execution;
      success=V28_SendProtectedMarketOrder(
         InpSymbol,order_type,final_risk.volume,final_stop_loss,final_tp,
         final_risk_entry,final_risk.estimated_risk_money,
         V29_GetEffectiveAggregateRiskCapPercent(),EA_MAGIC_NUMBER,InpMaxDeviationPoints,m5_id,
         g_m5.signal_time,(int)InpTakeProfitMode,InpBreakEvenTriggerR,
         InpEnableATRTrailing,InpTrailingATRMultiple,execution);

      if(success && execution.position_count>0)
      {
         double post_fill_aggregate_risk=0.0;
         int post_fill_position_count=0;
         const double post_fill_equity=AccountInfoDouble(ACCOUNT_EQUITY);
         const double aggregate_cap_money=
            post_fill_equity*V29_GetEffectiveAggregateRiskCapPercent()/100.0;
         const double aggregate_tolerance=
            V29_RiskMoneyTolerance(aggregate_cap_money);
         const bool post_fill_inventory_ok=
            post_fill_equity>0.0 &&
            V28_BuildOwnedInventory(post_fill_aggregate_risk,
                                    post_fill_position_count);
         const bool post_fill_position_cap_ok=
            post_fill_inventory_ok &&
            post_fill_position_count<=InpMaxOpenPositions;
         const bool post_fill_aggregate_ok=
            post_fill_inventory_ok &&
            post_fill_aggregate_risk<=aggregate_cap_money+aggregate_tolerance &&
            post_fill_position_cap_ok;

         if(!post_fill_aggregate_ok)
         {
            bool all_closed=true;
            string close_reason="";
            for(int p=0;p<execution.position_count;p++)
            {
               const ulong ticket=execution.position_tickets[p];
               if(ticket==0 || !PositionSelectByTicket(ticket)) continue;
               string one_close_reason;
               if(!V28_ForceClosePosition(ticket,InpSymbol,EA_MAGIC_NUMBER,
                     InpMaxDeviationPoints,one_close_reason))
               {
                  all_closed=false;
                  close_reason+=" | "+one_close_reason;
               }
            }
            double residual_risk=0.0;
            int residual_count=0;
            const bool residual_inventory_ok=all_closed &&
               V28_BuildOwnedInventory(residual_risk,residual_count);
            const bool residual_within=(residual_inventory_ok &&
               residual_risk<=aggregate_cap_money+aggregate_tolerance);
            if(all_closed && residual_within)
            {
               if(!V29_AdvanceM5SetupAfterConsumption(m5_id,direction,
                     g_m5.signal_time,"POST_FILL_RISK_CLOSE",
                     "All positions from this execution were closed after aggregate-risk verification"))
                  V28_BlockNewEntries("Post-fill aggregate-risk rejection could not be persisted");
            }
            else
            {
               g_setup_entry_status=V28_ENTRY_IN_PROGRESS;
               g_v29_unresolved_intent=true;
               if(!V29_SaveM5TriggerSnapshot(g_m5,g_setup_entry_status,
                     g_entry_count,g_last_entry_signal_time,g_pending_entry_signal_time))
                  Print("V29 WARNING: post-fill risk-recovery state could not be saved; reconciliation will retry.");
               Print("V29 POSITION RECOVERY WARNING: emergency close/residual risk remains uncertain; no global entry lock is created.");
            }
            success=false;
            PrintFormat(
               "V29 POST-FILL RISK/POSITION CHECK FAILED | inventory_ok=%s | risk=%.2f | cap=%.2f | positions=%d | max_positions=%d | all_closed=%s | residual_ok=%s | residual_risk=%.2f | reason=%s",
               (post_fill_inventory_ok ? "true" : "false"),
               post_fill_aggregate_risk,aggregate_cap_money,
               post_fill_position_count,InpMaxOpenPositions,
               (all_closed ? "true" : "false"),
               (residual_inventory_ok ? "true" : "false"),
               residual_risk,close_reason);
         }
         else
         {
            bool all_position_plans_saved=true;
            for(int p=0;p<execution.position_count;p++)
            {
               const ulong ticket=execution.position_tickets[p];
               if(ticket==0 || !PositionSelectByTicket(ticket))
               {
                  all_position_plans_saved=false;
                  break;
               }
               V28_PositionPlan plan;
               plan.position_identifier=(ulong)PositionGetInteger(POSITION_IDENTIFIER);
               plan.symbol=PositionGetString(POSITION_SYMBOL);
               plan.direction=(PositionGetInteger(POSITION_TYPE)==POSITION_TYPE_BUY ? 1 : -1);
               plan.initial_entry=PositionGetDouble(POSITION_PRICE_OPEN);
               plan.initial_sl=PositionGetDouble(POSITION_SL);
               plan.initial_tp=PositionGetDouble(POSITION_TP);
               plan.initial_volume=PositionGetDouble(POSITION_VOLUME);
               plan.initial_risk_distance=MathAbs(plan.initial_entry-plan.initial_sl);
               plan.tp_mode=(int)InpTakeProfitMode;
               plan.be_trigger_r=InpBreakEvenTriggerR;
               plan.trailing_enabled=InpEnableATRTrailing;
               plan.trailing_atr_multiple=InpTrailingATRMultiple;
               plan.revision=(long)TimeLocal();
               if(plan.position_identifier==0 || plan.initial_sl<=0.0 ||
                  plan.initial_risk_distance<=0.0 ||
                  !V28_SavePositionPlan(EA_MAGIC_NUMBER,plan))
               {
                  all_position_plans_saved=false;
                  break;
               }
            }
            if(!all_position_plans_saved)
            {
               g_v29_unresolved_intent=true;
               g_setup_entry_status=V28_ENTRY_IN_PROGRESS;
               if(!V29_SaveM5TriggerSnapshot(g_m5,g_setup_entry_status,
                     g_entry_count,g_last_entry_signal_time,
                     g_pending_entry_signal_time))
                  Print("V29 CRITICAL: unresolved multi-position snapshot could not be persisted.");
               V28_StoreActiveDirection();
               V28_BlockNewEntries("Execution or account state uncertain: at least one position management plan is not persisted");
               Print("V29 CRITICAL: positions are protected, but not every management plan could be saved.");
            }
            else
            {
               g_entry_count++;
               if(!V29_AdvanceM5SetupAfterConsumption(m5_id,direction,
                     g_m5.signal_time,"M5_REARM",
                     "M5 signal consumed after every position management plan was persisted"))
               {
                  g_v29_unresolved_intent=true;
                  V28_BlockNewEntries("Execution or account state uncertain: filled entry signal could not be durably consumed");
                  Print("V29 CRITICAL: filled entry signal could not be durably consumed. Reconciliation will retry.");
               }
               else
               {
                  V29_LogTradingEvent(InpSymbol,m5_id,direction,
                     PERIOD_M5,"ORDER_SEND","EXECUTED",execution.reason,
                     StringFormat("positions=%d | first_position=%I64u | volume=%.2f | entries_on_setup=%d",
                        execution.position_count,execution.position_ticket,
                        execution.filled_volume,g_entry_count));
                  PrintFormat("V29 execution recorded | setup=%I64u | positions=%d | entry_count=%d | signal=%s | %s",
                     m5_id,execution.position_count,g_entry_count,
                     TimeToString(g_last_entry_signal_time,TIME_DATE|TIME_MINUTES),
                     execution.reason);
               }
            }
         }
      }
      else
      {
         // A server-confirmed fill that was already closed (or was closed
         // for risk/protection) is still an executed trade, not a rejection.
         // Consume its M5 signal and count the execution without creating a
         // position-management plan for a position that no longer exists.
         if(execution.request_sent && execution.execution_reliable &&
            execution.emergency_close_confirmed &&
            !execution.block_new_entries && execution.filled_volume>0.0)
         {
            g_entry_count++;
            if(!V29_AdvanceM5SetupAfterConsumption(m5_id,direction,
                  g_m5.signal_time,"COMPLETED_FILL",
                  "Server-confirmed fill was already closed; execution recorded without a live position"))
               V28_BlockNewEntries("Completed fill could not be durably consumed after its position closed");
            else
            {
               V29_LogTradingEvent(InpSymbol,m5_id,direction,
                  PERIOD_M5,"ORDER_SEND","EXECUTED",
                  "Server-confirmed fill completed; no live position remains",
                  StringFormat("filled_volume=%.2f | emergency_close_confirmed=true",
                     execution.filled_volume));
               PrintFormat("V29 completed fill recorded after position closure | setup=%I64u | volume=%.2f",
                  m5_id,execution.filled_volume);
            }
         }
         // A definite rejection consumes only this M5 signal; the same M30
         // setup remains eligible for a later, independent M5 confirmation.
         else if(execution.request_sent && !execution.execution_reliable)
         {
            // A server fill is known, but post-fill protection/closure needs retry.
            // Keep only this M5 signal in progress; do not set a global entry lock.
            g_v29_unresolved_intent=true;
            g_setup_entry_status=V28_ENTRY_IN_PROGRESS;
            if(!V29_SaveM5TriggerSnapshot(g_m5,g_setup_entry_status,
                  g_entry_count,g_last_entry_signal_time,g_pending_entry_signal_time))
               Print("V29 WARNING: unresolved signal snapshot could not be saved; retrying reconciliation.");
            V28_StoreActiveDirection();
            Print("V29 WARNING: this order remains under reconciliation; other independent M5 direction is not globally locked.");
         }
         else if(execution.block_new_entries)
         {
            // A pending/ambiguous server order still needs reconciliation to
            // avoid duplicate execution. Keep the existing critical gate here.
            g_v29_unresolved_intent=true;
            g_setup_entry_status=V28_ENTRY_IN_PROGRESS;
            if(!V29_SaveM5TriggerSnapshot(g_m5,g_setup_entry_status,
                  g_entry_count,g_last_entry_signal_time,g_pending_entry_signal_time))
               V28_BlockNewEntries("Uncertain M5 execution state could not be persisted");
            V28_StoreActiveDirection();
            V28_BlockNewEntries("Execution or account state uncertain");
         }
         else if(!execution.request_sent)
         {
            // No server order exists to reconcile. A quote/filling/OrderCheck
            // failure before OrderSend is not a definitive server rejection.
            // Keep the still-fresh M5 signal retryable instead of consuming it.
            V28_KeepSignalPendingForRetry(
               "Pre-send execution validation: "+execution.reason);
         }
         else
         {
            if(!V29_AdvanceM5SetupAfterConsumption(m5_id,direction,
                  g_m5.signal_time,"ORDER_SEND",
                  "Definite server rejection; M5 signal consumed"))
               V28_BlockNewEntries("Rejected M5 signal could not be durably consumed");
         }
         V29_LogTradingEvent(InpSymbol,m5_id,direction,
            PERIOD_M5,"ORDER_SEND",
            (execution.emergency_close_confirmed &&
             execution.execution_reliable && !execution.block_new_entries &&
             execution.filled_volume>0.0 ? "EXECUTED" :
             (execution.block_new_entries ? "UNCERTAIN" :
              (!execution.request_sent ? "WAIT" : "REJECTED"))),
            execution.reason,
            StringFormat("retcode=%u | request_sent=%s | filled_volume=%.2f",
               execution.retcode,(execution.request_sent ? "true" : "false"),
               execution.filled_volume));
         if(execution.emergency_close_confirmed &&
            execution.execution_reliable && !execution.block_new_entries &&
            execution.filled_volume>0.0)
            PrintFormat("V29 confirmed fill recorded after position closure | setup=%I64u | volume=%.2f",
               m5_id,execution.filled_volume);
         else
            Print("V29 execution failed/uncertain: "+execution.reason);
      }
      }
      }
   }

   if(!V28_ReleaseEntryLock())
   {
      // A failed release leaves only the expiring 120-second lease.
      // Do not create a permanent global entry block solely because cleanup
      // failed: order uncertainty is handled separately at execution time.
      Print("V29 WARNING: shared entry lock release failed; lease will expire automatically. No permanent block added by cleanup.");
   }
   return success;
}

//+------------------------------------------------------------------+
//| M5 signal processing                                             |
//+------------------------------------------------------------------+
bool V28_ProcessM5Bar(const MqlRates &bar,const double atr_m5)
{
   if(bar.time<=0)
      return false;

   const int direction=g_active_setup_direction;
   if(direction!=V28_SETUP_BUY && direction!=V28_SETUP_SELL)
      return false;

   if(g_m5.state==V28_M5_CANCELLED || g_m5.state==V28_M5_INACTIVE ||
      g_m5.m5_setup_id==0)
   {
      const datetime new_activation=bar.time;
      const ulong new_id=V29_CreateM5SetupId(new_activation,direction);
      if(new_id==0) return false;
      V28_ResetM5Trigger(g_m5,InpSymbol,new_id,direction,new_activation);
   }

   if(atr_m5<=0.0)
   {
      V29_LogTradingEvent(InpSymbol,g_m5.m5_setup_id,direction,
         PERIOD_M5,"M5_DATA","WAIT",
         "Aligned closed M5 ATR is unavailable",
         StringFormat("closed_bar=%s",TimeToString(bar.time,TIME_DATE|TIME_MINUTES)));
      return false;
   }

   const datetime previous_trigger_bar=g_m5.last_processed_bar;
   g_v29_m5_history_wait=false;

   const datetime activation=g_m5.activation_time;
   const datetime fresh_pivot_after=activation;

   const bool signal_confirmed=V28_ProcessM5Trigger(
      InpSymbol,g_m5.m5_setup_id,direction,activation,
      fresh_pivot_after,bar,
      InpM5PivotSize,InpM5InternalPivotSize,InpM5MinPivotSwingATR,
      InpStructureLookback,atr_m5,
      InpM5BreakBufferATR,
      InpM5MinSweepATR,InpM5MinWickRangeRatio,InpM5MinReclaimATR,
      InpM5TriggerExpiryBars,
      g_m5);

   // A failed secondary pivot-history read must not consume this M5 candle.
   if(g_v29_m5_history_wait)
   {
      g_m5.last_processed_bar=previous_trigger_bar;
      g_m5.reason="DATA_WAIT: M5 pivot-confirmation history unavailable";
      return false;
   }


   if(!V29_SaveM5TriggerSnapshot(g_m5,g_setup_entry_status,
         g_entry_count,g_last_entry_signal_time,
         g_pending_entry_signal_time))
   {
      V28_BlockNewEntries("Independent M5 trigger state could not be persisted");
      return false;
   }

   if(g_m5.reason!="")
   {
      const string trigger_status=(g_m5.state==V28_M5_SIGNAL_CONFIRMED ?
         "INFORMATION" : (g_m5.state==V28_M5_CANCELLED ? "EXPIRED" : "WAIT"));
      V29_LogTradingEvent(InpSymbol,g_m5.m5_setup_id,direction,
         PERIOD_M5,"M5_TRIGGER",trigger_status,g_m5.reason,
         StringFormat("bar=%s | signal=%s",
            TimeToString(bar.time,TIME_DATE|TIME_MINUTES),
            TimeToString(g_m5.signal_time,TIME_DATE|TIME_MINUTES)));
   }

   if(signal_confirmed)
   {
      PrintFormat("V29 independent M5 signal confirmed | m5_id=%I64u | direction=%s | time=%s | execution pipeline active",
         g_m5.m5_setup_id,(direction==V28_SETUP_BUY ? "BUY" : "SELL"),
         TimeToString(g_m5.signal_time,TIME_DATE|TIME_MINUTES));
   }
   return true;
}

//+------------------------------------------------------------------+
//| Position management                                              |
//+------------------------------------------------------------------+
bool V28_ManageAllOwnedPositions()
{
   bool all_managed=true;
   for(int i=PositionsTotal()-1;i>=0;i--)
   {
      const ulong ticket=PositionGetTicket(i);
      if(ticket==0)
      {
         all_managed=false;
         Print("V29 position-management warning: a position ticket could not be read; retrying on the next management cycle.");
         continue;
      }
      if((ulong)PositionGetInteger(POSITION_MAGIC)!=EA_MAGIC_NUMBER)
         continue;

      string reason;
      if(!V28_ManagePosition(ticket,EA_MAGIC_NUMBER,14,reason))
      {
         all_managed=false;
         PrintFormat("V29 position-management warning | ticket=%I64u | %s | retry scheduled on next management cycle",
                     ticket,reason);
      }
   }
   return all_managed;
}

//+------------------------------------------------------------------+
//| Expert lifecycle                                                 |
//+------------------------------------------------------------------+
int OnInit()
{
   if(InpSymbol=="" ||
      InpRiskPercent<0.01 ||
      InpAggregateRiskCapPercent<0.0 ||
      InpAggregateRiskCapPercent>60.0 ||
      InpMaxOpenPositions<1 || InpMaxOpenPositions>3 ||
      InpMaxSpreadNormalPoints<=0.0 ||
      InpMaxSpreadNewsPoints<InpMaxSpreadNormalPoints ||
      InpMaxQuoteAgeSeconds<1 ||
      InpMaxMarginFraction<=0.0 ||
      InpMaxMarginFraction>1.0 ||
      InpMaxDeviationPoints<0 ||
      InpH4PivotLeft<1 || InpH4PivotRight<1 ||
      InpH1PivotSize<1 || InpM30PivotSize<1 || InpM5PivotSize<1 ||
      InpM5InternalPivotSize<1 || InpM5MinPivotSwingATR<0.0 ||
      InpStructureLookback<60 ||
      InpM5BreakBufferATR<0.0 ||
      InpM5MinSweepATR<0.0 ||
      InpM5MinWickRangeRatio<0.0 || InpM5MinWickRangeRatio>1.0 ||
      InpM5MinReclaimATR<0.0 ||
      InpFVGMinimumGapATR<0.0 ||
      InpM5TriggerExpiryBars<1 ||
      InpM5SL_ATR_Margin<0.0 ||
      InpNewsLeadMinutes<0 || InpNewsPostMinutes<0 ||
      InpLossPauseAfter<1 || InpHistoryLookbackDays<1 ||
      (InpTakeProfitMode!=V28_TP_1R &&
       InpTakeProfitMode!=V28_TP_1_5R &&
       InpTakeProfitMode!=V28_TP_2R &&
       InpTakeProfitMode!=V28_TP_STRUCTURAL) ||
      InpBreakEvenTriggerR<=0.0 || InpTrailingATRMultiple<0.0 ||
      (InpEnableATRTrailing && InpTrailingATRMultiple<=0.0))
   {
      Print("V29 INIT FAILED: one or more input parameters are invalid.");
      return INIT_PARAMETERS_INCORRECT;
   }

   if(!SymbolSelect(InpSymbol,true))
   {
      Print("V29 INIT FAILED: cannot select "+InpSymbol);
      return INIT_FAILED;
   }

   // OnTick events are generated for the chart symbol. Fail during startup
   // rather than silently running an EA that cannot receive target-symbol ticks.
   if(_Symbol!=InpSymbol)
   {
      PrintFormat("V29 INIT FAILED: attach this EA to the exact target chart symbol | target=%s | chart=%s",
                  InpSymbol,_Symbol);
      return INIT_PARAMETERS_INCORRECT;
   }

   if(!V28_ReadAccountIdentity(g_account))
   {
      Print("V29 INIT FAILED: account identity unavailable.");
      return INIT_FAILED;
   }
   if(!g_account.hedging && InpMaxOpenPositions>1)
      Print("V29 ACCOUNT MODE NOTE: netting/exchange account; the same-symbol conflict guard effectively limits this EA to one live position.");

   string magic_reason;
   if(!V28_CheckMagicNumberAvailable(EA_MAGIC_NUMBER,magic_reason))
   {
      Print("V29 INIT FAILED: "+magic_reason);
      return INIT_FAILED;
   }
   g_magic_approved=true;

   if(!V28_InitEntryLock(EA_MAGIC_NUMBER))
   {
      Print("V29 INIT FAILED: shared entry lock unavailable.");
      return INIT_FAILED;
   }
   if(V28_IsGlobalEntryBlocked())
   {
      g_block_new_entries=true;
      Print("V29 SAFETY: persistent global entry block is active; existing positions will still be managed.");
   }
   V28_ResetM5Trigger(g_m5,InpSymbol,0,0,0);
   for(int side=0;side<2;side++)
   {
      V28_ResetM5Trigger(g_m5_by_direction[side],InpSymbol,0,0,0);
      g_entry_status_by_direction[side]=V28_ENTRY_UNPROCESSED;
      g_restored_activation_by_direction[side]=0;
      g_last_entry_signal_time_by_direction[side]=0;
      g_entry_count_by_direction[side]=0;
      g_pending_entry_signal_time_by_direction[side]=0;
   }
   for(int side=0;side<2;side++)
   {
      const int direction=(side==0 ? V28_SETUP_BUY : V28_SETUP_SELL);
      const int m5_restore=V29_RestoreM5TriggerSnapshot(
         InpSymbol,direction,g_m5_by_direction[side],
         g_entry_status_by_direction[side],
         g_entry_count_by_direction[side],
         g_last_entry_signal_time_by_direction[side],
         g_pending_entry_signal_time_by_direction[side]);
      if(m5_restore<0)
         V28_BlockNewEntries("Independent M5 state is corrupt or incompatible");
      else if(m5_restore==1)
      {
         g_restored_activation_by_direction[side]=
            g_m5_by_direction[side].activation_time;
         PrintFormat("V29 M5 state restored | direction=%s | m5_id=%I64u | state=%d",
            (direction==V28_SETUP_BUY ? "BUY" : "SELL"),
            g_m5_by_direction[side].m5_setup_id,
            (int)g_m5_by_direction[side].state);
         if(!V29_RepairRejectedM5Snapshot(direction))
            V28_BlockNewEntries("Legacy M5 rejected-state recovery failed");
      }
      else
      {
         const datetime activation=TimeCurrent();
         const ulong m5_id=V29_CreateM5SetupId(activation,direction);
         V28_ResetM5Trigger(g_m5_by_direction[side],InpSymbol,
                            m5_id,direction,activation);
         // A missing M5 snapshot starts with clean M5 execution state.
         // Never inherit legacy entry status or counters from M30 context.
         g_entry_status_by_direction[side]=V28_ENTRY_UNPROCESSED;
         g_entry_count_by_direction[side]=0;
         g_last_entry_signal_time_by_direction[side]=0;
         g_pending_entry_signal_time_by_direction[side]=0;
         g_restored_activation_by_direction[side]=activation;
         if(!V29_SaveM5TriggerSnapshot(g_m5_by_direction[side],
               g_entry_status_by_direction[side],
               g_entry_count_by_direction[side],
               g_last_entry_signal_time_by_direction[side],
               g_pending_entry_signal_time_by_direction[side]))
            V28_BlockNewEntries("Initial independent M5 state could not be saved");
      }
   }

   // M5 BUY/SELL snapshots must be restored before execution-intent
   // reconciliation. The M5 snapshot is the authority for pending signals.
   V29_ReconcileAllPendingIntents();
   if(g_v29_reconciliation_resolved && !g_v29_unresolved_intent &&
      !g_v29_reconciliation_deferred && !g_v29_persistence_corrupt &&
      V28_ClearGlobalEntryBlockAfterReconciliation())
      g_block_new_entries=false;

   V28_ActivateDirection(V28_SETUP_BUY);

   g_last_h1_closed_bar=V29_LoadBarCursor(InpSymbol,PERIOD_H1,0);
   g_last_m30_closed_bar=V29_LoadBarCursor(InpSymbol,PERIOD_M30,0);
   for(int side=0;side<2;side++)
   {
      const int direction=(side==0 ? V28_SETUP_BUY : V28_SETUP_SELL);
      g_last_m5_closed_bar[side]=V29_LoadBarCursor(InpSymbol,PERIOD_M5,direction);
   }

   if(g_v29_persistence_corrupt)
      V28_BlockNewEntries(g_v29_persistence_reason);

   if(!V28_SafetySweepUnprotectedPositions(EA_MAGIC_NUMBER,
                                            InpMaxDeviationPoints))
      Print("V29 SAFETY WARNING: an unprotected position could not yet be reconciled/closed; retry remains active and no global entry lock is created.");

   ResetLastError();
   if(!EventSetTimer(1))
   {
      PrintFormat("V29 INIT FAILED: reconciliation timer could not be started | error=%d",GetLastError());
      return INIT_FAILED;
   }
   PrintFormat("V29 initialized | account=%I64d | server=%s | demo_only=%s | entries_enabled=%s | magic=%I64u",
      g_account.login,g_account.server,
      (AccountInfoInteger(ACCOUNT_TRADE_MODE)==ACCOUNT_TRADE_MODE_DEMO ? "YES" : "NO"),
      (InpEnableNewEntries ? "YES" : "NO"),EA_MAGIC_NUMBER);
   PrintFormat("V29 RISK CONFIG | per_trade=%.2f%% | aggregate_cap=%.2f%% | aggregate_mode=%s | max_positions=%d | compounding=ACCOUNT_EQUITY",
      InpRiskPercent,V29_GetEffectiveAggregateRiskCapPercent(),
      (InpAggregateRiskCapPercent<=0.0 ? "AUTO" : "MANUAL"),
      InpMaxOpenPositions);
   Print("V29 integrated build loaded. Compilation and demo validation are still required.");
   return INIT_SUCCEEDED;
}

void OnDeinit(const int reason)
{
   EventKillTimer();
   if(g_v28_lock_owned)
      V28_ReleaseEntryLock();
}

void OnTick()
{
   if(_Symbol!=InpSymbol)
      return;

   if(g_v29_persistence_corrupt && !g_block_new_entries)
      V28_BlockNewEntries(g_v29_persistence_reason);

   // H1 is informational only. A failure in its cursor/history must not
   // prevent the independent M5 engine from processing closed candles.
   const datetime latest_h1=iTime(InpSymbol,PERIOD_H1,1);
   if(g_last_h1_closed_bar<=0 && latest_h1>0)
   {
      if(V29_SaveBarCursor(InpSymbol,PERIOD_H1,0,latest_h1))
         g_last_h1_closed_bar=latest_h1;
      else
         Print("V29 H1 context cursor unavailable; M5 processing continues independently.");
   }
   int h1_processed=0;
   while(g_last_h1_closed_bar>0 && latest_h1>g_last_h1_closed_bar &&
         h1_processed<4)
   {
      MqlRates h1bar;
      if(!V29_GetNextClosedBarAfter(InpSymbol,PERIOD_H1,
                                    g_last_h1_closed_bar,latest_h1,h1bar))
         break;
      g_v29_analysis_cutoff=h1bar.time+PeriodSeconds(PERIOD_H1);
      if(!V28_ProcessH1Bar(h1bar))
      {
         g_v29_analysis_cutoff=0;
         break;
      }
      g_v29_analysis_cutoff=0;
      if(!V29_SaveBarCursor(InpSymbol,PERIOD_H1,0,h1bar.time))
      {
         Print("V29 H1 context cursor could not be saved; M5 processing continues.");
         break;
      }
      g_last_h1_closed_bar=h1bar.time;
      h1_processed++;
   }

   // Autonomous M5 closed-bar stream. It has its own cursor, state and
   // persistence; no M30 setup, M30 cursor or H1 result is a prerequisite.
   const datetime latest_m5=iTime(InpSymbol,PERIOD_M5,1);
   for(int side=0;side<2;side++)
   {
      const int direction=(side==0 ? V28_SETUP_BUY : V28_SETUP_SELL);
      V28_ActivateDirection(direction);

      if(g_last_m5_closed_bar[side]<=0 && latest_m5>0)
      {
         if(V29_SaveBarCursor(InpSymbol,PERIOD_M5,direction,latest_m5))
            g_last_m5_closed_bar[side]=latest_m5;
         else
         {
            V28_BlockNewEntries("Independent M5 initial cursor could not be persisted");
            continue;
         }
      }

      int m5_processed=0;
      while(latest_m5>g_last_m5_closed_bar[side] && m5_processed<24)
      {
         MqlRates m5bar;
         if(!V29_GetNextClosedBarAfter(InpSymbol,PERIOD_M5,
               g_last_m5_closed_bar[side],latest_m5,m5bar))
            break;

         g_v29_analysis_cutoff=m5bar.time+PeriodSeconds(PERIOD_M5);
         MqlRates m5_history[];
         double atr_m5=0.0;
         if(!V28_LoadRates(InpSymbol,PERIOD_M5,InpStructureLookback,m5_history))
         {
            V29_LogTradingEvent(InpSymbol,g_m5.m5_setup_id,direction,
               PERIOD_M5,"M5_DATA","WAIT",
               "Closed M5 OHLC history is unavailable or not synchronized",
               StringFormat("bar=%s | lookback=%d | cursor unchanged",
                  TimeToString(m5bar.time,TIME_DATE|TIME_MINUTES),
                  InpStructureLookback));
            g_v29_analysis_cutoff=0;
            break;
         }
         if(!V28_GetClosedATR(InpSymbol,PERIOD_M5,14,atr_m5) ||
            atr_m5<=0.0)
         {
            V29_LogTradingEvent(InpSymbol,g_m5.m5_setup_id,direction,
               PERIOD_M5,"M5_DATA","WAIT",
               "Closed M5 ATR(14) is unavailable or invalid",
               StringFormat("bar=%s | ATR=%.8f | cursor unchanged",
                  TimeToString(m5bar.time,TIME_DATE|TIME_MINUTES),atr_m5));
            g_v29_analysis_cutoff=0;
            break;
         }
         if(!V28_ProcessM5Bar(m5bar,atr_m5))
         {
            const bool m5_data_wait=(StringFind(g_m5.reason,"DATA_WAIT:")==0);
             V29_LogTradingEvent(InpSymbol,g_m5.m5_setup_id,direction,
               PERIOD_M5,(m5_data_wait ? "M5_DATA" : "M5_PROCESS"),
                (m5_data_wait ? "WAIT" : "BLOCKED"),
               (g_m5.reason!="" ? g_m5.reason :
                "M5 closed-bar processing failed before cursor advancement"),
               StringFormat("bar=%s | state=%d | cursor unchanged",
                  TimeToString(m5bar.time,TIME_DATE|TIME_MINUTES),
                  (int)g_m5.state));
            g_v29_analysis_cutoff=0;
            break;
         }
         g_v29_analysis_cutoff=0;

         if(!V29_SaveBarCursor(InpSymbol,PERIOD_M5,direction,m5bar.time))
         {
            V28_BlockNewEntries("Independent M5 bar cursor could not be persisted");
            break;
         }
         g_last_m5_closed_bar[side]=m5bar.time;
         m5_processed++;
      }
      // Retry a still-fresh confirmed M5 signal on every tick. Temporary
      // spread/news/quote conditions must not require another M5 bar to retry.
      if(g_m5.state==V28_M5_SIGNAL_CONFIRMED)
      {
         double execution_atr_m5=0.0;
         if(V28_GetClosedATR(InpSymbol,PERIOD_M5,14,execution_atr_m5) &&
            execution_atr_m5>0.0)
            V28_ExecuteConfirmedSignal(execution_atr_m5);
      }
      V28_StoreActiveDirection();
   }

   // M30 is one shared informational stream. It never activates, delays,
   // resets or vetoes either independent M5 direction.
   const datetime latest_m30=iTime(InpSymbol,PERIOD_M30,1);
   if(g_last_m30_closed_bar<=0 && latest_m30>0)
   {
      if(V29_SaveBarCursor(InpSymbol,PERIOD_M30,0,latest_m30))
         g_last_m30_closed_bar=latest_m30;
      else
         Print("V29 M30 context cursor unavailable; independent M5 engine continues.");
   }
   int m30_processed=0;
   while(g_last_m30_closed_bar>0 && latest_m30>g_last_m30_closed_bar && m30_processed<8)
   {
      MqlRates m30bar;
      if(!V29_GetNextClosedBarAfter(InpSymbol,PERIOD_M30,g_last_m30_closed_bar,latest_m30,m30bar))
         break;
      g_v29_analysis_cutoff=m30bar.time+PeriodSeconds(PERIOD_M30);
      const bool context_processed=V29_ProcessM30Bar(m30bar);
      g_v29_analysis_cutoff=0;
      if(!context_processed) break;
      if(!V29_SaveBarCursor(InpSymbol,PERIOD_M30,0,m30bar.time))
      {
         Print("V29 M30 context cursor could not be saved; M5 remains independent.");
         break;
      }
      g_last_m30_closed_bar=m30bar.time;
      m30_processed++;
   }

   g_v29_analysis_cutoff=0;
   GlobalVariablesFlush();

   if(!V28_SafetySweepUnprotectedPositions(EA_MAGIC_NUMBER,
                                            InpMaxDeviationPoints))
      Print("V29 SAFETY WARNING: an unprotected position could not yet be reconciled/closed; retry remains active and no global entry lock is created.");

   // Do not let generic history reconstruction race ahead of an unresolved
   // durable order intent. Keep server-side SL protection active; reconcile
   // the intent first, then resume BE/trailing management for all positions.
   if(!g_v29_unresolved_intent && !g_v29_reconciliation_deferred)
      V28_ManageAllOwnedPositions();
   if(g_v29_persistence_corrupt && !g_block_new_entries)
      V28_BlockNewEntries(g_v29_persistence_reason);
}

void OnTimer()
{
   const bool safety_ok=V28_SafetySweepUnprotectedPositions(
      EA_MAGIC_NUMBER,InpMaxDeviationPoints);
   if(!safety_ok)
      Print("V29 SAFETY WARNING: timer safety sweep needs another attempt; no global entry lock is created.");

   double timer_inventory_risk=0.0;
   int timer_inventory_count=0;
   const bool inventory_ok=(safety_ok &&
      V28_BuildOwnedInventory(timer_inventory_risk,timer_inventory_count));
   if(safety_ok && !inventory_ok)
      Print("V29 INVENTORY WARNING: current risk inventory could not be read; new orders will retry after the next reliable inventory scan.");

   // Resolve the durable execution intent before generic position management.
   // Otherwise a missing plan can be reconstructed with disabled BE/trailing
   // settings and mark persistence corrupt before the intent can restore them.
   static datetime last_reconciliation_retry=0;
   const datetime now=TimeCurrent();
   if((g_v29_unresolved_intent || g_v29_reconciliation_deferred) &&
      safety_ok && inventory_ok && !g_v29_persistence_corrupt && now>0 &&
      (last_reconciliation_retry<=0 ||
       now-last_reconciliation_retry>=5))
   {
      last_reconciliation_retry=now;
      if(V29_ReconcileAllPendingIntents() &&
         g_v29_reconciliation_resolved &&
         !g_v29_unresolved_intent &&
         !g_v29_reconciliation_deferred &&
         !g_v29_persistence_corrupt &&
         V28_ClearGlobalEntryBlockAfterReconciliation())
         g_block_new_entries=false;
   }

   // If reconciliation is still pending, the server SL remains the active
   // protection. Resume BE/trailing management only after the durable intent
   // and every per-position plan have been reconciled.
   if(!g_v29_unresolved_intent && !g_v29_reconciliation_deferred)
      V28_ManageAllOwnedPositions();

   if(g_v29_persistence_corrupt && !g_block_new_entries)
      V28_BlockNewEntries(g_v29_persistence_reason);
}

void OnTradeTransaction(const MqlTradeTransaction &trans,
                        const MqlTradeRequest &request,
                        const MqlTradeResult &result)
{
   // Rebuild actual account state after every server-side trade event.
   double risk=0.0;
   int count=0;
   if(!V28_BuildOwnedInventory(risk,count))
   {
      // A transient inventory read failure is retried; it is not an order
      // intent and must not persist a terminal-wide entry block.
      Print("V29 WARNING: trade-transaction inventory is temporarily unavailable; periodic inventory retry will continue.");
   }
}
//+------------------------------------------------------------------+

#endif // V29_PERSISTENCE_MQH
