//+------------------------------------------------------------------+
//| EA_PositionManagement.mqh                                        |
//| v28: TP selection, persistent initial R, break-even and trailing |
//+------------------------------------------------------------------+
#ifndef V28_EA_POSITION_MANAGEMENT_MQH
#define V28_EA_POSITION_MANAGEMENT_MQH

enum V28_TPMode
{
   V28_TP_1R=1,
   V28_TP_1_5R=2,
   V28_TP_2R=3,
   V28_TP_STRUCTURAL=4
};

struct V28_PositionPlan
{
   ulong position_identifier;
   string symbol;
   int direction;
   double initial_entry;
   double initial_sl;
   double initial_tp;
   double initial_volume;
   double initial_risk_distance;
   int tp_mode;
   double be_trigger_r;
   bool trailing_enabled;
   double trailing_atr_multiple;
   long revision;
};

// Compute target from initial risk or a confirmed opposite M30 swing.
bool V28_ComputeTakeProfit(const string symbol,
                           const int direction,
                           const double entry,
                           const double stop_loss,
                           const V28_TPMode mode,
                           const double structural_target,
                           const double minimum_structural_distance_r,
                           double &take_profit)
{
   take_profit=0.0;
   if(symbol=="" || (direction!=1 && direction!=-1) ||
      entry<=0.0 || stop_loss<=0.0 ||
      minimum_structural_distance_r<0.0)
      return false;

   const double risk_distance=(direction==1 ?
      entry-stop_loss : stop_loss-entry);
   if(risk_distance<=0.0) return false;

   double raw_target=0.0;
   if(mode==V28_TP_1R)
      raw_target=(direction==1 ? entry+risk_distance : entry-risk_distance);
   else if(mode==V28_TP_1_5R)
      raw_target=(direction==1 ? entry+1.5*risk_distance :
                                 entry-1.5*risk_distance);
   else if(mode==V28_TP_2R)
      raw_target=(direction==1 ? entry+2.0*risk_distance :
                                 entry-2.0*risk_distance);
   else if(mode==V28_TP_STRUCTURAL)
   {
      if(structural_target<=0.0) return false;
      const double target_distance=(direction==1 ?
         structural_target-entry : entry-structural_target);
      if(target_distance<=0.0 ||
         target_distance<minimum_structural_distance_r*risk_distance)
         return false;
      raw_target=structural_target;
   }
   else return false;

   const double tick_size=SymbolInfoDouble(symbol,SYMBOL_TRADE_TICK_SIZE);
   const int digits=(int)SymbolInfoInteger(symbol,SYMBOL_DIGITS);
   if(tick_size<=0.0 || digits<0) return false;

   // Round outward from entry so the target is not made closer.
   if(direction==1)
      raw_target=MathCeil(raw_target/tick_size)*tick_size;
   else
      raw_target=MathFloor(raw_target/tick_size)*tick_size;

   take_profit=NormalizeDouble(raw_target,digits);
   return (direction==1 ? take_profit>entry : take_profit<entry);
}

string V28_PositionPlanKey(const ulong magic_number,
                           const ulong position_identifier,
                           const string field)
{
   return StringFormat("V28.PLAN.%I64u.%I64u.%s",
                       magic_number,position_identifier,field);
}

// Persist the original risk reference. Do not derive R from a moved SL.
bool V28_SavePositionPlan(const ulong magic_number,
                          const V28_PositionPlan &plan)
{
   if(magic_number==0 || plan.position_identifier==0 ||
      plan.symbol=="" || (plan.direction!=1 && plan.direction!=-1) ||
      plan.initial_entry<=0.0 || plan.initial_sl<=0.0 ||
      plan.initial_volume<=0.0 || plan.initial_risk_distance<=0.0 ||
      plan.be_trigger_r<0.0 || plan.trailing_atr_multiple<0.0)
      return false;

   const string base=V28_PositionPlanKey(
      magic_number,plan.position_identifier,"P");
   const string revision_key=base+".rev";

   if(GlobalVariableSet(revision_key,0.0)==0) return false;
   if(GlobalVariableSet(base+".entry",plan.initial_entry)==0) return false;
   if(GlobalVariableSet(base+".sl",plan.initial_sl)==0) return false;
   if(GlobalVariableSet(base+".tp",plan.initial_tp)==0) return false;
   if(GlobalVariableSet(base+".volume",plan.initial_volume)==0) return false;
   if(GlobalVariableSet(base+".risk",plan.initial_risk_distance)==0) return false;
   if(GlobalVariableSet(base+".dir",(double)plan.direction)==0) return false;
   if(GlobalVariableSet(base+".mode",(double)plan.tp_mode)==0) return false;
   if(GlobalVariableSet(base+".be",plan.be_trigger_r)==0) return false;
   if(GlobalVariableSet(base+".trail",(plan.trailing_enabled ? 1.0 : 0.0))==0)
      return false;
   if(GlobalVariableSet(base+".atr",plan.trailing_atr_multiple)==0) return false;
   if(GlobalVariableSet(revision_key,(double)TimeLocal())==0) return false;

   GlobalVariableFlush();
   return true;
}

