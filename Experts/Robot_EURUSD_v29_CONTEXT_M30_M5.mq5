#property strict
#property version "1.355"
#property description "v29 EURUSD autonomous M5 direct-break and liquidity-sweep engine; demo guard."

/*
SPECIFICATION CONTROL
Historical V28 rules are archival references only; they do not override the
current V29 specification below.
ACTIVE V29: H4/H1/M30 provide context only and never activate, delay, or veto
an M5 entry. M5 independently trades BUY/SELL using two paths: a confirmed
pivot close-break, or opposite-side liquidity sweep -> reclaim -> confirmed
HL/LH -> internal structure break. Demo-only experimental risk defaults to
20.00% per position; aggregate cap is automatic (risk x max positions), giving
60.00% with three positions. Lot sizing compounds with current ACCOUNT_EQUITY.
A hard demo-account guard blocks every entry on real accounts. V28 remains untouched.
*/
#define EA_MAGIC_NUMBER 2026120801

//+------------------------------------------------------------------+

// V29 physically separated modules; include order preserves original dependencies.
#include "Include\\V29\\EA_AccountCoordination.mqh"
#include "Include\\V29\\EA_TradeReconciliation.mqh"
#include "Include\\V29\\EA_StructureAnalysis.mqh"
#include "Include\\V29\\EA_M5TriggerEngine.mqh"
#include "Include\\V29\\EA_RiskManagement.mqh"
#include "Include\\V29\\EA_AccountGuard.mqh"
#include "Include\\V29\\EA_NewsFilter.mqh"
#include "Include\\V29\\EA_OptionalFVG.mqh"
#include "Include\\V29\\EA_TradeExecution.mqh"
#include "Include\\V29\\EA_PositionManagement.mqh"
#include "Include\\V29\\EA_LossStreakControl.mqh"
#include "Include\\V29\\V29_CoreEngine.mqh"
