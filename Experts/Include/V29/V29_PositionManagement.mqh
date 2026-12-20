//+------------------------------------------------------------------+
//| V29_PositionManagement.mqh                                      |
//| Consolidation V29-1 — logique existante conservée.              |
//+------------------------------------------------------------------+
#ifndef V29_POSITION_MANAGEMENT_MQH
#define V29_POSITION_MANAGEMENT_MQH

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

string V29_PositionPlanFileName(const string symbol,
                               const ulong position_identifier)
{
   return V29_StateFileName("PLAN",symbol,
      StringFormat("%I64u",position_identifier));
}

bool V29_SavePositionPlanSnapshot(const V28_PositionPlan &plan)
{
   const string body=StringFormat(
      "%I64u|%s|%d|%.17g|%.17g|%.17g|%.17g|%.17g|%d|%.17g|%d|%.17g",
      plan.position_identifier,plan.symbol,plan.direction,
      plan.initial_entry,plan.initial_sl,plan.initial_tp,
      plan.initial_volume,plan.initial_risk_distance,plan.tp_mode,
      plan.be_trigger_r,(plan.trailing_enabled ? 1 : 0),
      plan.trailing_atr_multiple);
   const string lock_base=V28_SetupKey(plan.symbol,
      StringFormat("PLAN.%I64u",plan.position_identifier));
   double lease_value=0.0;
   if(!V28_AcquireSetupWriteLock(lock_base,lease_value))
      return false;
   const bool saved=V29_WriteAtomicRecord(
      V29_PositionPlanFileName(plan.symbol,plan.position_identifier),body);
   V28_ReleaseSetupWriteLock(lock_base,lease_value);
   return saved;
}

// Returns 1 for a valid plan, 0 when absent, and -1 when corrupt.
int V29_LoadPositionPlanSnapshot(const string symbol,
                                 const ulong position_identifier,
                                 V28_PositionPlan &plan)
{
   string body;
   const int status=V29_ReadAtomicRecord(
      V29_PositionPlanFileName(symbol,position_identifier),body);
   if(status!=1) return status;
   string fields[];
   if(StringSplit(body,'|',fields)!=12 ||
      fields[1]!=symbol ||
      (ulong)StringToInteger(fields[0])!=position_identifier)
   {
      g_v29_persistence_corrupt=true;
      g_v29_persistence_reason="Position plan snapshot fields or identity are invalid";
      return -1;
   }
   plan.position_identifier=position_identifier;
   plan.symbol=fields[1];
   plan.direction=(int)StringToInteger(fields[2]);
   plan.initial_entry=StringToDouble(fields[3]);
   plan.initial_sl=StringToDouble(fields[4]);
   plan.initial_tp=StringToDouble(fields[5]);
   plan.initial_volume=StringToDouble(fields[6]);
   plan.initial_risk_distance=StringToDouble(fields[7]);
   plan.tp_mode=(int)StringToInteger(fields[8]);
   plan.be_trigger_r=StringToDouble(fields[9]);
   plan.trailing_enabled=(StringToInteger(fields[10])!=0);
   plan.trailing_atr_multiple=StringToDouble(fields[11]);
   plan.revision=(long)TimeLocal();
   if((plan.direction!=1 && plan.direction!=-1) ||
      plan.initial_entry<=0.0 || plan.initial_sl<=0.0 ||
      plan.initial_volume<=0.0 || plan.initial_risk_distance<=0.0 ||
      plan.be_trigger_r<0.0 || plan.trailing_atr_multiple<0.0)
   {
      g_v29_persistence_corrupt=true;
      g_v29_persistence_reason="Position plan snapshot failed semantic validation";
      return -1;
   }
   return 1;
}

// Compute target from initial risk or a confirmed opposite M5 swing.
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
   return StringFormat("V29.PLAN.%I64u.%I64u.%s",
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

   if(!V29_SavePositionPlanSnapshot(plan))
   {
      Print("V29 CRITICAL: durable position-plan snapshot write failed.");
      return false;
   }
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
   const long next_revision=(long)TimeLocal()*1000000+
      (long)(GetMicrosecondCount()%1000000);
   if(GlobalVariableSet(revision_key,(double)next_revision)==0) return false;

   GlobalVariablesFlush();
   return true;
}