bool V28_LoadPositionPlan(const ulong magic_number,
                          const ulong position_identifier,
                          const string symbol,
                          V28_PositionPlan &plan)
{
   const string base=V28_PositionPlanKey(
      magic_number,position_identifier,"P");
   const string keys[12]=
   {
      base+".entry",base+".sl",base+".tp",base+".volume",
      base+".risk",base+".dir",base+".mode",base+".be",
      base+".trail",base+".atr",base+".rev",base+".rev"
   };
   for(int i=0;i<11;i++)
      if(!GlobalVariableCheck(keys[i])) return false;

   plan.position_identifier=position_identifier;
   plan.symbol=symbol;
   plan.initial_entry=GlobalVariableGet(base+".entry");
   plan.initial_sl=GlobalVariableGet(base+".sl");
   plan.initial_tp=GlobalVariableGet(base+".tp");
   plan.initial_volume=GlobalVariableGet(base+".volume");
   plan.initial_risk_distance=GlobalVariableGet(base+".risk");
   plan.direction=(int)GlobalVariableGet(base+".dir");
   plan.tp_mode=(int)GlobalVariableGet(base+".mode");
   plan.be_trigger_r=GlobalVariableGet(base+".be");
   plan.trailing_enabled=(GlobalVariableGet(base+".trail")>0.5);
   plan.trailing_atr_multiple=GlobalVariableGet(base+".atr");
   plan.revision=(long)GlobalVariableGet(base+".rev");

   if(plan.revision<=0 || plan.initial_entry<=0.0 ||
      plan.initial_sl<=0.0 || plan.initial_volume<=0.0 ||
      plan.initial_risk_distance<=0.0 ||
      (plan.direction!=1 && plan.direction!=-1))
      return false;
   return true;
}

// Modify only in the protective direction. Never widen the SL.
bool V28_ModifyPositionSL(const ulong ticket,
                          const string symbol,
                          const ulong magic_number,
                          const double new_sl)
{
   if(ticket==0 || new_sl<=0.0 || !PositionSelectByTicket(ticket))
      return false;
   if(PositionGetString(POSITION_SYMBOL)!=symbol ||
      (ulong)PositionGetInteger(POSITION_MAGIC)!=magic_number)
      return false;

   const ENUM_POSITION_TYPE type=(ENUM_POSITION_TYPE)
      PositionGetInteger(POSITION_TYPE);
   const double current_sl=PositionGetDouble(POSITION_SL);
   if(type==POSITION_TYPE_BUY && current_sl>0.0 && new_sl<=current_sl)
      return false;
   if(type==POSITION_TYPE_SELL && current_sl>0.0 && new_sl>=current_sl)
      return false;

   MqlTradeRequest request;
   MqlTradeResult result;
   ZeroMemory(request);
   ZeroMemory(result);
   request.action=TRADE_ACTION_SLTP;
   request.position=ticket;
   request.symbol=symbol;
   request.magic=magic_number;
   request.sl=new_sl;
   request.tp=PositionGetDouble(POSITION_TP);

   ResetLastError();
   if(!OrderSend(request,result) ||
      (result.retcode!=TRADE_RETCODE_DONE &&
       result.retcode!=TRADE_RETCODE_NO_CHANGES))
   {
      PrintFormat("V28 SL MODIFY FAILED | ticket=%I64u | retcode=%u | error=%d",
                  ticket,result.retcode,GetLastError());
      return false;
   }

   if(!PositionSelectByTicket(ticket)) return false;
   const double verified=PositionGetDouble(POSITION_SL);
   if(type==POSITION_TYPE_BUY) return (verified>=new_sl);
   return (verified<=new_sl && verified>0.0);
}

