# Barq

**One options volatility surface across Base and Unichain, kept arbitrage-free every second by a Reactive contract.**

Barq (Arabic for lightning) is built by Favour ([@Favour_D_Crier](https://x.com/Favour_D_Crier)) for the Reactive Omni Buildathon, *Every Second Counts* track.

DeFi options markets are split across chains. The same call can be priced differently on two L2s, and one chain's pricing can break rules that options prices must always obey. Barq watches two option pools on two chains as one merged surface. The moment a quote creases it, Barq trades the crease away on both chains. The whole loop runs in seconds, with no bot and no server.

## How it works

```
 Base Sepolia                     Reactive Lasna                   Unichain Sepolia
 ┌──────────────┐  Quote event   ┌──────────────────────┐  Quote event   ┌──────────────┐
 │  BarqPool    │ ─────────────► │        Barq          │ ◄───────────── │  BarqPool    │
 │  2x4 calls   │                │  merged surface      │                │  2x4 calls   │
 └──────────────┘                │  4 no-arb rules      │                └──────────────┘
 ┌──────────────┐  callback      │  arb state machine   │  callback      ┌──────────────┐
 │ BarqExecutor │ ◄───────────── │                      │ ─────────────► │ BarqExecutor │
 │  USDC inv.   │ ─────────────► │                      │ ◄───────────── │  USDC inv.   │
 └──────────────┘ Filled/Failed  └──────────────────────┘ Filled/Failed  └──────────────┘
```

1. **Watch.** Barq subscribes to `Quote` events from both pools (2 expiries x 4 strikes each), so it holds a live 16-point surface.
2. **Check.** On every quote it checks four model-free no-arbitrage rules across both chains:

   | Rule | Must hold | Trade when broken |
   |---|---|---|
   | Same strike | one series, one price across chains | buy the cheap chain, sell the rich chain |
   | Vertical | C(K2) ≤ C(K1) for K2 > K1 | buy K1, sell K2 |
   | Butterfly | 2·C(K) ≤ C(K−Δ) + C(K+Δ) | buy both wings, sell 2x the body |
   | Calendar | C(near) ≤ C(far) at the same strike | buy far, sell near |

   Each trade pays at least zero at expiry whatever the stock does, so the premium Barq collects up front is locked in as profit. Barq takes the widest crease first.
3. **Survive its own impact.** Barq only trades a crease that is still worth it after the price impact of trading it. Without this, a trade can overshoot fair value and open the mirror-image crease on the other chain, and the two venues ping-pong forever. (The tests caught exactly that.)
4. **Act.** Barq groups the legs by chain and sends one callback per chain, with slippage limits on every leg. Each executor runs its legs all-or-nothing and reports back with `LegsFilled` or `LegsFailed`. It never reverts, because a revert would be invisible to Barq.
5. **Recover.** Cross-chain execution is not atomic, so every arb runs a state machine:

   ```
   PENDING ──both sides filled──────────────► DONE
      │
      ├──one side failed, other filled──► UNWINDING ──► UNWOUND   (filled side reversed)
      ├──nothing filled─────────────────► ABORTED
      └──side silent past the deadline──► UNWINDING / ABORTED     (checked on every event + cron)
   ```

   A fill that lands after its arb was abandoned is unwound too, so Barq is never left holding one leg.

Latency is measured end to end. Each callback carries the origin quote's block timestamp, and each executor records the block timestamp of its fill.

## What's real and what's simulated

The two option pools are deployed by this project to simulate a fragmented market. There is no live NVDA options pool on either testnet. Their quotes are moved by a script (`crease.mjs`) standing in for real order flow. Everything Barq does on top is real: event subscriptions, cross-chain callbacks, fills, failures, unwinds and settlement.

Calls are cash-settled in USDC and fully collateralized: a writer locks `cap` (500 USDC) per unit.

## Contracts

| Contract | Chain | Role |
|---|---|---|
| `src/Barq.sol` | Reactive Lasna | Reactive brain: surface, rules, impact guard, state machine |
| `src/BarqExecutor.sol` | Base Sepolia, Unichain Sepolia | Executes legs from the callback proxy, reports outcomes, unwinds |
| `src/BarqPool.sol` | Base Sepolia, Unichain Sepolia | Minimal options AMM, 2 expiries x 4 strikes, price impact per trade |
| `src/mocks/MockUSDC.sol` | both | Test USDC |

Built on the Omni API: `SYSTEM.subscribe(...)`, `react(LogRecord) onlySystem`, `SYSTEM.requestCallbackV_1_0(...)`. The executors check both `msg.sender == callback proxy` and the injected reactive sender address.

### Deployed addresses

| | Address |
|---|---|
| Barq (Lasna) | `TBD` |
| BarqPool (Base Sepolia) | `TBD` |
| BarqExecutor (Base Sepolia) | `TBD` |
| BarqPool (Unichain Sepolia) | `TBD` |
| BarqExecutor (Unichain Sepolia) | `TBD` |

### Full-loop transactions

Paste the output of `node status.mjs` here: origin quote → Barq reactive tx → fills on each chain, plus one forced failure and its unwind.

## Tests

```bash
forge test
```

15 tests, run against a mocked system contract and callback proxies. They cover:

- a flat surface never trades
- same-strike, butterfly and calendar creases fill on both chains
- the widest crease wins
- profit is identical at every settlement price for a same-strike pair
- a butterfly never loses at any settlement price from 140 to 220
- a failed side is unwound
- a silent side times out and is unwound
- slippage failures are unwound
- a one-chain arb aborts cleanly
- no ping-pong under high impact
- only the proxy plus Barq can execute
- only the system contract can call `react`

## Run it

Everything deploys from a phone with Node (Termux works).

```bash
cd deploy
npm install
cp .env.example .env      # add PRIVATE_KEY
node deploy.mjs           # 7 contracts across 3 chains, links executors to Barq
node seed.mjs             # same flat surface on both venues: Barq must stay idle
node crease.mjs same      # Unichain near 190 call 4 -> 6: cross-chain same-strike arb
node status.mjs           # full loop with explorer links and latency
node reset.mjs            # flatten between runs
node crease.mjs butterfly # Base far 180 call 13 -> 17
node crease.mjs calendar  # near 160 above far 160 on both venues
node crease.mjs chaos     # Unichain executor fails on purpose: watch the unwind
node export-dashboard.mjs # writes dashboard/config.json
```

Funding: Base Sepolia and Unichain Sepolia ETH for gas, plus Lasna REACT. To get REACT, send Sepolia ETH to the faucet contract `0x9b9BB25f1A81078C544C829c5EB7822d747Cf434` on Ethereum Sepolia.

### Dashboard

`dashboard/` is a static page that reads the live contracts. It shows both venues' surfaces with implied volatility, the state of each rule, and every arb's loop with explorer links. A bolt is drawn between the cells Barq trades. Deploy the folder to any static host (for example `vercel deploy dashboard`).

## Limits

- Pools are simulated venues; a production version would plug into real options AMMs on each chain.
- Strikes must be equally spaced for the butterfly rule as written.
- One active arb at a time, by design: it keeps inventory and failure handling simple and correct.
- The calendar rule assumes no dividends, which holds for tokenized stocks that don't pass dividends through.