bool V28_LoadPositionPlan(const ulong magic_number,
                          const ulong position_identifier,
                          const string symbol,
                          V28_PositionPlan &plan)
{
   const int snapshot_status=V29_LoadPositionPlanSnapshot(
      symbol,position_identifier,plan);
   if(snapshot_status==1) return true;
   if(snapshot_status<0) return false;

   const string base=V28_PositionPlanKey(
      magic_number,position_identifier,"P");
   const string keys[11]=
   {
      base+".entry",base+".sl",base+".tp",base+".volume",
      base+".risk",base+".dir",base+".mode",base+".be",
      base+".trail",base+".atr",base+".rev"
   };
   int legacy_plan_fields=0;
   for(int i=0;i<ArraySize(keys);i++)
      if(GlobalVariableCheck(keys[i])) legacy_plan_fields++;
   if(legacy_plan_fields==0) return false;
   if(legacy_plan_fields!=ArraySize(keys))
   {
      g_v29_persistence_corrupt=true;
      g_v29_persistence_reason="Legacy position plan is incomplete";
      return false;
   }

   const double revision_before=GlobalVariableGet(base+".rev");
   if(revision_before<=0.0)
   {
      g_v29_persistence_corrupt=true;
      g_v29_persistence_reason="Legacy position plan has an invalid commit marker";
      return false;
   }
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
   const double revision_after=GlobalVariableGet(base+".rev");
   if(revision_after<=0.0 || revision_after!=revision_before)
   {
      g_v29_persistence_corrupt=true;
      g_v29_persistence_reason="Legacy position plan changed during read";
      return false;
   }
   plan.revision=(long)revision_after;

   if(plan.revision<=0 || plan.initial_entry<=0.0 ||
      plan.initial_sl<=0.0 || plan.initial_volume<=0.0 ||
      plan.initial_risk_distance<=0.0 ||
      (plan.direction!=1 && plan.direction!=-1))
   {
      g_v29_persistence_corrupt=true;
      g_v29_persistence_reason="Legacy position plan failed semantic validation";
      return false;
   }
   if(!V29_SavePositionPlanSnapshot(plan))
   {
      g_v29_persistence_corrupt=true;
      g_v29_persistence_reason="Legacy position plan could not be migrated to durable storage";
      return false;
   }
   return true;
}

