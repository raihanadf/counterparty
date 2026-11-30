<div align="center">

<img src="https://raw.githubusercontent.com/raihanadf/counterparty/main/Assets/AppIcon.png?v=0.1.0" width="128" alt="counterparty icon">

# counterparty

**see who's on the other side of the trade.**

live order flow for crypto perps, the same data as [aggr.trade](https://aggr.trade), in a native mac app.

[**download for mac**](https://github.com/raihanadf/counterparty/releases/latest/download/Counterparty.dmg)

<sub>free · macos 14 or later · swift, no dependencies</sub>

</div>

## features

- aggr's chart, averaged across every perp, 5s to 1W, back to dec 2020
- vwap, anchored vwap and rsi
- real order book per exchange, with its tape
- a market stall under the book: a buyer and a seller trade and fight over the price, with sound
- any coin, ⌘P to search
- tabs that keep streaming in the background
- (?) mode explains every number
- trackpad gestures, tradingview style
- journal: right-click the chart to pin a note, share it as a picture in any theme
- 9 themes, or import your own
- works behind dns blocks
- updates itself

## build

```sh
./bundle.sh && open Counterparty.app
```
