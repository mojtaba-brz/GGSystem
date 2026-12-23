# GGSystem

Native MT5 EA for XAUUSD (including broker suffixes if base currency is XAU and profit currency is USD).

## Strategy

For each new broker D1 candle with open O:

| Order | Entry | Stop loss | Take profit |
| --- | --- | --- | --- |
| Sell limit | O + distance | entry + SL | entry - TP |
| Buy limit | O - distance | entry - SL | entry + TP |

Distances are absolute quote-price changes, not points or account-currency profit.

| Input | Default |
| --- | --- |
| InpEntryDistance | 15.0 |
| InpTakeProfit | 15.0 |
| InpStopLoss | 15.0 |
| InpLots | 0.01 |
| InpMagic | 26001223 |
| InpTradeCurrentDayOnStart | false |
| InpRetrySeconds | 30 |
| InpCloseDeviationPoints | 20 |
| InpCloseBeforeSessionEndMinutes | 5 |

## Daily lifecycle

- Wait for a new D1 candle on initial mid-day attachment, unless InpTradeCurrentDayOnStart is enabled or the EA is recovering the active day. Chart timeframe is irrelevant.
- At most one accepted order per side per day. On the first confirmed SL exit deal, cancel all remaining GGSystem pending orders and block new entries until the next broker D1 day. An already-open opposite position retains its own SL/TP until TP or daily cutoff triggers full liquidation. Cancelled or filled entries are not replenished.
- On the first confirmed TP exit deal, cancel all pending orders and close all remaining positions belonging to this symbol and magic number. No more entries until the next broker D1 day.
- At the daily cutoff, also cancel all pending orders and close all positions, regardless of profit/loss. The cutoff is the earlier of the D1 boundary and the end of the last available trading session within that D1 day, minus the configurable buffer (default five minutes). This is intentional pre-close liquidation because positions cannot reliably be closed after the market shuts.
- A one-second timer supports cleanup without fresh chart ticks. Failed/partial closes are retried; unresolved prior-day exposure blocks new entries. Market closures, disconnection, slippage, unexpected holiday schedules and broker rejection can prevent timely liquidation. The EA cannot guarantee a flat account at session end.
- Prefer server-side expiration at the cutoff, then day-bound expiration modes if needed. No GTC fallback. If the broker schedule or supported expiration is unavailable, do not place orders.
- The EA never deliberately closes other symbols or magic numbers. A hedging account is required for independent positions. Use a single running instance per account/server/symbol/magic, including across terminals.
- Definitive order rejections may be retried at the original daily levels, never at market. Ambiguous submissions suppress further attempts for that side that day. Terminal global variables and order/deal history support restart recovery; a crash between persisting an intent and sending can conservatively skip a side.

## Install

1. MT5 > File > Open Data Folder.
2. Copy the contents of the repository's MQL5 directory into the terminal's MQL5 directory.
3. Compile MQL5/Experts/GGSystem/GGSystem.mq5 in MetaEditor.
4. Test using the broker's XAUUSD, hedging account and Every tick based on real ticks when available. Run on a demo account before live use.

## Validation

Portable calculation tests:

```sh
g++ -std=c++17 -Wall -Wextra -Werror -I MQL5/Include tests/levels_test.cpp -o /tmp/gg_levels_test
/tmp/gg_levels_test
```

The same checks are available in MQL5/Scripts/GGSystem/GGLevelsTest.mq5.

Native acceptance checklist (not yet executed):
- Compile EA and script with zero errors/warnings.
- Validate exact daily levels, configurable parameters, order count and different chart timeframes.
- TP on either side: cancel other pending order, close any remaining position, no re-entry. SL on either side: cancel other pending order, no re-entry; any already-open opposite position retains its SL/TP. Verify SL recovery after restart/disconnection and retry of rejected cancellations.
- TP while disconnected, restart after TP, partial/rejected close, simultaneous fill/cancel race, next-day restart.
- Cutoff with open positions and pending orders, no fresh chart tick, split sessions, Friday close, broker holiday schedule, midnight boundary, missed cutoff and cleanup on reopen.
- Confirm unrelated manual and other-magic trades are untouched.

Native compilation, MT5 Strategy Tester and broker integration are required before live deployment.
