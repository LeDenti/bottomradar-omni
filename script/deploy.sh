#!/usr/bin/env bash
# Deploys the whole loop on testnets: Base Sepolia (pool + vault) and Reactive Lasna (brain).
# The deployer key is read from a file outside the repository and never printed.
#   KEY_FILE   default ~/.reactive-omni-secrets/testnet.key
#   CANDLE     candle length in seconds (default 30 for a watchable demo)
set -euo pipefail
cd "$(dirname "$0")/.."

FORGE=${FORGE:-/opt/homebrew/bin/forge}
KEY_FILE=${KEY_FILE:-$HOME/.reactive-omni-secrets/testnet.key}
PK=$(cat "$KEY_FILE")
ME=$(cast wallet address --private-key "$PK")
BASE_RPC=${BASE_RPC:-https://sepolia.base.org}
LASNA_RPC=${LASNA_RPC:-https://lasna-rpc.rnk.dev/}
BASE_CHAIN=84532
PROXY=0x476F44b11F5C942c58f4c8E3d0300E5710743585   # Reactive callback proxy, Base Sepolia
ROUTER=0x1689E7B1F10000AE47eBfE339a4f69dECd19F602  # Uniswap V2 Router02, Base Sepolia
FACTORY=0x7Ae58f10f7849cA6F5fB71b7f45CB416c9204b1e # Uniswap V2 Factory, Base Sepolia
CANDLE=${CANDLE:-30}
UNIT=10000000000000000000            # 10 tUSD = ladder size x1
OUT=${OUT:-deployments/base-sepolia.env}
mkdir -p deployments

create() { # rpc, contract, value, args...
  local rpc=$1 contract=$2 value=$3; shift 3
  "$FORGE" create --broadcast --json --rpc-url "$rpc" --private-key "$PK" --value "$value" "$contract" \
    ${1:+--constructor-args "$@"} | python3 -I -c 'import json,sys; d=json.load(sys.stdin); print(d["deployedTo"], d["transactionHash"])'
}
send() { cast send --json --rpc-url "$1" --private-key "$PK" "${@:2}" | python3 -I -c 'import json,sys; print(json.load(sys.stdin)["transactionHash"])'; }

echo "deployer $ME"
echo "Base Sepolia $(cast balance --ether "$ME" --rpc-url "$BASE_RPC") ETH, Lasna $(cast balance --ether "$ME" --rpc-url "$LASNA_RPC") lREACT"

read -r WETH WETH_TX < <(create "$BASE_RPC" src/TestToken.sol:TestToken 0 "Test Wrapped Ether" tWETH)
read -r USD USD_TX < <(create "$BASE_RPC" src/TestToken.sol:TestToken 0 "Test Dollar" tUSD)
echo "tWETH $WETH  tUSD $USD"

send "$BASE_RPC" "$FACTORY" "createPair(address,address)" "$WETH" "$USD" >/dev/null
PAIR=$(cast call "$FACTORY" "getPair(address,address)(address)" "$WETH" "$USD" --rpc-url "$BASE_RPC")
T0=$(cast call "$PAIR" "token0()(address)" --rpc-url "$BASE_RPC")
if [ "$(echo "$T0" | tr A-F a-f)" = "$(echo "$WETH" | tr A-F a-f)" ]; then BASE_IS_T0=true; else BASE_IS_T0=false; fi
echo "pair $PAIR (tWETH is token0: $BASE_IS_T0)"

# Pool at 3,000 tUSD per tWETH; the deployer also keeps a trading float.
send "$BASE_RPC" "$WETH" "mint(address,uint256)" "$ME" 1100000000000000000000 >/dev/null
send "$BASE_RPC" "$USD" "mint(address,uint256)" "$ME" 3300000000000000000000000 >/dev/null
send "$BASE_RPC" "$WETH" "approve(address,uint256)" "$ROUTER" "$(cast max-uint)" >/dev/null
send "$BASE_RPC" "$USD" "approve(address,uint256)" "$ROUTER" "$(cast max-uint)" >/dev/null
LIQ_TX=$(send "$BASE_RPC" "$ROUTER" "addLiquidity(address,address,uint256,uint256,uint256,uint256,address,uint256)" \
  "$WETH" "$USD" 100000000000000000000 300000000000000000000000 0 0 "$ME" 99999999999)
echo "liquidity $LIQ_TX"

# Brain on Lasna: (origin chain, pair, baseIsToken0, candle, unit, Rule(period, exitRsi, minGain, drop, max, mult), levels, sizes)
# Example parameters for the demo, not the settings of my bots.
read -r BRAIN BRAIN_TX < <(create "$LASNA_RPC" src/LadderBrain.sol:LadderBrain "${BRAIN_VALUE:-1ether}" \
  "$BASE_CHAIN" "$PAIR" "$BASE_IS_T0" "$CANDLE" "$UNIT" "(14,6800,200,800,3,3)" "[3000,2000,1200]" "[1,2,4]")
echo "brain $BRAIN"

# Vault on Base Sepolia: caps 1,000 tUSD per buy, 2,000 per position, 1 % slippage, +2 % minimum gain.
read -r VAULT VAULT_TX < <(create "$BASE_RPC" src/LadderVault.sol:LadderVault "${VAULT_VALUE:-0.002ether}" \
  "$PROXY" "$BRAIN" "$ME" "$ROUTER" "$PAIR" "$WETH" "$USD" 200 1000000000000000000000 2000000000000000000000 100)
echo "vault $VAULT"
send "$BASE_RPC" "$USD" "mint(address,uint256)" "$VAULT" 1000000000000000000000 >/dev/null

SETVAULT_TX=$(send "$LASNA_RPC" "$BRAIN" "setVault(address)" "$VAULT")
echo "setVault $SETVAULT_TX"

cat > "$OUT" <<EOF
DEPLOYER=$ME
WETH=$WETH
USD=$USD
PAIR=$PAIR
BASE_IS_T0=$BASE_IS_T0
BRAIN=$BRAIN
VAULT=$VAULT
CANDLE=$CANDLE
BRAIN_TX=$BRAIN_TX
VAULT_TX=$VAULT_TX
LIQ_TX=$LIQ_TX
SETVAULT_TX=$SETVAULT_TX
EOF
echo "written $OUT"
