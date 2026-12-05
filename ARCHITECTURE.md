# Barq architecture

Barq is three kinds of contract on three chains, wired together by Reactive Network.

```
 Base Sepolia                         Reactive Lasna                      Unichain Sepolia
 ┌───────────────────────┐            ┌────────────────────────┐          ┌───────────────────────┐
 │ BarqVault             │◄─NAV relay─┤                        │◄── Nav ──┤ BarqExecutor          │
 │  bqUSDC shares        │            │         Barq           │          │  inventory + positions│
 │  deposit / withdraw   │            │                        │◄─ Quote ─┤ BarqPool              │
 ├───────────────────────┤            │  merged surface (16)   │          │  2 expiries x 4 strikes│
 │ BarqExecutor          │◄─callback──┤  4 no-arb rules        ├─callback►│                       │
 │  capital from vault   ├─Filled/───►│  impact guard          │◄─Filled/─┤                       │
 ├───────────────────────┤  Failed    │  arb state machine     │  Failed  └───────────────────────┘
 │ BarqPool              ├── Quote ──►│  NAV relay             │
 └───────────────────────┘            └────────────────────────┘
```

## Contracts

| Contract | Chain | Job |
|---|---|---|
| `Barq.sol` | Reactive Lasna | Subscribes to both pools and both executors. Holds the merged surface, checks the rules, dispatches legs, runs the state machine, relays Unichain NAV to the vault. |
| `BarqExecutor.sol` | both | Receives legs from the callback proxy, runs one chain's legs all-or-nothing, reports `LegsFilled` / `LegsFailed` / `LegsUnwound` and its `Nav`. Never reverts on a failed trade, because a revert is invisible to Barq. |
| `BarqVault.sol` | Base | Takes deposits, mints bqUSDC, pays withdrawals from Base liquidity. Share price = vault cash + Base executor NAV + Unichain executor NAV (relayed by Barq). |
| `BarqPool.sol` | both | Simulated options venue: cash-settled, fully collateralized calls with a price impact per trade. |

## The life of a quote

1. A quote changes on a pool. The pool emits `Quote(expiry, strike, premium, timestamp)`.
2. Reactive Network delivers it to `Barq.react()`. Barq updates its 2 x 2 x 4 surface (venue x expiry x strike).
3. If no arb is active, Barq scans every series for the widest violation of four model-free rules:

   | Rule | Must hold | Trade when broken |
   |---|---|---|
   | Same strike | one series, one price across venues | buy cheap venue, sell rich venue |
   | Vertical | C(K+1) ≤ C(K) | buy K, sell K+1 |
   | Butterfly | 2·C(K) ≤ C(K−1) + C(K+1) | buy wings, sell 2x body |
   | Calendar | C(near) ≤ C(far) | buy far, sell near |

4. **Impact guard.** The crease must be worth more than the price impact of trading it. Without this a trade overshoots fair value, opens the mirror crease on the other chain, and the two venues ping-pong forever.
5. **Inventory check** against each executor's last reported balance.
6. Legs are grouped by venue. One `requestCallbackV_1_0` per venue, with slippage limits on every leg and the origin quote's timestamp in the payload.

## The arb state machine

```
            both sides filled
 PENDING ─────────────────────────────────► DONE
    │
    │ one side failed / deadline passed
    ├── another side already filled ──► UNWINDING ──► UNWOUND
    └── nothing filled ───────────────► ABORTED

 A fill that arrives after FAILING / ABORTED / UNWINDING is unwound immediately.
```

Deadlines are timestamps, not block counts (Base Sepolia makes a block every 200 ms). They're checked at the start of every `react()` and on a 100-block cron tick (~110 s).

## Cross-chain NAV

The vault on Base has to price shares against capital on two chains. The Base executor's NAV is read directly. For Unichain:

1. The Unichain executor emits `Nav(value, ts)` after every leg batch and unwind, and on `pokeNav()`.
2. Barq is subscribed to that event and answers with a callback to `BarqVault.reportRemote(rvm, value, ts)` on Base.
3. The vault checks the callback proxy and the injected reactive sender, then stores the value.

No bridge, no oracle: the same reactive contract that trades also keeps the books.

NAV marks open positions at each pool's current quote (or at payoff once settled). A production version should mark from a manipulation-resistant source before real money goes in.

## Security model

- Executors and the vault accept calls only from their chain's callback proxy **and** only when the injected sender is the Barq contract (`setBarq` is set-once).
- Executors run each venue's legs inside `try this.runLegs()` so a failure is reported, not reverted.
- Vault withdrawals are capped at Base liquidity; capital on Unichain is counted but not instantly withdrawable.
- One active arb at a time keeps inventory and failure handling simple and correct.

## Costs on Lasna

Every event Barq reacts to costs REACT. Live run #1 used a 10-block cron and burned about 2 REACT an hour idle; the current build uses a 100-block cron. Rewriting a full surface emits 16 quotes, so `reset.mjs` only rewrites quotes that changed.

## Testing

29 tests and 1,560 scenarios per run (`forge test`), against a mocked system contract and callback proxies. Six properties are fuzzed 256 times each: never loses at expiry, legs always match, never stuck, converges, fair surface is quiet, unwind leaves nothing open.
