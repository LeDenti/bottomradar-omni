# Dépôt DoraHacks : Reactive Omni Buildathon (brouillon)

> **Pour Julien.** Le dépôt se fait sur dorahacks.io/hackathon/reactive-omni-buildathon, avec ton compte
> DoraHacks. Date limite : **5/12 à 21:00 (Paris)** = 20:00 UTC. Piste : **Set It and Forget It**.
> Ce texte ne contient AUCUN de tes réglages : seulement les valeurs d'exemple de la démo.
> Les TODO se remplissent après la course sur testnet (26/11), la vidéo et la publication du dépôt GitHub
> (avec ton accord).

---

**BUIDL name:** BottomRadar Omni

**One-liner (vision):**
A trading bot's buy-the-bottom rule, moved into a reactive contract: candles and RSI computed on Reactive Omni, a ladder that buys as the market falls, re-engages on crashes and only ever sells above cost. No bot, no server, no key online.

**Track:** Set It and Forget It

**Description:**

I run small trading bots (BottomRadar) on a VPS. Their logic has a simple shape: a ladder of buys on the RSI as the market falls, extra buys when price keeps falling under the last fill, and an exit that only sells at a gain. BottomRadar Omni moves that shape of rule out of my server and into a reactive contract. Every number is a deployment parameter; the demo uses example values, and my bots' own settings stay private.

- **LadderBrain** (reactive contract, Lasna) subscribes to a Uniswap V2 pair's `Sync` events on Base Sepolia, builds candles from Reactive's ~1 s clock, computes a Wilder RSI(14) in integer math, and decides.
- **LadderVault** (callback contract, Base Sepolia) receives `buy` / `sell` callbacks, re-checks every order (nonce, caps, balance, price drift) and trades through the real Uniswap V2 router. Its promise is enforced on-chain and fuzzed: a sale never returns less than cost + the minimum gain.
- The vault's `Bought` / `Sold` / `Skipped` events flow back to the brain, which mirrors real fills. One order in flight, lost callbacks retried with the same nonce, executed at most once.
- An off-chain twin (`tools/reference.py`) replays every price the brain saw and checks every candle, RSI value and decision against the chain: 51/51 candles and 6/6 decisions identical.

Example values of the demo: levels RSI 30 / 20 / 12 with sizes x1 / x2 / x4 of 10 tUSD; re-engage x3 at 8 % under the last fill, at most 3 times; exit at RSI 68, only at +2 % or more.

Why it is a tool I keep running: it keeps working when my VPS, my laptop and I are asleep.

**Deployed contracts (testnet):**
- LadderBrain (Reactive Lasna, 5318007): 0xCD59D0Ed48421C2Cb27bA44270497278E67AaB23
- LadderVault (Base Sepolia, 84532): 0xb4cB6ACcf9C8d1A7208347b63D11817594e87C99
- Uniswap V2 pair tWETH/tUSD (Base Sepolia): 0xf936dFb4ffd2E4F9e6D999fF2cB5CF8d52023DcC

**Full loops (origin event → reactive transaction → callback), recorded 26 Nov 2026:**
- BUY #1 reason 0x01 10 tUSD → Bought: origin `0x928beddfda6672a8244667cd1ffa8db8d8e41ce28162fbc8cd3604a3bba044d7` → react `0xd7c959fa9e873371b2625996bb57276e55b16e8569c576ee1c06ba67bc5231ef` → callback `0xf0bf9c875cb7fe492ffde8da67592e29c8f9396501363705bc154d45a65395da` (1.42 s wall clock, 1 s by block timestamps)
- BUY #2 reason 0x02 20 tUSD → Bought: origin `0x18370fbca2ee0a8fde4b0b1837f16ad7b70d7ab53fb7bf230da5b6406f2748ce` → react `0xb81342f583c82338a855ecc1d7656f00e20bc25472e9d80044edeed200083d15` → callback `0xdc4468fbd038c6018a059545e8a800e839183b69935f4d61689e9a9489577e20` (1.67 s wall clock, 2 s by block timestamps)
- BUY #3 reason 0x04 40 tUSD → Bought: origin `0x6c11bb264d581f4742f706a588c1e90c56f940923aef35ae14fcc6609187a30e` → react `0x40ef7ee384e7fd04aef9ab4c95742a69c112e124ce578d99ebc9570a985b656a` → callback `0xc90a39e50c52018f7635d24831b25764b3fa7bb94df11791c9c668c6654997db` (1.26 s wall clock, 0 s by block timestamps)
- BUY #4 reason 0x80 30 tUSD → Bought: origin `0xc64cd18f2e06e6f50e5a4fbe1821918a37e079677f18f3a60a995d137ee8e672` → react `0x5fd86f9e0af9f8b737a6ecadcfbe5476afe70072a45b7e44e9e9c055adafaaee` → callback `0xbd6d54acde2838833a8b167486c08169f327d2a55e911e6827f573cf64b25bb3` (2.48 s wall clock, 2 s by block timestamps)
- BUY #5 reason 0x80 30 tUSD → Bought: origin `0x38ac15b4c1430dd58645508b446dcc55ef248a2a039b9eb9da9281cee06d02d4` → react `0x0549a1febaa1fb1b49c3bcc47f1d280b86bb6ef2bf9e62fed948919d47b1d70e` → callback `0x9209a78d7104c11bbe2c2980f61cc7bea43ed99fc5e5c30ba73bedbf5567d86f` (1.83 s wall clock, 2 s by block timestamps)
- SELL #6 reason 0x00 0 tUSD → Sold: origin `0xe49f33ec26f065b62204530d6b62a97659a42abd648ae91159e855a6261ff57f` → react `0x89a9154d56b13d839d6bbe4bcc40819ed8208cdfb1ced65ff691169dabe0d2c6` → callback `0x27fef18200a67c3a6744109740d9b9909e56c6acfb0b13de59059dc8d0d52af9` (7.60 s wall clock, 1 s by block timestamps)

**Latency (measured, wall clock):** origin swap mined → react seen on Lasna: median 1.72 s (58 events); origin swap → callback trade seen on Base Sepolia: median 1.75 s (6 loops, max 7.60 s). The sale returned +34.63 tUSD on 130 invested.

**Links:**
- GitHub (public, MIT): TODO github.com/LeDenti/bottomradar-omni
- Demo video (< 3 min): TODO

**Prior work:** the idea comes from my existing off-chain bots (not included, settings not published). Every line of code in the repository was written during the buildathon.
