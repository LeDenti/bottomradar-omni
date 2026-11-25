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
- An off-chain twin (`tools/reference.py`) replays every price the brain saw and checks every candle, RSI value and decision against the chain: TODO result.

Example values of the demo: levels RSI 30 / 20 / 12 with sizes x1 / x2 / x4 of 10 tUSD; re-engage x3 at 8 % under the last fill, at most 3 times; exit at RSI 68, only at +2 % or more.

Why it is a tool I keep running: it keeps working when my VPS, my laptop and I are asleep.

**Deployed contracts (testnet):** TODO
- LadderBrain (Reactive Lasna, 5318007):
- LadderVault (Base Sepolia, 84532):
- Uniswap V2 pair tWETH/tUSD (Base Sepolia):

**Full loops (origin event → reactive transaction → callback):** TODO, from `runs/<run>/report.md`

**Latency (measured, wall clock):** TODO

**Links:**
- GitHub (public, MIT): TODO github.com/LeDenti/bottomradar-omni
- Demo video (< 3 min): TODO

**Prior work:** the idea comes from my existing off-chain bots (not included, settings not published). Every line of code in the repository was written during the buildathon.
