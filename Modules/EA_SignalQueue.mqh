//+------------------------------------------------------------------+
//| EA_SignalQueue.mqh                                               |
//| v28: deterministic sequential priority for confirmed candidates  |
//+------------------------------------------------------------------+
#ifndef V28_EA_SIGNAL_QUEUE_MQH
#define V28_EA_SIGNAL_QUEUE_MQH

enum V28_CandidateStatus
{
   V28_CANDIDATE_NEW=0,
   V28_CANDIDATE_PROCESSING=1,
   V28_CANDIDATE_EXECUTED=2,
   V28_CANDIDATE_REJECTED=3,
   V28_CANDIDATE_STALE=4
};

struct V28_SignalCandidate
{
   string symbol;
   int direction;
   ulong setup_id;
   datetime confirmation_time;
   datetime expiry_time;
   V28_CandidateStatus status;
   string rejection_reason;
};

//+------------------------------------------------------------------+
//| Priority: oldest confirmation, then symbol A-Z, then setup ID.  |
//+------------------------------------------------------------------+
bool V28_CandidateComesBefore(const V28_SignalCandidate &a,
                              const V28_SignalCandidate &b)
{
   if(a.confirmation_time!=b.confirmation_time)
      return (a.confirmation_time<b.confirmation_time);

   if(a.symbol!=b.symbol)
      return (StringCompare(a.symbol,b.symbol,false)<0);

   return (a.setup_id<b.setup_id);
}

//+------------------------------------------------------------------+
//| Stable insertion sort. No simultaneous order sends are allowed. |
//+------------------------------------------------------------------+
void V28_SortSignalCandidates(V28_SignalCandidate &candidates[])
{
   const int total=ArraySize(candidates);
   for(int i=1;i<total;i++)
   {
      V28_SignalCandidate key=candidates[i];
      int j=i-1;
      while(j>=0 && V28_CandidateComesBefore(key,candidates[j]))
      {
         candidates[j+1]=candidates[j];
         j--;
      }
      candidates[j+1]=key;
   }
}

//+------------------------------------------------------------------+
//| Remove expired or malformed candidates before processing.       |
//+------------------------------------------------------------------+
void V28_MarkInvalidCandidates(V28_SignalCandidate &candidates[],
                               const datetime now)
{
   for(int i=0;i<ArraySize(candidates);i++)
   {
      if(candidates[i].status!=V28_CANDIDATE_NEW)
         continue;

      if(candidates[i].symbol=="" || candidates[i].setup_id==0 ||
         (candidates[i].direction!=1 && candidates[i].direction!=-1) ||
         candidates[i].confirmation_time<=0 ||
         candidates[i].expiry_time<=candidates[i].confirmation_time)
      {
         candidates[i].status=V28_CANDIDATE_REJECTED;
         candidates[i].rejection_reason="Malformed signal candidate";
         continue;
      }

      if(now<=0 || now>candidates[i].expiry_time)
      {
         candidates[i].status=V28_CANDIDATE_STALE;
         candidates[i].rejection_reason="Signal expired before processing";
      }
   }
}

#endif // V28_EA_SIGNAL_QUEUE_MQH
