# Exness MT5 Trading Bot

## Current development direction: Cahier maître v28

The active v28 development work is on branch `development/v28-eurusd`.

- First deployment target: **EURUSD only**, on one MT5 terminal and an Exness demo account.
- Strategy reference: the user's validated Cahier maître v28.
- The market-structure sequence H4 → H1 → M30 → M5 is the mandatory strategy foundation.
- FVG is optional and must be tested against the structure-only baseline.
- Order Blocks are not mandatory and are not automatically included.
- No live trading before compilation, backtesting, forward demo testing, and explicit validation.

## Current implementation status

### `Experts/Robot_EURUSD_v28.mq5`

Stage 1 scaffold:
- Fixed EA Magic Number shared by all instances and symbols.
- Account-wide inventory of positions belonging to this EA.
- Position ticket, identifier, symbol, direction, volume, entry, SL, TP and open time.
- Estimate of remaining monetary risk to the current SL using `OrderCalcProfit`.
- Rebuild of the inventory from actual MT5 account state on ticks and trade transactions.
- **No order placement is implemented.**

The Magic Number in the scaffold is a proposed permanent identifier. It must be checked for collision on the target account before any trading functionality is enabled.

## Legacy prototype

`Experts/Exness_PA_SMC_EA.mq5` is retained as a historical research prototype only. It uses a different H1/M15/M5 EMA/FVG/OB-proxy strategy and does **not** represent the v28 strategy. Do not install it as the v28 robot.

## Validation status

The v28 scaffold has been committed to GitHub but has **not yet been compiled in MetaEditor or tested in MT5**. No profitability or execution-safety claim is made.

Next development stages: reconciliation and inventory hardening, shared coordination/locking, persistent M30 setup state, signal queue/priority, then the strategy and risk/execution layers.
