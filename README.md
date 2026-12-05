<p align="center"><img src="dashboard/mark.svg" width="88" alt="Barq"></p>

<h1 align="center">Barq</h1>

<p align="center"><b>Catch the gap between chains.</b><br>
The same token can trade at a different price on different blockchains. Barq watches live Uniswap pools on Base and Unichain and, the moment they disagree, buys on the cheaper chain and sells on the pricier one, in seconds.</p>

<p align="center">
<a href="https://barq-surface.vercel.app">Website</a> ·
<a href="https://barq-surface.vercel.app/app/">App</a> ·
<a href="ARCHITECTURE.md">Architecture</a> ·
<a href="#barq-on-real-markets">Real markets</a> ·
<a href="#tests">Tests</a>
</p>

Built by Favour ([@Favour_D_Crier](https://x.com/Favour_D_Crier)) for the Reactive Omni Buildathon, *Every Second Counts* track. Barq is Arabic for lightning.

![Barq landing page](docs/landing.png)

## Why

Each blockchain is its own market, so the same token drifts to different prices on different chains. Right now ETH trades around **3,260 USDC** in Base Sepolia's live Uniswap v3 pool and around **29,900 USDC** in Unichain Sepolia's. Bots that close gaps like this need a server, keys and inventory on every chain, and nobody can verify what they do.

Barq does it with no server. One reactive contract on Reactive Network watches both pools, buys on the cheaper chain and sells on the pricier one through Reactive callbacks, and reverses any side that fills alone.

| Without Barq | With Barq |
|---|---|
| Same token, different price per chain | Barq trades the gap the moment it appears |
| Captured by private bots | Done by a public, verifiable contract |
| A failed leg leaves someone holding half a trade | A failed leg is reversed automatically |
| Cross-chain value needs a bridge or an oracle | Barq reports it with a Reactive callback |

## Barq on real markets

`src/spot/` trades two **live Uniswap v3 WETH/USDC pools** that exist independently of Barq:

| Pool | Chain | Address |
|---|---|---|
| WETH/USDC 0.3% | Base Sepolia | [`0x46880b404CD35c165EDdefF7421019F8dD25F4Ad`](https://sepolia.basescan.org/address/0x46880b404CD35c165EDdefF7421019F8dD25F4Ad) |
| WETH/USDC 0.3% | Unichain Sepolia | [`0x8F463126bBEA80A10DF9Bf6FF5455B6B0292B34e`](https://sepolia.uniscan.xyz/address/0x8F463126bBEA80A10DF9Bf6FF5455B6B0292B34e) |

1. **Watch.** `BarqSpot` (Reactive Lasna) subscribes to both pools' `Swap` events and reads the live price from each one.
2. **Spot.** When ETH is more than 2% cheaper on one chain, and the swap came from outside (Barq ignores its own executors), it opens an arb.
3. **Trade.** One callback per chain: `BarqSpotExecutor` buys ETH with USDC on the cheap pool and sells WETH for USDC on the expensive pool, calling the Uniswap pool directly.
4. **Recover.** Each side reports `Filled` or `Failed`. If one side fails, Barq swaps the filled side back.

Verified against forks of both live pools: an outside swap on Base set Barq off, which bought **0.00052 ETH for 1.70 USDC on Base (0s)** and sold **0.0005 ETH for 14.92 USDC on Unichain (3s)**.

```bash
cd deploy
node spot.mjs deploy    # executors on both live pools + Barq on Lasna
node spot.mjs trigger   # a real 0.10 USDC swap on Base's pool from your wallet
node spot.mjs status    # every arb with tx links and latency
```

## What you can do

| Who | Action | Where |
|---|---|---|
| Depositor | Get 1,000 test USDC, deposit, watch your share price, withdraw | [App → Vault](https://barq-surface.vercel.app/app/) |
| Anyone | Watch both chains' prices, the four rules, and every trade with on-chain proof | [App → Live engine](https://barq-surface.vercel.app/app/#engine) |
| Operator | Deploy, crease, reset, force a failure, top up REACT | [`deploy/`](deploy) scripts |

![Barq app](docs/app.png)

## Who can call what

| Action | Barq (Lasna) | Callback proxy | Owner | Depositor | Anyone |
|---|---|---|---|---|---|
| Execute or unwind legs on an executor | ✅ via proxy only | ✅ carries it | ❌ | ❌ | ❌ |
| Report Unichain value to the vault | ✅ via proxy only | ✅ carries it | ❌ | ❌ | ❌ |
| Deposit / withdraw | ❌ | ❌ | ✅ | ✅ | ✅ with USDC |
| Release executor capital | ❌ | ❌ | ✅ | ✅ through vault withdraw | ❌ |
| Pause Barq, tune params, rescan | ❌ | ❌ | ✅ | ❌ | ❌ |
| Arm the chaos switch (demo) | ❌ | ❌ | ✅ | ❌ | ❌ |
| Move pool quotes (simulated market flow) | ❌ | ❌ | ✅ | ❌ | ❌ |

Every callback is checked twice: `msg.sender` must be the chain's callback proxy, and the injected sender must be the Barq contract (`setBarq` is set-once).

## Verified on testnet

### Live deployment (vault)

| Contract | Chain | Address |
|---|---|---|
| Barq | Reactive Lasna | [`0xcA5A929DA69F09b1956706086955cBad40674Dfd`](https://lasna.reactscan.net/address/0xcA5A929DA69F09b1956706086955cBad40674Dfd) |
| BarqVault | Base Sepolia | [`0xE0a63F26aF70211F5edcd6DB766CB50BBF1686a2`](https://sepolia.basescan.org/address/0xE0a63F26aF70211F5edcd6DB766CB50BBF1686a2) |
| BarqExecutor | Base Sepolia | [`0x0426c8160DB0CA3c5980c45305DE2737658C048C`](https://sepolia.basescan.org/address/0x0426c8160DB0CA3c5980c45305DE2737658C048C) |
| BarqPool | Base Sepolia | [`0x55B21D3be9eA2048D9BC599d9747e33409c2cF80`](https://sepolia.basescan.org/address/0x55B21D3be9eA2048D9BC599d9747e33409c2cF80) |
| Test USDC | Base Sepolia | [`0x71295F84d20F61Ffc6eC021Ee1781AAa00D61c0f`](https://sepolia.basescan.org/address/0x71295F84d20F61Ffc6eC021Ee1781AAa00D61c0f) |
| BarqExecutor | Unichain Sepolia | [`0xE0a63F26aF70211F5edcd6DB766CB50BBF1686a2`](https://sepolia.uniscan.xyz/address/0xE0a63F26aF70211F5edcd6DB766CB50BBF1686a2) |
| BarqPool | Unichain Sepolia | [`0x0426c8160DB0CA3c5980c45305DE2737658C048C`](https://sepolia.uniscan.xyz/address/0x0426c8160DB0CA3c5980c45305DE2737658C048C) |

The cross-chain value relay worked live: the Unichain executor reported its value ([tx](https://sepolia.uniscan.xyz/tx/0xe7243c45066fc54403426f2841a8a93cbfd3093ae5f797c1b8373c44a410b9f8)), Barq relayed it to Base, and the vault opened with 5,000 USDC counted across both chains ([tx](https://sepolia.basescan.org/tx/0x9e8f858104600bc45292a2c0490990d96c052274225361dae9ea986a33c8ec9f)).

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

6. **Pay depositors.** The vault on Base owns the capital on both chains. Its share price counts the Base executor directly (cash plus open positions marked at the pool's quotes). The Unichain side is reported by Barq itself: every time the Unichain executor's value changes, it emits a `Nav` event, Barq reacts, and a callback delivers that value to the vault on Base. No bridge, no oracle, and the share price always reflects both chains.

Latency is measured end to end. Each callback carries the origin quote's block timestamp, and each executor records the block timestamp of its fill.

## What's real and what's simulated

The two option pools are deployed by this project to simulate a fragmented market. There is no live NVDA options pool on either testnet. Their quotes are moved by a script (`crease.mjs`) standing in for real order flow. Everything Barq does on top is real: event subscriptions, cross-chain callbacks, fills, failures, unwinds and settlement.

Calls are cash-settled in USDC and fully collateralized: a writer locks `cap` (500 USDC) per unit.

## Contracts

| Contract | Chain | Role |
|---|---|---|
| `src/Barq.sol` | Reactive Lasna | Reactive brain: surface, rules, impact guard, state machine |
| `src/BarqExecutor.sol` | Base Sepolia, Unichain Sepolia | Executes legs from the callback proxy, reports outcomes, unwinds |
| `src/BarqVault.sol` | Base Sepolia | Deposits and withdrawals, bqUSDC shares, share price across both chains via Barq's NAV relay |
| `src/BarqPool.sol` | Base Sepolia, Unichain Sepolia | Minimal options AMM, 2 expiries x 4 strikes, price impact per trade |
| `src/mocks/MockUSDC.sol` | both | Test USDC |

Built on the Omni API: `SYSTEM.subscribe(...)`, `react(LogRecord) onlySystem`, `SYSTEM.requestCallbackV_1_0(...)`. The executors check both `msg.sender == callback proxy` and the injected reactive sender address.

### Live run #1 (engine only, before the vault)

The trades below are from the first deployment, which proved the engine on its own.

The first live deployment proved the engine end to end. The addresses and transactions below are from that run.

#### Deployed addresses

| Contract | Address |
|---|---|
| Barq (Reactive Lasna) | [`0x40645f650531065FCA654F471f75AE2A6e95C1D5`](https://lasna.reactscan.net/address/0x40645f650531065FCA654F471f75AE2A6e95C1D5) |
| BarqPool (Base Sepolia) | [`0xe644d39DF28a87e1f679EB3368dA149f27B35a7D`](https://sepolia.basescan.org/address/0xe644d39DF28a87e1f679EB3368dA149f27B35a7D) |
| BarqExecutor (Base Sepolia) | [`0xf15cF526D40cCA9e9b29d3b265d6E51B7F0cf890`](https://sepolia.basescan.org/address/0xf15cF526D40cCA9e9b29d3b265d6E51B7F0cf890) |
| BarqPool (Unichain Sepolia) | [`0xe644d39DF28a87e1f679EB3368dA149f27B35a7D`](https://sepolia.uniscan.xyz/address/0xe644d39DF28a87e1f679EB3368dA149f27B35a7D) |
| BarqExecutor (Unichain Sepolia) | [`0xf15cF526D40cCA9e9b29d3b265d6E51B7F0cf890`](https://sepolia.uniscan.xyz/address/0xf15cF526D40cCA9e9b29d3b265d6E51B7F0cf890) |

The pool and executor have the same address on both chains because they were deployed by the same wallet at the same nonces.

#### Full loop, live on testnet

One quote moved on Unichain (near 190 call, 4.00 to 6.00). Barq traded the crease three times, until price impact closed the gap below what was worth trading. Each arb's legs filled on both chains 0 to 2 seconds after the quote that triggered them.

| Arb | Crease | Origin quote | Barq on Lasna | Fill on Base | Fill on Unichain | Origin to fill |
|---|---|---|---|---|---|---|
| #1 | Same strike, edge 2.00 | [Unichain](https://sepolia.uniscan.xyz/tx/0x36f4ccf85ade66cd55feeaa574d383c87d4cbb2d68f2aee16dfd8bdce7948982) | [react](https://lasna.reactscan.net/tx/0x5bef776669048bf99014937093ad8b2285e7b302e70d490ac58558c191f6930d) | [buy](https://sepolia.basescan.org/tx/0xb74097da93a8f2975056df02b8080c15f95dc22559ee4d4c008fe0df5fd84004) | [sell](https://sepolia.uniscan.xyz/tx/0x3604614891a223d7574900122361050b8f619aa534c2daf44b543fcda5e9b959) | 0s / 2s |
| #2 | Same strike, edge 1.50 | [Unichain](https://sepolia.uniscan.xyz/tx/0x3604614891a223d7574900122361050b8f619aa534c2daf44b543fcda5e9b959) | [react](https://lasna.reactscan.net/tx/0xab69f99824567256392a9b86ad496f2592b76d92c9c972c4c3c06b8206ed43da) | [buy](https://sepolia.basescan.org/tx/0xbe1d168c542843921889eb0f0bfb6324e20f40e2fbf28993de5639414d15e536) | [sell](https://sepolia.uniscan.xyz/tx/0xfad04db4b73ae5e2cad4065e7eac16c9534d05ddc9131ff14e0e19bde273e7bf) | 1s / 2s |
| #3 | Same strike, edge 1.00 | [Unichain](https://sepolia.uniscan.xyz/tx/0xfad04db4b73ae5e2cad4065e7eac16c9534d05ddc9131ff14e0e19bde273e7bf) | [react](https://lasna.reactscan.net/tx/0x7c3380dc97f625c20009a638eeefab06d26f1663f7a2445d54d209cdc0277bf8) | [buy](https://sepolia.basescan.org/tx/0x167105a0a932792c59b8ef2632fe45a5735b4e8c2514d37a30b10e9114e5b754) | [sell](https://sepolia.uniscan.xyz/tx/0xbfb54eda3fd73b939188b0c3b3e8882038c3ebd8284d132d60773f1a11b03ffa) | 1s / 2s |

**Forced failure and unwind.** The Unichain executor was armed to fail its next batch, then the same crease was placed again. Base filled, Unichain reported the failure, and Barq reversed the Base leg on its own:

| Arb | Crease | Origin quote | Barq on Lasna | Base | Unichain | Recovery |
|---|---|---|---|---|---|---|
| #4 | Same strike, edge 2.00 | [Unichain](https://sepolia.uniscan.xyz/tx/0xbf88b7374036769d692be4467f9ad083f34cbd53881a1ce02a0a1523c77d131e) | [react](https://lasna.reactscan.net/tx/0x81b77bdc44152a3556ec1098db7cc2a48bc51f75814f0f3bba2ea02b1a875931) | [filled](https://sepolia.basescan.org/tx/0xd3fa2becefc5cd391f9fcadaefd1381606bef3f16645ba53545f19063a4b37c3) (1s) | [failed](https://sepolia.uniscan.xyz/tx/0x149dd3cbedac23566cad16e61d13192e916662e522a9d9da94dfca2f9357516b) (2s) | [Base leg unwound](https://sepolia.basescan.org/tx/0x1fca683c5351520b7e5f068c60909561932332babcbb41763d12ee2020e083cf) |

Arbs #2 and #3 were triggered by Barq's own previous fill: the fill moved the Unichain quote, Barq saw the surface was still creased, and traded again.

## Tests

```bash
forge test
```

**29 tests, 1,560 checked scenarios per run**, against a mocked Reactive system contract and callback proxies.

**15 unit tests** cover each crease type end to end, the widest-crease choice, profit locked at every settlement price, failure, timeout and slippage unwinds, a one-chain arb aborting cleanly, the no-ping-pong guard, and access control.

**8 vault tests** cover the Unichain value arriving on Base through Barq, opening the vault, deposits and withdrawals, depositors earning after Barq closes a crease, a late depositor buying in at the higher price without diluting earlier ones, withdrawals capped at Base liquidity, and only Barq being able to report the remote value.

**6 property tests**, each fuzzed across 256 random markets, creases, failures and settlement prices:

| Property | What it proves |
|---|---|
| Never loses at expiry | Any crease, any settlement price from 100 to 300: the executors never end with less USDC |
| Legs always match | After any sequence of creases, total longs equal total shorts |
| Never stuck | Any mix of fills, forced failures and lost callbacks: every arb reaches DONE, UNWOUND or ABORTED |
| Converges | For any price impact from 2% to 30%, Barq always stops, and leaves no tradable crease behind |
| Fair surface is quiet | Random surfaces that obey every no-arbitrage rule never trigger a trade |
| Unwind leaves nothing open | After any failed side, no position is left on either chain |

The suite was also run under four different fuzz seeds (about 6,200 scenarios) with no failures.

Fuzzing found one real behaviour worth knowing: a very large crease against a low-impact pool can take more than 100 one-unit arbs to close. Barq handles it correctly, but every arb costs REACT, so sizing each trade to the crease is the first thing a production version should add.

## Run it

Everything deploys from a phone with Node (Termux works).

```bash
cd deploy
npm install
cp .env.example .env      # add PRIVATE_KEY
node deploy.mjs           # 8 contracts across 3 chains, links everything, opens the vault
node openvault.mjs        # only if deploy.mjs could not open the vault yet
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

- Running costs on Lasna: every event Barq reacts to costs REACT. Live run #1 used a 10-block cron (about every 11 seconds) and burned roughly 2 REACT an hour before any trading, so the current version uses a 100-block cron (about every 110 seconds); the deadline check also runs on every event. A reactive contract that runs out stops receiving events until it is refilled (`node topup.mjs`).
- The vault marks open positions at the pools' current quotes. On a real market that mark should come from a manipulation-resistant source (a TWAP or the executor's entry prices) before real money goes in.
- Withdrawals are paid from Base liquidity. Capital working on Unichain counts in the share price but isn't instantly withdrawable on Base.

- Pools are simulated venues; a production version would plug into real options AMMs on each chain.
- Strikes must be equally spaced for the butterfly rule as written.
- Trades one unit per arb; large creases close over many arbs (see Tests).
- One active arb at a time, by design: it keeps inventory and failure handling simple and correct.
- The calendar rule assumes no dividends, which holds for tokenized stocks that don't pass dividends through.