// Reconstruct the original SL/risk reference from server history when a local
// plan is missing. Unknown BE/trailing settings are deliberately disabled:
// the existing server-side SL remains authoritative and is never loosened.
bool V29_ReconstructPositionPlanFromHistory(const ulong magic_number,
                                             const ulong position_identifier,
                                             const string symbol,
                                             V28_PositionPlan &plan)
{
   if(magic_number==0 || position_identifier==0 || symbol=="" ||
      !HistorySelectByPosition(position_identifier))
      return false;

   double total_volume=0.0;
   double weighted_entry=0.0;
   ulong entry_order=0;
   datetime first_entry_time=0;
   int direction=0;

   for(int i=0;i<HistoryDealsTotal();i++)
   {
      const ulong deal=HistoryDealGetTicket(i);
      if(deal==0) return false;
      if((ulong)HistoryDealGetInteger(deal,DEAL_POSITION_ID)!=position_identifier ||
         (ulong)HistoryDealGetInteger(deal,DEAL_MAGIC)!=magic_number ||
         HistoryDealGetString(deal,DEAL_SYMBOL)!=symbol)
         continue;
      const ENUM_DEAL_ENTRY deal_entry=(ENUM_DEAL_ENTRY)
         HistoryDealGetInteger(deal,DEAL_ENTRY);
      if(deal_entry!=DEAL_ENTRY_IN) continue;
      const ENUM_DEAL_TYPE deal_type=(ENUM_DEAL_TYPE)
         HistoryDealGetInteger(deal,DEAL_TYPE);
      if(deal_type!=DEAL_TYPE_BUY && deal_type!=DEAL_TYPE_SELL)
         return false;
      const int deal_direction=(deal_type==DEAL_TYPE_BUY ? 1 : -1);
      if(direction!=0 && direction!=deal_direction) return false;
      direction=deal_direction;
      const double volume=HistoryDealGetDouble(deal,DEAL_VOLUME);
      const double price=HistoryDealGetDouble(deal,DEAL_PRICE);
      if(volume<=0.0 || price<=0.0) return false;
      total_volume+=volume;
      weighted_entry+=volume*price;
      const datetime deal_time=(datetime)HistoryDealGetInteger(deal,DEAL_TIME);
      if(first_entry_time==0 || deal_time<first_entry_time)
      {
         first_entry_time=deal_time;
         entry_order=(ulong)HistoryDealGetInteger(deal,DEAL_ORDER);
      }
   }

   if(total_volume<=0.0 || weighted_entry<=0.0 ||
      entry_order==0 || !HistoryOrderSelect(entry_order))
      return false;

   if((ulong)HistoryOrderGetInteger(entry_order,ORDER_MAGIC)!=magic_number ||
      HistoryOrderGetString(entry_order,ORDER_SYMBOL)!=symbol)
      return false;
   const double original_sl=HistoryOrderGetDouble(entry_order,ORDER_SL);
   const double original_tp=HistoryOrderGetDouble(entry_order,ORDER_TP);
   const double initial_entry=weighted_entry/total_volume;
   const double risk_distance=MathAbs(initial_entry-original_sl);
   if(original_sl<=0.0 || risk_distance<=0.0 ||
      (direction==1 && original_sl>=initial_entry) ||
      (direction==-1 && original_sl<=initial_entry))
      return false;

   plan.position_identifier=position_identifier;
   plan.symbol=symbol;
   plan.direction=direction;
   plan.initial_entry=initial_entry;
   plan.initial_sl=original_sl;
   plan.initial_tp=original_tp;
   plan.initial_volume=total_volume;
   plan.initial_risk_distance=risk_distance;
   plan.tp_mode=V28_TP_1R;
   plan.be_trigger_r=1000000.0; // unknown historical BE setting: disable movement
   plan.trailing_enabled=false;
   plan.trailing_atr_multiple=0.0;
   plan.revision=(long)TimeLocal();

   if(!V29_SavePositionPlanSnapshot(plan))
      return false;
   const string recovery_warning=
      "Position plan recovered from history; historical BE/trailing settings are unavailable, original server SL retained";
   V29_LogTradingEvent(symbol,0,direction,PERIOD_CURRENT,
      "POSITION_PLAN","WARNING",recovery_warning,
      StringFormat("position=%I64u | original server SL retained | BE/trailing disabled for this recovered plan",
         position_identifier));
   PrintFormat("V29 POSITION PLAN RECOVERED FROM SERVER HISTORY | position=%I64u | original server SL retained | BE/trailing disabled for this position only | new entries remain eligible",
               position_identifier);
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
      PrintFormat("V29 SL MODIFY FAILED | ticket=%I64u | retcode=%u | error=%d",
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
                        const int atr_period_value,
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
   if(!V28_LoadPositionPlan(magic_number,identifier,symbol,plan) &&
      !V29_ReconstructPositionPlanFromHistory(
         magic_number,identifier,symbol,plan))
   {
      reason="Initial plan missing/corrupt; server-side SL retained; BE/trailing not restored";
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

      const double tick_size=SymbolInfoDouble(symbol,SYMBOL_TRADE_TICK_SIZE);
      const int digits=(int)SymbolInfoInteger(symbol,SYMBOL_DIGITS);
      if(tick_size<=0.0 || digits<0)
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

#endif // V29_POSITION_MANAGEMENT_MQH
