# BottomRadar Omni — a trading bot's rule, without the bot

**Track: Set It and Forget It.** A reactive contract on Reactive Omni that runs a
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
_Filled in after the on-chain run: contract addresses, transaction hashes for each full loop
(origin swap → reactive transaction → callback), latency per leg, and the reference replay result._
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
