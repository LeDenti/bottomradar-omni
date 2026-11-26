# Loop measurements (2026-11-26 11:29)

Pair `0xf936dFb4ffd2E4F9e6D999fF2cB5CF8d52023DcC`, vault `0xb4cB6ACcf9C8d1A7208347b63D11817594e87C99` on Base Sepolia; brain `0xCD59D0Ed48421C2Cb27bA44270497278E67AaB23` on Reactive Lasna.

| leg | n | median | p90 | max |
|---|---|---|---|---|
| origin swap mined -> react() seen on Lasna (wall clock) | 58 | 1.72 s | 2.29 s | 11.65 s |
| origin swap mined -> vault callback seen on Base Sepolia (wall clock) | 6 | 1.75 s | 2.48 s | 7.60 s |

Full loops (origin event -> Reactive decision -> callback):

- BUY #1 reason 0x01 10 tUSD -> Bought: origin `0x928beddfda6672a8244667cd1ffa8db8d8e41ce28162fbc8cd3604a3bba044d7` -> react `0xd7c959fa9e873371b2625996bb57276e55b16e8569c576ee1c06ba67bc5231ef` -> callback `0xf0bf9c875cb7fe492ffde8da67592e29c8f9396501363705bc154d45a65395da` (1.42 s wall clock, 1 s by block timestamps)
- BUY #2 reason 0x02 20 tUSD -> Bought: origin `0x18370fbca2ee0a8fde4b0b1837f16ad7b70d7ab53fb7bf230da5b6406f2748ce` -> react `0xb81342f583c82338a855ecc1d7656f00e20bc25472e9d80044edeed200083d15` -> callback `0xdc4468fbd038c6018a059545e8a800e839183b69935f4d61689e9a9489577e20` (1.67 s wall clock, 2 s by block timestamps)
- BUY #3 reason 0x04 40 tUSD -> Bought: origin `0x6c11bb264d581f4742f706a588c1e90c56f940923aef35ae14fcc6609187a30e` -> react `0x40ef7ee384e7fd04aef9ab4c95742a69c112e124ce578d99ebc9570a985b656a` -> callback `0xc90a39e50c52018f7635d24831b25764b3fa7bb94df11791c9c668c6654997db` (1.26 s wall clock, 0 s by block timestamps)
- BUY #4 reason 0x80 30 tUSD -> Bought: origin `0xc64cd18f2e06e6f50e5a4fbe1821918a37e079677f18f3a60a995d137ee8e672` -> react `0x5fd86f9e0af9f8b737a6ecadcfbe5476afe70072a45b7e44e9e9c055adafaaee` -> callback `0xbd6d54acde2838833a8b167486c08169f327d2a55e911e6827f573cf64b25bb3` (2.48 s wall clock, 2 s by block timestamps)
- BUY #5 reason 0x80 30 tUSD -> Bought: origin `0x38ac15b4c1430dd58645508b446dcc55ef248a2a039b9eb9da9281cee06d02d4` -> react `0x0549a1febaa1fb1b49c3bcc47f1d280b86bb6ef2bf9e62fed948919d47b1d70e` -> callback `0x9209a78d7104c11bbe2c2980f61cc7bea43ed99fc5e5c30ba73bedbf5567d86f` (1.83 s wall clock, 2 s by block timestamps)
- SELL #6 reason 0x00 0 tUSD -> Sold: origin `0xe49f33ec26f065b62204530d6b62a97659a42abd648ae91159e855a6261ff57f` -> react `0x89a9154d56b13d839d6bbe4bcc40819ed8208cdfb1ced65ff691169dabe0d2c6` -> callback `0x27fef18200a67c3a6744109740d9b9909e56c6acfb0b13de59059dc8d0d52af9` (7.60 s wall clock, 1 s by block timestamps)

Reference replay: 51 candle closes on-chain vs 51 in the model, 6 decisions vs 6; mismatched candles 0, decisions 0 -> IDENTICAL
