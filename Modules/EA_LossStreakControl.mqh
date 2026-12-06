//+------------------------------------------------------------------+
//| EA_LossStreakControl.mqh                                         |
//| v28: three consecutive net losing closed positions pause logic  |
//+------------------------------------------------------------------+
#ifndef V28_EA_LOSS_STREAK_CONTROL_MQH
#define V28_EA_LOSS_STREAK_CONTROL_MQH

struct V28_ClosedPositionResult
{
   ulong identifier;
   datetime last_exit_time;
   double net_result;
};

string V28_LossPauseKey(const ulong magic_number)
{
   return StringFormat("V28.LOSS.PAUSE.%I64d.%I64u",
      AccountInfoInteger(ACCOUNT_LOGIN),magic_number);
}

// Return true if the position identifier is still open on the account.
bool V28_IsPositionIdentifierOpen(const ulong identifier)
{
   for(int i=0;i<PositionsTotal();i++)
   {
      const ulong ticket=PositionGetTicket(i);
      if(ticket==0) return true; // unreadable state => fail closed
      if((ulong)PositionGetInteger(POSITION_IDENTIFIER)==identifier)
         return true;
   }
   return false;
}

// Calculate the current consecutive loss streak from fully closed
// positions. Net result includes profit, swap, commission and fees.
bool V28_GetConsecutiveLossStreak(const ulong magic_number,
                                  const int lookback_days,
                                  int &streak,
                                  string &reason)
{
   streak=0;
   reason="";
   if(magic_number==0 || lookback_days<1)
   {
      reason="Invalid loss-streak query parameters";
      return false;
   }

   const datetime now=TimeCurrent();
   // Read full history so entry commissions are not omitted when a
   // position was opened before the lookback window but closed recently.
   if(now<=0 || !HistorySelect(0,now))
   {
      reason="Cannot read full trade history for loss-streak calculation";
      return false;
   }

   V28_ClosedPositionResult closed[];
   const int total=HistoryDealsTotal();

   for(int i=0;i<total;i++)
   {
      const ulong deal=HistoryDealGetTicket(i);
      if(deal==0)
      {
         reason="Unreadable deal in loss-streak history";
         return false;
      }

      if((ulong)HistoryDealGetInteger(deal,DEAL_MAGIC)!=magic_number)
         continue;

      const ENUM_DEAL_ENTRY entry=(ENUM_DEAL_ENTRY)
         HistoryDealGetInteger(deal,DEAL_ENTRY);
      if(entry!=DEAL_ENTRY_OUT && entry!=DEAL_ENTRY_OUT_BY &&
         entry!=DEAL_ENTRY_INOUT)
         continue;

      const ulong position_id=(ulong)HistoryDealGetInteger(
         deal,DEAL_POSITION_ID);
      if(position_id==0) continue;

      int index=-1;
      for(int j=0;j<ArraySize(closed);j++)
      {
         if(closed[j].identifier==position_id)
         {
            index=j;
            break;
         }
      }

      if(index<0)
      {
         index=ArraySize(closed);
         if(ArrayResize(closed,index+1)!=index+1)
         {
            reason="Unable to allocate loss-streak history";
            return false;
         }
         closed[index].identifier=position_id;
         closed[index].last_exit_time=0;
         closed[index].net_result=0.0;
      }

      closed[index].net_result+=
         HistoryDealGetDouble(deal,DEAL_PROFIT)+
         HistoryDealGetDouble(deal,DEAL_SWAP)+
         HistoryDealGetDouble(deal,DEAL_COMMISSION)+
         HistoryDealGetDouble(deal,DEAL_FEE);

      const datetime deal_time=(datetime)HistoryDealGetInteger(
         deal,DEAL_TIME);
      if(deal_time>closed[index].last_exit_time)
         closed[index].last_exit_time=deal_time;
   }

   // Add entry commissions and other costs for each closed position.
   for(int j=0;j<ArraySize(closed);j++)
   {
      if(V28_IsPositionIdentifierOpen(closed[j].identifier))
      {
         // Still-open positions are not a completed result.
         closed[j].last_exit_time=0;
         continue;
      }

      for(int i=0;i<total;i++)
      {
         const ulong deal=HistoryDealGetTicket(i);
         if(deal==0) continue;
         if((ulong)HistoryDealGetInteger(deal,DEAL_MAGIC)!=magic_number ||
            (ulong)HistoryDealGetInteger(deal,DEAL_POSITION_ID)!=
               closed[j].identifier)
            continue;

         const ENUM_DEAL_ENTRY entry=(ENUM_DEAL_ENTRY)
            HistoryDealGetInteger(deal,DEAL_ENTRY);
         if(entry==DEAL_ENTRY_IN)
         {
            // Entry commission/fee was already excluded from exit-only
            // collection; include it once in the final net result.
            closed[j].net_result+=
               HistoryDealGetDouble(deal,DEAL_COMMISSION)+
               HistoryDealGetDouble(deal,DEAL_FEE);
         }
      }
   }

   // Only closures inside the configured lookback window count toward
   // the current streak; full history above is used to include all costs.
   const datetime cutoff=now-(datetime)(lookback_days*86400);
   for(int j=0;j<ArraySize(closed);j++)
      if(closed[j].last_exit_time>0 && closed[j].last_exit_time<cutoff)
         closed[j].last_exit_time=0;

   // Sort newest fully closed positions first.
   for(int i=0;i<ArraySize(closed);i++)
   {
      for(int j=i+1;j<ArraySize(closed);j++)
      {
         if(closed[j].last_exit_time>closed[i].last_exit_time)
         {
            V28_ClosedPositionResult temp=closed[i];
            closed[i]=closed[j];
            closed[j]=temp;
         }
      }
   }

   for(int i=0;i<ArraySize(closed);i++)
   {
      if(closed[i].last_exit_time==0) continue;
      if(closed[i].net_result<0.0)
         streak++;
      else if(closed[i].net_result>0.0)
         break;
      else
         break;
   }

   reason=StringFormat("Current consecutive net loss streak: %d",streak);
   return true;
}

