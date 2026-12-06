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

The following source modules have been added under `Modules/`:

- `EA_AccountCoordination.mqh`: terminal-wide atomic entry lease and persistent M30 setup records.
- `EA_TradeReconciliation.mqh`: server order/deal reconciliation, partial-fill accounting and live-position lookup.
- `EA_StructureAnalysis.mqh`: confirmed strict pivots, H4 HH/HL or LH/LL bias, close-only break helpers.
- `EA_H1CorrectionEngine.mqh`: H1 correction detection and correction-end methods A/B.
- `EA_M30SetupEngine.mqh`: direct M30 BOS, post-wick confirmation, retest timing and protected-swing invalidation.
- `EA_M5TriggerEngine.mqh`: M5 direct and post-wick trigger states, plus structural SL calculation.
- `EA_RiskManagement.mqh`: risk-based volume sizing, aggregate risk and broker/quote guards.
- `EA_AccountGuard.mqh`: account identity, initial Magic Number collision check and netting safeguards.
- `EA_NewsFilter.mqh`: EUR/USD MT5 economic-calendar filter; blocks entries but does not close existing positions.
- `EA_OptionalFVG.mqh`: optional FVG confluence; structure-only remains possible.
- `EA_SignalQueue.mqh`: deterministic sequential candidate priority.
- `EA_TradeExecution.mqh`: guarded market-order submission, reconciliation and emergency handling of unprotected positions.
- `EA_PositionManagement.mqh`: TP calculation, persistent initial R, break-even and optional ATR trailing.
- `EA_LossStreakControl.mqh`: pause after three consecutive net losing closed positions.

These are development components, not separate trading robots. They are intended to be assembled into one final `.mq5` Expert Advisor. Their presence in GitHub does not mean they have compiled or passed MT5 tests.

## Current main EA scaffold

### `Experts/Robot_EURUSD_v28.mq5`

The current file is still the Stage 1 inventory scaffold:
- Fixed EA Magic Number shared by all instances and symbols.
- Account-wide inventory of positions belonging to this EA.
- Position ticket, identifier, symbol, direction, volume, entry, SL, TP and open time.
- Estimate of remaining monetary risk to the current SL using `OrderCalcProfit`.
- Rebuild of the inventory from actual MT5 account state on ticks and trade transactions.
- **No order placement is implemented in this main file yet.**

The Magic Number is a proposed permanent identifier. Its initial collision check must be completed on the target account before trading is enabled.

## Legacy prototype

`Experts/Exness_PA_SMC_EA.mq5` is retained as a historical research prototype only. It uses a different H1/M15/M5 EMA/FVG/OB-proxy strategy and does **not** represent the v28 strategy. Do not install it as the v28 robot.

## Validation status

The 13 source modules have been authored and committed to GitHub. The first static review pass has begun:

- `EA_TradeReconciliation.mqh`: hardened to check deal direction consistency, reject conflicting position identifiers, and validate the live position's identifier, symbol and Magic Number.
- `EA_AccountCoordination.mqh`: added lease renewal for the terminal-wide entry lock. The caller must renew before expiry; loss of ownership blocks entry.

These are code-review changes only. **No module has yet been compiled in MetaEditor or tested in MT5.** Static review and integration remain in progress. No profitability or execution-safety claim is made.

Next: continue reviewing the modules, then integrate them into one `Experts/Robot_EURUSD_v28.mq5`, and compile/test in MetaEditor/MT5 on the Exness demo account.
