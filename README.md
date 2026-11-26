# BottomRadar Omni — a trading bot's rule, without the bot

**Track: Set It and Forget It.** · **Demo video (2:18): https://youtu.be/hh8NNqeRxO0**

A reactive contract on Reactive Omni that runs a
buy-the-bottom ladder on a Uniswap V2 pool on Base Sepolia. No server, no keeper, no key
online. It builds candles and an RSI on-chain, ladders in as the market falls, re-engages
on crashes, and sells only above cost.

> I run a family of small trading bots (BottomRadar) on a VPS. Their entry logic is a
> ladder on the RSI with a re-engagement rule, and their exit only sells at a gain. This
> project moves that *shape* of rule out of my VPS and into a reactive contract, so it
> keeps working when my server, my laptop and I are all asleep. Every number is a
> deployment parameter: the demo below uses **example values**; my bots' own settings
> stay private.

## The rule, as parameters

| step | condition | size |
|---|---|---|
| ladder | RSI(14) closes at or under each level (up to six levels, each fires once per position) | one size per level |
| re-engagement | price a set % under the last fill, capped per position | a set size |
| exit | RSI(14) closes at or over the exit level *and* the sale clears cost + a minimum gain | everything |

**Example values used in this repository and the demo:** levels RSI 30 / 20 / 12 with sizes
x1 / x2 / x4 of 10 tUSD; re-engage x3 when price is 8 % under the last fill, at most 3 times;
exit at RSI 68, only at +2 % or more.

## How it works

```
 Base Sepolia (84532)                    Reactive Lasna (5318007)
 ┌──────────────────────────┐   Sync    ┌──────────────────────────────────────┐
 │ Uniswap V2 pair          │ ───────▶  │ LadderBrain (reactive contract)      │
 │ tWETH / tUSD             │           │  • candles from Sync events          │
 └──────────────────────────┘           │  • Wilder RSI(14), integer math      │
              ▲                         │  • ladder, re-engagement, exit       │
              │ swap                    │  • one order in flight, retries      │
 ┌──────────────────────────┐ callback  │    with the same nonce               │
 │ LadderVault (callback)   │ ◀──────── │                                      │
 │  • re-checks every order │           │                                      │
 │  • never sells under     │  Bought / │                                      │
 │    cost + min gain       │ ────────▶ │  mirrors real fills, not its hopes   │
 │  • caps, pause, nonces   │  Sold /   └──────────────────────────────────────┘
 └──────────────────────────┘  Skipped
```

1. Every swap on the pair emits `Sync`. The brain subscribes to it and turns reserves into a price.
2. The brain closes candles from Reactive Network's block time (empty candles are filled flat),
   updates a Wilder RSI(14) in integer arithmetic, and applies the rule.
3. A decision becomes a callback to the vault: `buy(nonce, quoteIn, triggerPrice, reason)` or `sell(nonce, triggerPrice)`.
4. The vault re-checks everything on the destination chain before trading through the real
   Uniswap V2 router: the nonce, its caps, its balance, that the price did not run away, and,
   for a sale, that the proceeds clear cost + the minimum gain **after** fees and price impact.
5. The vault's `Bought` / `Sold` / `Skipped` events flow back to the brain, which updates its
   position from the real fill. The loop closes on facts.

### What makes it more than a stop-loss

- **State lives in the reactive contract.** Candles, RSI, ladder levels, re-engagement count,
  position mirror: the brain is the bot. The vault is only the hands.
- **Two-way loop.** The brain listens to its own vault, so it never stacks orders and never
  trades on a fill that did not happen.
- **The guarantee is enforced where the money is.** Even a buggy brain cannot make the vault
  sell under cost + the minimum gain: the swap's minimum output is set to that floor (fuzzed, see tests).
- **Lost callbacks are safe.** One order in flight; if no answer arrives within 90 s, the brain
  re-sends the **same nonce**. The vault executes a nonce at most once.
- **An off-chain twin.** `tools/reference.py` is the same rule in Python with the same integer
  math. After a run, `tools/loop.py report` replays every price the brain saw and compares
  every candle close, RSI value and decision with the chain.

## Measured on testnet

<!-- RESULTS -->
Run of 26 November 2026, with the **example parameters** (`runs/testnet-2/`: every log of both chains, the swaps sent, `report.md`).

