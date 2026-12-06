//+------------------------------------------------------------------+
//| Robot EURUSD - architecture v28 (development scaffold)           |
//| Stage 1: EA position identification and account-wide inventory   |
//| NO ORDER PLACEMENT: this file is an inventory-only scaffold.      |
//+------------------------------------------------------------------+
#property strict
#property version   "0.10"
#property description "v28 scaffold: fixed EA identity and account-wide position inventory; no trading."

// One permanent Magic Number for every instance and every symbol.
// Before enabling order placement in a later stage, verify that this
// value is not used by another EA on the same trading account.
#define EA_MAGIC_NUMBER 2026120606

struct EA_PositionRecord
{
   ulong              ticket;
   ulong              identifier;
   string             symbol;
   ENUM_POSITION_TYPE type;
   double             volume;
   double             open_price;
   double             stop_loss;
   double             take_profit;
   datetime           open_time;
   double             remaining_sl_risk_money;
   bool               risk_known;
};

struct EA_PositionInventory
{
   int    count;
   double aggregate_sl_risk_money;
   bool   reliable;
};

EA_PositionRecord  g_positions[];
EA_PositionInventory g_inventory;
long               g_account_login = 0;
string             g_account_server = "";

//+------------------------------------------------------------------+
//| Reset the in-memory inventory before rebuilding it.              |
//+------------------------------------------------------------------+
void ResetInventory()
{
   ArrayResize(g_positions, 0);
   g_inventory.count = 0;
   g_inventory.aggregate_sl_risk_money = 0.0;
   g_inventory.reliable = true;
}

//+------------------------------------------------------------------+
//| Calculate the monetary loss from open price to the current SL.   |
//| If the SL is absent or the broker calculation fails, risk is     |
//| unknown and the inventory is marked unreliable.                  |
//+------------------------------------------------------------------+
bool CalculatePositionSLRisk(const ENUM_POSITION_TYPE position_type,
                             const string symbol,
                             const double volume,
                             const double open_price,
                             const double stop_loss,
                             double &risk_money)
{
   risk_money = 0.0;

   if(stop_loss <= 0.0 || volume <= 0.0 || open_price <= 0.0)
      return false;

   ENUM_ORDER_TYPE order_type;
   if(position_type == POSITION_TYPE_BUY)
      order_type = ORDER_TYPE_BUY;
   else if(position_type == POSITION_TYPE_SELL)
      order_type = ORDER_TYPE_SELL;
   else
      return false;

   double result = 0.0;
   if(!OrderCalcProfit(order_type, symbol, volume, open_price, stop_loss, result))
      return false;

   // A stop already beyond the entry price does not represent a
   // positive loss at the stop level. This is not a profit guarantee.
   risk_money = MathMax(0.0, -result);
   return true;
}

//+------------------------------------------------------------------+
//| Rebuild the EA-owned position inventory across ALL symbols.      |
//| Manual positions and positions from other Magic Numbers are      |
//| excluded. Any unreadable EA position makes the snapshot unsafe.  |
//+------------------------------------------------------------------+
bool RebuildPositionInventory()
{
   ResetInventory();

   const int total_positions = PositionsTotal();

   for(int index = 0; index < total_positions; index++)
   {
      const ulong ticket = PositionGetTicket(index);
      if(ticket == 0)
      {
         g_inventory.reliable = false;
         continue;
      }

      // PositionGetTicket selects the position at this index.
      const long position_magic = PositionGetInteger(POSITION_MAGIC);
      if((ulong)position_magic != EA_MAGIC_NUMBER)
         continue;

      EA_PositionRecord record;
      record.ticket = ticket;
      record.identifier = (ulong)PositionGetInteger(POSITION_IDENTIFIER);
      record.symbol = PositionGetString(POSITION_SYMBOL);
      record.type = (ENUM_POSITION_TYPE)PositionGetInteger(POSITION_TYPE);
      record.volume = PositionGetDouble(POSITION_VOLUME);
      record.open_price = PositionGetDouble(POSITION_PRICE_OPEN);
      record.stop_loss = PositionGetDouble(POSITION_SL);
      record.take_profit = PositionGetDouble(POSITION_TP);
      record.open_time = (datetime)PositionGetInteger(POSITION_TIME);
      record.remaining_sl_risk_money = 0.0;
      record.risk_known = false;

      if(record.symbol == "" ||
         record.volume <= 0.0 ||
         record.open_price <= 0.0 ||
         record.identifier == 0)
      {
         g_inventory.reliable = false;
      }
      else
      {
         record.risk_known = CalculatePositionSLRisk(
            record.type,
            record.symbol,
            record.volume,
            record.open_price,
            record.stop_loss,
            record.remaining_sl_risk_money
         );

         if(!record.risk_known)
            g_inventory.reliable = false;
         else
            g_inventory.aggregate_sl_risk_money += record.remaining_sl_risk_money;
      }

      const int new_size = ArraySize(g_positions) + 1;
      if(ArrayResize(g_positions, new_size) != new_size)
      {
         g_inventory.reliable = false;
         return false;
      }

      g_positions[new_size - 1] = record;
      g_inventory.count++;
   }

   return g_inventory.reliable;
}