// A three-loss pause is released only when a fresh valid signal arrives.
// The signal is consumed once; all other entry controls still apply.
bool V28_AllowNewSignalAfterLossPause(const ulong magic_number,
                                      const int pause_after_losses,
                                      const int lookback_days,
                                      const bool fresh_valid_signal,
                                      string &reason)
{
   reason="";
   if(!fresh_valid_signal)
   {
      reason="No fresh valid signal; loss-pause state unchanged";
      return false;
   }

   int streak=0;
   string streak_reason;
   if(!V28_GetConsecutiveLossStreak(magic_number,lookback_days,
                                    streak,streak_reason))
   {
      reason=streak_reason;
      return false;
   }

   const string key=V28_LossPauseKey(magic_number);
   if(streak>=pause_after_losses)
   {
      // A new valid signal is the only event allowed to release the pause.
      if(GlobalVariableSet(key,0.0)==0)
      {
         reason="Could not persist loss-pause release";
         return false;
      }
      GlobalVariableFlush();
      reason=streak_reason+"; fresh signal releases pause for this attempt";
      return true;
   }

   if(GlobalVariableCheck(key) && GlobalVariableGet(key)>0.5)
   {
      GlobalVariableSet(key,0.0);
      GlobalVariableFlush();
   }

   reason=streak_reason+"; no loss pause active";
   return true;
}

// Call after a fully closed EA position. Three losses set the pause flag.
bool V28_RefreshLossPause(const ulong magic_number,
                          const int pause_after_losses,
                          const int lookback_days,
                          string &reason)
{
   int streak=0;
   if(!V28_GetConsecutiveLossStreak(magic_number,lookback_days,
                                    streak,reason))
      return false;

   const string key=V28_LossPauseKey(magic_number);
   if(streak>=pause_after_losses)
   {
      if(GlobalVariableSet(key,1.0)==0)
      {
         reason="Could not persist three-loss pause";
         return false;
      }
      GlobalVariableFlush();
      reason=StringFormat("%s; pause new entries until a fresh valid signal",reason);
   }
   return true;
}

#endif // V28_EA_LOSS_STREAK_CONTROL_MQH