| contract | chain | address |
|---|---|---|
| LadderBrain (reactive) | Reactive Lasna 5318007 | [`0xCD59D0Ed48421C2Cb27bA44270497278E67AaB23`](https://lasna.reactscan.net/address/0xCD59D0Ed48421C2Cb27bA44270497278E67AaB23) |
| LadderVault (callback) | Base Sepolia 84532 | [`0xb4cB6ACcf9C8d1A7208347b63D11817594e87C99`](https://sepolia.basescan.org/address/0xb4cB6ACcf9C8d1A7208347b63D11817594e87C99) |
| Uniswap V2 pair tWETH/tUSD | Base Sepolia 84532 | [`0xf936dFb4ffd2E4F9e6D999fF2cB5CF8d52023DcC`](https://sepolia.basescan.org/address/0xf936dFb4ffd2E4F9e6D999fF2cB5CF8d52023DcC) |
| tWETH / tUSD (test tokens) | Base Sepolia 84532 | `0xCD59D0Ed48421C2Cb27bA44270497278E67AaB23` / `0xEce0dECdf4748B608AFd5b1E4bBc24E056171f1A` |

(The brain and tWETH share an address by coincidence: both were the deployer's first contract on their chain.)

**What happened:** 52 candles of 20 s; a quiet market, a slow bleed, two crashes, a rally. The brain made
**6 decisions, all executed**: the ladder at x1, x2, x4, two re-engagements of x3, then **one sale at
RSI ≥ 68 for +34.63 tUSD on 130 tUSD invested**. Vault after the run: 0 tWETH held.

| leg (wall clock) | n | median | p90 | max |
|---|---|---|---|---|
| origin swap mined → `react()` seen on Lasna | 58 | 1.72 s | 2.29 s | 11.65 s |
| origin swap mined → callback trade seen on Base Sepolia | 6 | **1.75 s** | 2.48 s | 7.60 s |

**Reference replay:** 51 candle closes on-chain vs 51 in the model, 6 decisions vs 6, **0 mismatches (identical)**.

**Cost:** about 0.018 lREACT per reactive transaction (100 gwei, ~180k gas with the surcharge): 1.18 lREACT
for the whole run.

Full loops (origin event → reactive transaction → callback), all hashes:

- BUY #1 reason 0x01 10 tUSD → Bought: origin `0x928beddfda6672a8244667cd1ffa8db8d8e41ce28162fbc8cd3604a3bba044d7` → react `0xd7c959fa9e873371b2625996bb57276e55b16e8569c576ee1c06ba67bc5231ef` → callback `0xf0bf9c875cb7fe492ffde8da67592e29c8f9396501363705bc154d45a65395da` (1.42 s wall clock, 1 s by block timestamps)
- BUY #2 reason 0x02 20 tUSD → Bought: origin `0x18370fbca2ee0a8fde4b0b1837f16ad7b70d7ab53fb7bf230da5b6406f2748ce` → react `0xb81342f583c82338a855ecc1d7656f00e20bc25472e9d80044edeed200083d15` → callback `0xdc4468fbd038c6018a059545e8a800e839183b69935f4d61689e9a9489577e20` (1.67 s wall clock, 2 s by block timestamps)
- BUY #3 reason 0x04 40 tUSD → Bought: origin `0x6c11bb264d581f4742f706a588c1e90c56f940923aef35ae14fcc6609187a30e` → react `0x40ef7ee384e7fd04aef9ab4c95742a69c112e124ce578d99ebc9570a985b656a` → callback `0xc90a39e50c52018f7635d24831b25764b3fa7bb94df11791c9c668c6654997db` (1.26 s wall clock, 0 s by block timestamps)
- BUY #4 reason 0x80 30 tUSD → Bought: origin `0xc64cd18f2e06e6f50e5a4fbe1821918a37e079677f18f3a60a995d137ee8e672` → react `0x5fd86f9e0af9f8b737a6ecadcfbe5476afe70072a45b7e44e9e9c055adafaaee` → callback `0xbd6d54acde2838833a8b167486c08169f327d2a55e911e6827f573cf64b25bb3` (2.48 s wall clock, 2 s by block timestamps)
- BUY #5 reason 0x80 30 tUSD → Bought: origin `0x38ac15b4c1430dd58645508b446dcc55ef248a2a039b9eb9da9281cee06d02d4` → react `0x0549a1febaa1fb1b49c3bcc47f1d280b86bb6ef2bf9e62fed948919d47b1d70e` → callback `0x9209a78d7104c11bbe2c2980f61cc7bea43ed99fc5e5c30ba73bedbf5567d86f` (1.83 s wall clock, 2 s by block timestamps)
- SELL #6 reason 0x00 0 tUSD → Sold: origin `0xe49f33ec26f065b62204530d6b62a97659a42abd648ae91159e855a6261ff57f` → react `0x89a9154d56b13d839d6bbe4bcc40819ed8208cdfb1ced65ff691169dabe0d2c6` → callback `0x27fef18200a67c3a6744109740d9b9909e56c6acfb0b13de59059dc8d0d52af9` (7.60 s wall clock, 1 s by block timestamps)
<!-- /RESULTS -->

## Repository

| path | what |
|---|---|
| `src/LadderBrain.sol` | reactive contract (Lasna): candles, RSI, rule, orders, retries |
| `src/LadderVault.sol` | callback contract (Base Sepolia): checks, swaps, the minimum-gain floor |
| `src/TestToken.sol` | the two test tokens (tWETH, tUSD) |
| `test/Loop.t.sol` | full loop on a fork of Base Sepolia against the real Uniswap V2, Reactive mocked |
| `tools/reference.py` | the off-chain twin and the demo scenario |
| `tools/loop.py` | `drive` the demo market, `watch` both chains, `report` latency + replay, `relay` (local rehearsal) |
| `script/deploy.sh` | deploys everything on Base Sepolia and Lasna |

## Run it

```bash
git clone --recursive <this repo>
forge test        # 7 tests, including a fuzz of the minimum-gain promise (needs network for the fork)

# local rehearsal: two anvil nodes, the relay plays Reactive Network
anvil --fork-url https://sepolia.base.org --port 8545 &
anvil --chain-id 5318007 --port 8546 &
#   (put test/Mocks.sol:MockSystem's runtime code at 0x8888…8888 on 8546 with anvil_setCode,
#    fund the deployer with anvil_setBalance on both, then)
BASE_RPC=http://127.0.0.1:8545 LASNA_RPC=http://127.0.0.1:8546 OUT=deployments/dryrun-anvil.env CANDLE=5 bash script/deploy.sh
export BASE_RPC=http://127.0.0.1:8545 LASNA_RPC=http://127.0.0.1:8546 DEPLOYMENTS=deployments/dryrun-anvil.env CANDLE=5
python3 tools/loop.py relay & python3 tools/loop.py watch & python3 tools/loop.py drive
python3 tools/loop.py report

# testnet
bash script/deploy.sh          # Base Sepolia + Lasna, key from ~/.reactive-omni-secrets/testnet.key
python3 tools/loop.py watch &  # record both chains
python3 tools/loop.py drive    # play the demo market
python3 tools/loop.py report   # runs/latest/report.md
```

Network facts used: Lasna RPC `https://lasna-rpc.rnk.dev/`, system contract `0x8888…8888`;
Base Sepolia callback proxy `0x476F44b11F5C942c58f4c8E3d0300E5710743585`; Uniswap V2 on
Base Sepolia: factory `0x7Ae58f10f7849cA6F5fB71b7f45CB416c9204b1e`, router
`0x1689E7B1F10000AE47eBfE339a4f69dECd19F602`.

## Limits, honestly

- Testnet tokens and a pool I created; the demo market is scripted so a three-minute video can
  show every branch of the rule, and the parameters are examples.
- Candles are timed by Reactive Network's clock when the `Sync` arrives, not by the origin
  block. With ~1 s blocks the difference is a second; the replay uses the same clock.
- One pair and one position per brain/vault, as in my bots (one ladder per token).
- A level that fires while the vault cannot buy (caps, funds) is consumed for that position.

## Built during the buildathon

All code in this repository was written for the Reactive Omni Buildathon (November 2026).
The idea comes from my existing off-chain bots (prior work, not included, settings not
published). Dependencies (git submodules): `reactive-lib-omni`, `forge-std`; the deployed
Uniswap V2 contracts.

Author: matter-x- (GitHub LeDenti). License: MIT.