// Manage BE and optional ATR trailing using closed M5 ATR only.
bool V28_ManagePosition(const ulong ticket,
                        const ulong magic_number,
                        const double atr_period_value,
                        const int deviation_points,
                        string &reason)
{
   reason="";
   if(ticket==0 || !PositionSelectByTicket(ticket))
   {
      reason="Position cannot be selected";
      return false;
   }

   const string symbol=PositionGetString(POSITION_SYMBOL);
   if((ulong)PositionGetInteger(POSITION_MAGIC)!=magic_number)
   {
      reason="Position is not owned by this EA";
      return false;
   }

   const ulong identifier=(ulong)PositionGetInteger(POSITION_IDENTIFIER);
   V28_PositionPlan plan;
   if(!V28_LoadPositionPlan(magic_number,identifier,symbol,plan))
   {
      reason="Initial risk plan missing or corrupt; no automatic SL movement";
      return false;
   }

   const ENUM_POSITION_TYPE type=(ENUM_POSITION_TYPE)
      PositionGetInteger(POSITION_TYPE);
   const double current_sl=PositionGetDouble(POSITION_SL);
   const double entry=plan.initial_entry;
   const double risk=plan.initial_risk_distance;
   MqlTick tick;
   if(!SymbolInfoTick(symbol,tick) || tick.bid<=0.0 || tick.ask<=0.0)
   {
      reason="No valid quote for position management";
      return false;
   }

   const bool be_reached=(type==POSITION_TYPE_BUY ?
      tick.bid>=entry+plan.be_trigger_r*risk :
      tick.ask<=entry-plan.be_trigger_r*risk);

   double candidate_sl=0.0;
   bool should_modify=false;

   if(be_reached)
   {
      if(type==POSITION_TYPE_BUY && current_sl<entry)
      {
         candidate_sl=entry;
         should_modify=true;
      }
      else if(type==POSITION_TYPE_SELL &&
              (current_sl<=0.0 || current_sl>entry))
      {
         candidate_sl=entry;
         should_modify=true;
      }
   }

   if(be_reached && plan.trailing_enabled)
   {
      const int handle=iATR(symbol,PERIOD_M5,(int)atr_period_value);
      if(handle==INVALID_HANDLE)
      {
         reason="ATR handle unavailable; existing SL retained";
         return false;
      }
      double atr[];
      ArraySetAsSeries(atr,true);
      const int copied=CopyBuffer(handle,0,1,1,atr);
      IndicatorRelease(handle);
      if(copied!=1 || atr[0]<=0.0)
      {
         reason="Closed M5 ATR unavailable; existing SL retained";
         return false;
      }

      const double point=SymbolInfoDouble(symbol,SYMBOL_POINT);
      const double tick_size=SymbolInfoDouble(symbol,SYMBOL_TRADE_TICK_SIZE);
      const int digits=(int)SymbolInfoInteger(symbol,SYMBOL_DIGITS);
      if(point<=0.0 || tick_size<=0.0 || digits<0)
      {
         reason="Symbol precision unavailable";
         return false;
      }

      double trail=(type==POSITION_TYPE_BUY ?
         tick.bid-plan.trailing_atr_multiple*atr[0] :
         tick.ask+plan.trailing_atr_multiple*atr[0]);

      if(type==POSITION_TYPE_BUY)
         trail=MathFloor(trail/tick_size)*tick_size;
      else
         trail=MathCeil(trail/tick_size)*tick_size;
      trail=NormalizeDouble(trail,digits);

      if(type==POSITION_TYPE_BUY && trail>=entry &&
         (current_sl<=0.0 || trail>current_sl))
      {
         candidate_sl=trail;
         should_modify=true;
      }
      if(type==POSITION_TYPE_SELL && trail<=entry &&
         (current_sl<=0.0 || trail<current_sl))
      {
         candidate_sl=trail;
         should_modify=true;
      }
   }

   if(!should_modify)
   {
      reason="No BE or trailing adjustment required";
      return true;
   }

   if(!V28_ModifyPositionSL(ticket,symbol,magic_number,candidate_sl))
   {
      reason="SL adjustment failed; existing server-side SL remains in place";
      return false;
   }

   reason="Protective SL advanced; it was not widened";
   return true;
}

#endif // V28_EA_POSITION_MANAGEMENT_MQH
