//| EA_NewsFilter.mqh                                                |
//| v28: MT5 economic-calendar filter for EUR and USD events         |
//| This module blocks entries; it never closes existing positions.  |
//+------------------------------------------------------------------+
#ifndef V28_EA_NEWS_FILTER_MQH
#define V28_EA_NEWS_FILTER_MQH

enum V28_NewsMode
{
   V28_NEWS_NORMAL=0,
   V28_NEWS_MODE_NEWS=1,
   V28_NEWS_DANGER=2
};

struct V28_NewsDecision
{
   V28_NewsMode mode;
   bool calendar_reliable;
   bool allow_new_entry;
   int high_impact_event_count;
   double risk_multiplier;
   datetime next_event_time;
   string next_event_name;
   string next_event_currency;
   int next_event_importance;
   string reason;
};

//+------------------------------------------------------------------+
//| Read high and medium importance events for the EURUSD currencies|
//| Calendar timestamps use trade-server time.                       |
//+------------------------------------------------------------------+
bool V28_GetNewsDecision(const int lead_minutes,
                         const int post_minutes,
                         V28_NewsDecision &decision)
{
   decision.mode=V28_NEWS_DANGER;
   decision.calendar_reliable=false;
   decision.allow_new_entry=false;
   decision.high_impact_event_count=0;
   decision.risk_multiplier=1.0;
   decision.next_event_time=0;
   decision.next_event_name="";
   decision.next_event_currency="";
   decision.next_event_importance=-1;
   decision.reason="Calendar unavailable; new entries blocked";

   if(lead_minutes<0 || post_minutes<0)
   {
      decision.allow_new_entry=false;
      decision.reason="Invalid news-window configuration";
      return false;
   }

   const datetime now=TimeTradeServer();
   if(now<=0)
   {
      decision.mode=V28_NEWS_DANGER;
      decision.allow_new_entry=false;
      decision.reason="Trade-server time unavailable; new entries blocked";
      Print("V29 "+decision.reason);
      return true;
   }

   MqlCalendarValue values[];
   const datetime from_time=now-post_minutes*60;
   const datetime to_time=now+lead_minutes*60;

   ResetLastError();
   const int count=CalendarValueHistory(values,from_time,to_time,NULL,"EUR");
   if(count<0)
   {
      decision.mode=V28_NEWS_DANGER;
      decision.allow_new_entry=false;
      decision.reason=StringFormat(
         "EUR calendar unavailable (error %d); new entries blocked",GetLastError());
      Print("V29 "+decision.reason);
      return true;
   }

   MqlCalendarValue usd_values[];
   ResetLastError();
   const int usd_count=CalendarValueHistory(
      usd_values,from_time,to_time,NULL,"USD");
   if(usd_count<0)
   {
      decision.mode=V28_NEWS_DANGER;
      decision.allow_new_entry=false;
      decision.reason=StringFormat(
         "USD calendar unavailable (error %d); new entries blocked",GetLastError());
      Print("V29 "+decision.reason);
      return true;
   }

   decision.calendar_reliable=true;
   decision.mode=V28_NEWS_NORMAL;
   decision.allow_new_entry=true;
   decision.reason="No medium/high-impact EUR/USD event in configured window";

   for(int pass=0;pass<2;pass++)
   {
      const int total=(pass==0 ? count : usd_count);
      for(int i=0;i<total;i++)
      {
         const ulong event_id=(pass==0 ? values[i].event_id : usd_values[i].event_id);
         const datetime event_time=(pass==0 ? values[i].time : usd_values[i].time);
         if(event_time<=0)
         {
            decision.calendar_reliable=false;
            decision.mode=V28_NEWS_DANGER;
            decision.allow_new_entry=false;
            decision.reason="Calendar returned an event without a usable timestamp; new entries blocked";
            Print("V29 "+decision.reason);
            continue;
         }

         MqlCalendarEvent event;
         if(!CalendarEventById(event_id,event))
         {
            decision.calendar_reliable=false;
            decision.mode=V28_NEWS_DANGER;
            decision.allow_new_entry=false;
            decision.reason="Calendar event details unavailable; new entries blocked";
            Print("V29 "+decision.reason);
            return true;
         }

         // Low-impact events do not block trading. Medium/high-impact events
         // require an exact scheduled time; otherwise their risk window cannot
         // be evaluated reliably and new entries fail closed.
         if(event.importance==CALENDAR_IMPORTANCE_LOW)
            continue;

         if(event.time_mode!=CALENDAR_TIMEMODE_DATETIME)
         {
            decision.calendar_reliable=false;
            decision.mode=V28_NEWS_DANGER;
            decision.allow_new_entry=false;
            decision.reason="EUR/USD medium/high-impact event has no exact scheduled time; new entries blocked";
            static string last_ignored_event_key="";
            const string ignored_key=StringFormat("%I64u|%d|%s",
               event_id,(int)event.time_mode,event.name);
            if(ignored_key!=last_ignored_event_key)
            {
               PrintFormat("V29 NEWS EVENT IGNORED | currency=%s | name=%s | time_mode=%s | reason=no exact scheduled time",
                  (pass==0 ? "EUR" : "USD"),event.name,
                  EnumToString(event.time_mode));
               last_ignored_event_key=ignored_key;
            }
            continue;
         }

         if(event.importance!=CALENDAR_IMPORTANCE_HIGH &&
            event.importance!=CALENDAR_IMPORTANCE_MODERATE)
         {
            decision.calendar_reliable=false;
            decision.mode=V28_NEWS_DANGER;
            decision.allow_new_entry=false;
            decision.reason="Calendar returned an unknown event-importance value; new entries blocked";
            Print("V29 "+decision.reason);
            continue;
         }

         if(decision.next_event_time==0 ||
            MathAbs((double)(event_time-now))<
            MathAbs((double)(decision.next_event_time-now)))
         {
            decision.next_event_time=event_time;
            decision.next_event_name=event.name;
            decision.next_event_currency=(pass==0 ? "EUR" : "USD");
            decision.next_event_importance=(int)event.importance;
         }

         if(event.importance==CALENDAR_IMPORTANCE_HIGH)
         {
            decision.high_impact_event_count++;
            if(decision.mode==V28_NEWS_NORMAL)
            {
               decision.mode=V28_NEWS_MODE_NEWS;
               decision.allow_new_entry=true;
               decision.reason="High-impact EUR/USD event: NEWS mode";
            }
         }
         else if(event.importance==CALENDAR_IMPORTANCE_MODERATE)
         {
            decision.mode=V28_NEWS_DANGER;
            decision.allow_new_entry=false;
            decision.reason="Medium-impact EUR/USD event: DANGER mode; new entries blocked";
         }
      }
   }

   // Reduce per-position risk by half when multiple high-impact events fall
   // inside the active News window. A medium-impact event remains DANGER and
   // takes priority over News.
   if(decision.mode==V28_NEWS_MODE_NEWS &&
      decision.high_impact_event_count>1)
      decision.risk_multiplier=0.50;

   // Log only when the effective calendar decision changes, not on every
   // tick. This records the event and its distance from server time for demo
   // diagnostics without flooding the Experts log.
   static string last_logged_news_state="";
   const string news_state=StringFormat("%d|%d|%.2f|%d|%s|%I64d|%s",
      (int)decision.mode,(int)decision.allow_new_entry,
      decision.risk_multiplier,decision.high_impact_event_count,
      decision.next_event_name,(long)decision.next_event_time,
      decision.reason);
   if(news_state!=last_logged_news_state)
   {
      if(decision.next_event_time>0)
      {
         const long seconds_to_event=(long)(decision.next_event_time-now);
         PrintFormat("V29 NEWS DECISION | mode=%s | allow_entry=%s | risk_multiplier=%.2f | high_impact_count=%d | currency=%s | importance=%d | event=%s | server_time=%s | minutes_to_event=%.1f | window=-%d/+%d min | reason=%s",
            EnumToString(decision.mode),
            (decision.allow_new_entry ? "YES" : "NO"),
            decision.risk_multiplier,decision.high_impact_event_count,
            decision.next_event_currency,decision.next_event_importance,
            decision.next_event_name,
            TimeToString(decision.next_event_time,TIME_DATE|TIME_MINUTES),
            (double)seconds_to_event/60.0,post_minutes,lead_minutes,
            decision.reason);
      }
      else
      {
         PrintFormat("V29 NEWS DECISION | mode=%s | allow_entry=%s | risk_multiplier=%.2f | event=none | window=-%d/+%d min | reason=%s",
            EnumToString(decision.mode),
            (decision.allow_new_entry ? "YES" : "NO"),
            decision.risk_multiplier,post_minutes,lead_minutes,decision.reason);
      }
      last_logged_news_state=news_state;
   }

   return true;
}

bool V28_ApplySpreadDanger(const string symbol,
                              const double spread_ceiling,
                              V28_NewsDecision &decision,
                              string &reason)
{
   MqlTick tick;
   const double point=SymbolInfoDouble(symbol,SYMBOL_POINT);
   if(point<=0.0 || !SymbolInfoTick(symbol,tick) ||
      tick.bid<=0.0 || tick.ask<=0.0 || tick.ask<tick.bid)
      return true; // The normal market validator reports unavailable quotes.

   const double spread_points=(tick.ask-tick.bid)/point;
   if(spread_points<=spread_ceiling)
      return true;

   decision.mode=V28_NEWS_DANGER;
   decision.allow_new_entry=false;
   decision.reason=StringFormat(
      "Spread %.1f points exceeds %.1f-point ceiling: DANGER mode",
      spread_points,spread_ceiling);
   reason=decision.reason;
   Print("V29 "+decision.reason);
   return false;
}

#endif // V28_EA_NEWS_FILTER_MQH
