//+------------------------------------------------------------------+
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
   datetime next_event_time;
   string next_event_name;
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
   decision.mode=V28_NEWS_NORMAL;
   decision.calendar_reliable=false;
   decision.allow_new_entry=false;
   decision.next_event_time=0;
   decision.next_event_name="";
   decision.reason="Calendar not checked";

   if(lead_minutes<0 || post_minutes<0)
   {
      decision.mode=V28_NEWS_DANGER;
      decision.reason="Invalid news-window configuration";
      return false;
   }

   const datetime now=TimeTradeServer();
   if(now<=0)
   {
      decision.mode=V28_NEWS_DANGER;
      decision.reason="Trade-server time unavailable";
      return false;
   }

   MqlCalendarValue values[];
   // Include events approaching within the lead window and events that
   // occurred within the post-event protection window.
   const datetime from_time=now-post_minutes*60;
   const datetime to_time=now+lead_minutes*60;

   ResetLastError();
   const int count=CalendarValueHistory(values,from_time,to_time,NULL,"EUR");
   if(count<0)
   {
      decision.mode=V28_NEWS_DANGER;
      decision.reason=StringFormat(
         "EUR calendar query failed; block entries (error %d)",GetLastError());
      return false;
   }

   MqlCalendarValue usd_values[];
   ResetLastError();
   const int usd_count=CalendarValueHistory(
      usd_values,from_time,to_time,NULL,"USD");
   if(usd_count<0)
   {
      decision.mode=V28_NEWS_DANGER;
      decision.reason=StringFormat(
         "USD calendar query failed; block entries (error %d)",GetLastError());
      return false;
   }

   decision.calendar_reliable=true;
   decision.allow_new_entry=true;

   for(int pass=0;pass<2;pass++)
   {
      const int total=(pass==0 ? count : usd_count);
      for(int i=0;i<total;i++)
      {
         ulong event_id=0;
         datetime event_time=0;
         if(pass==0)
         {
            event_id=values[i].event_id;
            event_time=values[i].time;
         }
         else
         {
            event_id=usd_values[i].event_id;
            event_time=usd_values[i].time;
         }

         MqlCalendarEvent event;
         if(!CalendarEventById(event_id,event))
         {
            decision.mode=V28_NEWS_DANGER;
            decision.allow_new_entry=false;
            decision.reason="Calendar event details unavailable; block entries";
            decision.calendar_reliable=false;
            return false;
         }

         if(event.importance==CALENDAR_IMPORTANCE_LOW)
            continue;

         
         if(event_time<=0) continue;

         if(decision.next_event_time==0 ||
            MathAbs((double)(event_time-now))<
            MathAbs((double)(decision.next_event_time-now)))
         {
            decision.next_event_time=event_time;
            decision.next_event_name=event.name;
         }

         if(event.importance==CALENDAR_IMPORTANCE_HIGH)
         {
            decision.mode=V28_NEWS_MODE_NEWS;
            decision.allow_new_entry=false;
            decision.reason="High-impact EUR/USD event window";
         }
         else if(event.importance==CALENDAR_IMPORTANCE_MODERATE &&
                 decision.mode!=V28_NEWS_DANGER)
         {
            decision.mode=V28_NEWS_DANGER;
            decision.allow_new_entry=false;
            decision.reason="Medium-impact EUR/USD event: danger mode";
         }
      }
   }

   if(decision.mode==V28_NEWS_NORMAL)
   {
      decision.allow_new_entry=true;
      decision.reason="No high- or medium-impact EUR/USD event in configured window";
   }

   return true;
}

#endif // V28_EA_NEWS_FILTER_MQH