//+------------------------------------------------------------------+
//| Display a concise diagnostic snapshot in the Experts journal.    |
//+------------------------------------------------------------------+
void LogInventorySnapshot()
{
   PrintFormat(
      "EA inventory | account=%I64d | server=%s | magic=%I64u | "
      "EA positions=%d | aggregate SL risk=%.2f %s | reliable=%s",
      g_account_login,
      g_account_server,
      EA_MAGIC_NUMBER,
      g_inventory.count,
      g_inventory.aggregate_sl_risk_money,
      AccountInfoString(ACCOUNT_CURRENCY),
      (g_inventory.reliable ? "YES" : "NO")
   );

   for(int i = 0; i < ArraySize(g_positions); i++)
   {
      PrintFormat(
         "EA position | ticket=%I64u | identifier=%I64u | symbol=%s | "
         "type=%s | volume=%.2f | open=%.5f | SL=%.5f | TP=%.5f | "
         "SL risk known=%s | SL risk=%.2f",
         g_positions[i].ticket,
         g_positions[i].identifier,
         g_positions[i].symbol,
         (g_positions[i].type == POSITION_TYPE_BUY ? "BUY" : "SELL"),
         g_positions[i].volume,
         g_positions[i].open_price,
         g_positions[i].stop_loss,
         g_positions[i].take_profit,
         (g_positions[i].risk_known ? "YES" : "NO"),
         g_positions[i].remaining_sl_risk_money
      );
   }
}

//+------------------------------------------------------------------+
//| Expert initialization.                                           |
//+------------------------------------------------------------------+
int OnInit()
{
   g_account_login = AccountInfoInteger(ACCOUNT_LOGIN);
   g_account_server = AccountInfoString(ACCOUNT_SERVER);

   if(g_account_login <= 0 || g_account_server == "")
   {
      Print("INIT FAILED: account identity could not be read.");
      return INIT_FAILED;
   }

   if(!RebuildPositionInventory())
   {
      Print("SAFETY WARNING: initial EA inventory is unreliable. "
            "New entries must remain blocked in later stages.");
   }

   LogInventorySnapshot();

   Print("Stage 1 scaffold loaded. No trading functions are enabled. "
         "Magic Number is fixed and shared by all EA instances.");

   return INIT_SUCCEEDED;
}

//+------------------------------------------------------------------+
//| Refresh the inventory on every market tick. No orders are sent.  |
//+------------------------------------------------------------------+
void OnTick()
{
   RebuildPositionInventory();
}

//+------------------------------------------------------------------+
//| Trade transaction callback: rebuild from actual account state.  |
//+------------------------------------------------------------------+
void OnTradeTransaction(const MqlTradeTransaction &transaction,
                        const MqlTradeRequest &request,
                        const MqlTradeResult &result)
{
   RebuildPositionInventory();
}
//+------------------------------------------------------------------+
