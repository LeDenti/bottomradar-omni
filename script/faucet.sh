#!/usr/bin/env bash
# Turns testnet ETH into testnet lREACT through Reactive's official faucet contracts
# (1 ETH -> 100 lREACT, never more than 5 ETH per transaction).
#   bash script/faucet.sh sepolia 0.04     # from Ethereum Sepolia
#   bash script/faucet.sh base 0.005       # from Base Sepolia
set -euo pipefail
KEY_FILE=${KEY_FILE:-$HOME/.reactive-omni-secrets/testnet.key}
PK=$(cat "$KEY_FILE"); ME=$(cast wallet address --private-key "$PK")
case "$1" in
  sepolia) RPC=https://ethereum-sepolia-rpc.publicnode.com; FAUCET=0x9b9BB25f1A81078C544C829c5EB7822d747Cf434 ;;
  base)    RPC=https://sepolia.base.org;                    FAUCET=0x2afaFD298b23b62760711756088F75B7409f5967 ;;
  *) echo "usage: faucet.sh sepolia|base <eth>"; exit 1 ;;
esac
cast send --rpc-url "$RPC" --private-key "$PK" "$FAUCET" "request(address)" "$ME" --value "$2ether" | grep -E "^(status|transactionHash)"
for i in $(seq 1 30); do sleep 5; B=$(cast balance --ether "$ME" --rpc-url https://lasna-rpc.rnk.dev/); echo "Lasna: $B lREACT"; [ "$B" != "0.000000000000000000" ] && break; done
