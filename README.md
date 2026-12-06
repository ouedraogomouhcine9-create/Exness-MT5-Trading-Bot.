# Exness MT5 Trading Bot

## Current development direction: Cahier maître v28

The active v28 development work is on branch `development/v28-eurusd`.

- First deployment target: **EURUSD only**, on one MT5 terminal and an Exness demo account.
- Strategy reference: the user's validated Cahier maître v28.
- The market-structure sequence H4 → H1 → M30 → M5 is the mandatory strategy foundation.
- FVG is optional and must be tested against the structure-only baseline.
- Order Blocks are not mandatory and are not automatically included.
- No live trading before compilation, backtesting, forward demo testing, and explicit validation.

## Development modules created

The following **14 source modules** are stored under `Modules/`:

- `EA_AccountCoordination.mqh`: terminal-wide atomic entry lease and persistent M30 setup records, including post-wick and confirmation timestamps.
- `EA_TradeReconciliation.mqh`: server order/deal reconciliation, partial-fill accounting and live-position identity checks.
- `EA_StructureAnalysis.mqh`: confirmed strict pivots, H4 HH/HL or LH/LL bias, close-only break helpers.
- `EA_H1CorrectionEngine.mqh`: H1 correction detection and correction-end methods A/B, including HL/LH validation.
- `EA_M30SetupEngine.mqh`: direct M30 BOS, post-wick confirmation, retest timing and protected-swing invalidation.
- `EA_M5TriggerEngine.mqh`: M5 direct and post-wick trigger states, HL/LH confirmation and structural SL calculation.
- `EA_RiskManagement.mqh`: risk-based volume sizing, aggregate risk and broker stop/freeze guards.
- `EA_AccountGuard.mqh`: account identity, initial Magic Number collision check and netting safeguards.
- `EA_NewsFilter.mqh`: EUR/USD MT5 economic-calendar filter with lead/post windows; blocks entries but does not close existing positions.
- `EA_OptionalFVG.mqh`: optional FVG confluence; structure-only remains possible.
- `EA_SignalQueue.mqh`: deterministic sequential candidate priority (included for future multi-symbol scope).
- `EA_TradeExecution.mqh`: guarded market-order submission, reconciliation and emergency handling of unprotected positions.
- `EA_PositionManagement.mqh`: TP calculation, persistent initial R, break-even and optional ATR trailing.
- `EA_LossStreakControl.mqh`: pause after three consecutive net losing closed positions, including entry costs.

These are development components, not separate trading robots. They are assembled into one self-contained source file for the first EURUSD deployment.

## Integrated EA candidate

`Experts/Robot_EURUSD_v28_INTEGRATED.mq5` contains the 14 modules plus the first orchestration layer:
- EURUSD-only chart operation; demo-account guard.
- Entries disabled by default (`InpEnableNewEntries=false`) until the user explicitly enables them after compilation/review.
- H4/H1 correction gate, M30 BOS/post-wick/retest sequence, M5 trigger, structural SL, risk sizing, news/FVG filters and trade management.
- One-position baseline, 0.5% initial trade risk and 1% aggregate EA risk cap.
- Persistent setup status written before an order request; uncertain execution blocks further entries.
- Final spread, quote, account, news and risk checks repeated under the shared entry lock.

The integrated file is a **build candidate**, not a compiled release. Static source checks have been performed (balanced braces, no duplicate V28 function definitions, no unresolved V28 function calls, no external include directives). This does not replace MetaEditor compilation or Strategy Tester/demo validation.

## Legacy prototype

`Experts/Exness_PA_SMC_EA.mq5` is retained as a historical research prototype only. It uses a different H1/M15/M5 EMA/FVG/OB-proxy strategy and does **not** represent the v28 strategy. Do not install it as the v28 robot.

## Validation status

The 14 modules and the integrated single-file candidate have been committed to `development/v28-eurusd`. Static review has corrected issues in the news event time window, M30 retest confirmation mode 2, H1/M5 HL-LH validation, M30 setup persistence, broker stop/freeze checks, loss-history cost accounting, and order-lock/reconciliation handling.

**No MetaEditor compilation, Strategy Tester run, or MT5 demo forward test has yet been performed.** The integrated file must first compile cleanly, then pass visual/log review and demo tests. New entries remain disabled by default. No profitability or execution-safety claim is made.

Next: compile `Experts/Robot_EURUSD_v28_INTEGRATED.mq5` in MetaEditor, fix every compiler error/warning that affects correctness, then run controlled demo tests. Keep the original `Robot_EURUSD_v28.mq5` scaffold and legacy prototype unchanged.

## Integrated v28 build candidate

A single-file integration candidate is now available at:

- `Experts/Robot_EURUSD_v28_INTEGRATED.mq5`

It combines the 14 development modules into one Expert Advisor source file. The current build includes:
- H4/H1/M30/M5 structure pipeline, M30 retest and M5 trigger;
- optional FVG filter (disabled by default);
- risk sizing, position limits, aggregate risk checks and loss-streak pause;
- account guard, entry lock, setup persistence and execution reconciliation;
- server-side SL verification, emergency protection/close handling, and position management;
- demo-account-only execution guard; new entries are disabled by default.

The integrated source has undergone static consistency checks (module function references, duplicate type/function names, event-handler count, preprocessor balance, and brace balance). These checks are **not** a substitute for MetaEditor compilation or MT5 Strategy Tester validation.

**Status: assembled candidate, not yet compiled or backtested. Do not enable live trading.** Next gate: compile in MetaEditor, resolve every compiler warning/error, then run controlled Strategy Tester and demo forward tests. The first intended environment remains one MT5 terminal, EURUSD, Exness demo.


Additional static-review corrections on 2026-12-06:
- Removed six leftover module `#include` directives from the standalone file; all 14 modules are already inlined.
- Persisted setup snapshots now use sub-second revision tokens and a before/after revision check to reject torn reads.
- Entry submission reloads the persisted setup under the shared lock and rejects stale, cancelled, expired or already-processed setups.
- H4 bias and the latest closed M30 protected swing are revalidated under the entry lock.
- A confirmed M30 setup is cancelled if a later M30 close invalidates its protected swing before M5 entry.
- Position sizing and TP use a configured adverse-price buffer; after the server fill, actual position risk is recalculated. If it exceeds the approved risk budget, an emergency close is attempted and new entries are blocked if closure is not confirmed.
- A confirmed server rejection is distinguished from an uncertain execution marker, avoiding a false permanent IN_PROGRESS state.

Market/Exchange Execution can ignore the request price and deviation fields; post-fill risk verification is therefore required and is not a substitute for broker-side execution testing.
