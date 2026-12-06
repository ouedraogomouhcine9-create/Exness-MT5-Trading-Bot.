//+------------------------------------------------------------------+
//| EA_AccountGuard.mqh                                              |
//| v28: account identity, Magic Number and hedge/netting safeguards |
//+------------------------------------------------------------------+
#ifndef V28_EA_ACCOUNT_GUARD_MQH
#define V28_EA_ACCOUNT_GUARD_MQH

struct V28_AccountIdentity
{
   long login;
   string server;
   string currency;
   ENUM_ACCOUNT_MARGIN_MODE margin_mode;
   bool hedging;
   bool reliable;
   string reason;
};

// Capture the account identity expected by this EA instance.
bool V28_ReadAccountIdentity(V28_AccountIdentity &identity)
{
   identity.login=AccountInfoInteger(ACCOUNT_LOGIN);
   identity.server=AccountInfoString(ACCOUNT_SERVER);
   identity.currency=AccountInfoString(ACCOUNT_CURRENCY);
   identity.margin_mode=(ENUM_ACCOUNT_MARGIN_MODE)
      AccountInfoInteger(ACCOUNT_MARGIN_MODE);
   identity.hedging=(identity.margin_mode==ACCOUNT_MARGIN_MODE_RETAIL_HEDGING);
   identity.reliable=(identity.login>0 && identity.server!="" &&
                      identity.currency!="");
   identity.reason=(identity.reliable ?
      "Account identity read successfully" :
      "Account identity unavailable");
   return identity.reliable;
}

// Check the permanent Magic Number against active account history.
// Any prior use is treated as a possible collision and blocks trading
// until the owner has explicitly reviewed it.
bool V28_CheckMagicNumberAvailable(const ulong magic_number,
                                   string &reason)
{
   reason="";
   if(magic_number==0)
   {
      reason="Magic Number cannot be zero";
      return false;
   }

   const long login=AccountInfoInteger(ACCOUNT_LOGIN);
   if(login<=0)
   {
      reason="Account login unavailable for Magic Number validation";
      return false;
   }
   const string approval_key=StringFormat(
      "V28.MAGIC.OK.%I64d.%I64u",login,magic_number);
   if(GlobalVariableCheck(approval_key))
   {
      if(GlobalVariableGet(approval_key)==1.0)
      {
         reason="Magic Number was previously checked and approved on this terminal";
         return true;
      }
      reason="Magic Number approval record is invalid";
      return false;
   }

   const datetime now=TimeCurrent();
   if(now<=0 || !HistorySelect(0,now))
   {
      reason="Cannot inspect account history for Magic Number collision";
      return false;
   }

   for(int i=0;i<HistoryDealsTotal();i++)
   {
      const ulong deal=HistoryDealGetTicket(i);
      if(deal==0)
      {
         reason="History deal unreadable during Magic Number check";
         return false;
      }
      if((ulong)HistoryDealGetInteger(deal,DEAL_MAGIC)==magic_number)
      {
         reason=StringFormat(
            "Potential Magic Number collision found in deal %I64u",deal);
         return false;
      }
   }

   for(int i=0;i<OrdersTotal();i++)
   {
      const ulong order=OrderGetTicket(i);
      if(order==0)
      {
         reason="Active order unreadable during Magic Number check";
         return false;
      }
      if((ulong)OrderGetInteger(ORDER_MAGIC)==magic_number)
      {
         reason=StringFormat(
            "Potential Magic Number collision found in active order %I64u",
            order);
         return false;
      }
   }

   for(int i=0;i<PositionsTotal();i++)
   {
      const ulong ticket=PositionGetTicket(i);
      if(ticket==0)
      {
         reason="Position unreadable during Magic Number check";
         return false;
      }
      if((ulong)PositionGetInteger(POSITION_MAGIC)==magic_number)
      {
         reason=StringFormat(
            "Potential Magic Number collision found in position %I64u",
            ticket);
         return false;
      }
   }

   // Persist the initial clean check so the EA can restart after its
   // own first trades without mistaking its historical deals for a
   // collision. The key is scoped to account login + Magic Number.
   if(GlobalVariableSet(approval_key,1.0)==0)
   {
      reason="Could not persist Magic Number approval";
      return false;
   }
   GlobalVariableFlush();
   reason="No prior or active use found; Magic Number approved on this terminal";
   return true;
}

// Netting accounts can merge manual/other-EA trades into the same
// symbol position. Until fully tested, any existing position or order
// on that symbol blocks a new EA entry in netting mode.
bool V28_CheckAccountModeForEntry(const V28_AccountIdentity &identity,
                                  const string symbol,
                                  const int direction,
                                  string &reason)
{
   reason="";
   if(!identity.reliable || symbol=="" ||
      (direction!=1 && direction!=-1))
   {
      reason="Invalid account-mode check inputs";
      return false;
   }

   if(identity.hedging)
   {
      reason="Hedging account: independent positions are supported";
      return true;
   }

   if(identity.margin_mode!=ACCOUNT_MARGIN_MODE_RETAIL_NETTING &&
      identity.margin_mode!=ACCOUNT_MARGIN_MODE_EXCHANGE)
   {
      reason="Unknown account margin mode; block new entries";
      return false;
   }

   for(int i=0;i<PositionsTotal();i++)
   {
      const ulong ticket=PositionGetTicket(i);
      if(ticket==0)
      {
         reason="Cannot read positions on netting account";
         return false;
      }
      if(PositionGetString(POSITION_SYMBOL)==symbol)
      {
         reason="Netting mode: existing position on symbol blocks new entry";
         return false;
      }
   }

   for(int i=0;i<OrdersTotal();i++)
   {
      const ulong ticket=OrderGetTicket(i);
      if(ticket==0)
      {
         reason="Cannot read active orders on netting account";
         return false;
      }
      if(OrderGetString(ORDER_SYMBOL)==symbol)
      {
         reason="Netting mode: active order on symbol blocks new entry";
         return false;
      }
   }

   reason="Netting account clear for this symbol";
   return true;
}

#endif // V28_EA_ACCOUNT_GUARD_MQH
