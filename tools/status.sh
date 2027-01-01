#!/usr/bin/env bash
# Read-only status of an Offboard setup: sends nothing, needs no key.
#   tools/status.sh REACTIVE_ADDRESS
# RPCs: REACTIVE_RPC, and RPC_<chain id> for the others. LOOKBACK (default 45000 blocks, about 12 hours on Unichain)
# is how far back to search for the last outcome event, in steps of 9000 blocks: the RPC must allow that range.
# A read that fails stops the script with an error, so what it does print was really read.
set -euo pipefail
export RUST_LOG=off # cast can write a log line to stdout beside its answer
shopt -s inherit_errexit # a failed read inside $(...) must stop the script too

RX=${1:?usage: tools/status.sh REACTIVE_ADDRESS}
REACTIVE_RPC=${REACTIVE_RPC:-https://mainnet-rpc.rnk.dev/}
RPC_8453=${RPC_8453:-https://mainnet.base.org}
RPC_130=${RPC_130:-https://unichain.gateway.tenderly.co} # publicnode refuses logs older than about 10000 blocks
LOOKBACK=${LOOKBACK:-45000}

rpc() { local v=RPC_$1; echo "${!v:?set RPC_$1 for chain $1}"; }

last_event() { # <module> <rpc>: newest outcome event, or "none"
  local mod=$1 url=$2 hi lo end logs topic name sig line
  hi=$(cast block-number --rpc-url "$url")
  end=$((hi > LOOKBACK ? hi - LOOKBACK : 0))
  while :; do
    lo=$((hi - 8999 > end ? hi - 8999 : end))
    logs=$(cast logs --rpc-url "$url" --from-block "$lo" --to-block "$hi" --address "$mod" --json)
    # Outcome events are the ones that index the event id; FloorSet does not.
    line=$(jq -r '[.[] | select(.topics | length == 3)] | last // empty
      | [.topics[0], .topics[2], .data, .transactionHash] | @tsv' <<<"$logs")
    if [[ -n $line ]]; then break; fi
    if ((lo <= end)); then echo "none in the last $LOOKBACK blocks"; return; fi
    hi=$((lo - 1))
  done
  read -r topic signer data tx <<<"$line"
  name="unknown event $topic"
  for sig in "Removed(bytes32,address,uint256,uint256)" "AlreadyGone(bytes32,address)" \
    "BlockedByFloor(bytes32,address,uint256,uint256)" "SafeRefused(bytes32,address)" "Replayed(bytes32,address)"; do
    if [[ $(cast keccak "$sig") == "$topic" ]]; then name=${sig%%(*}; fi
  done
  echo "$name 0x${signer:26} (tx $tx)"
}

safe_info() { # <safe> <rpc>
  local owners threshold
  owners=$(cast call "$1" "getOwners()(address[])" --rpc-url "$2")
  threshold=$(cast call "$1" "getThreshold()(uint256)" --rpc-url "$2")
  echo "  owners:    $owners"
  echo "  threshold: $threshold"
}

fees() { # <contract> <rpc>: a contract in debt gets no more events or callbacks
  local sp debt deposit balance
  sp=$(cast call "$1" "_SERVICE_PROVIDER()(address)" --rpc-url "$2")
  debt=$(cast call "$sp" "debt(address)(uint256)" "$1" --rpc-url "$2" | cut -d' ' -f1)
  deposit=$(cast call "$sp" "reserves(address)(uint256)" "$1" --rpc-url "$2" | cut -d' ' -f1)
  balance=$(cast balance "$1" --rpc-url "$2")
  echo "debt=$debt deposit=$deposit balance=$balance wei$([[ $debt == 0 ]] || echo "  <-- IN DEBT: removals are being missed")"
}

HOME_ID=$(cast call "$RX" "HOME_CHAIN_ID()(uint256)" --rpc-url "$REACTIVE_RPC" | cut -d' ' -f1)
HOME_SAFE=$(cast call "$RX" "HOME_SAFE()(address)" --rpc-url "$REACTIVE_RPC")
echo "home Safe $HOME_SAFE on chain $HOME_ID"
HOME_RPC=$(rpc "$HOME_ID")
safe_info "$HOME_SAFE" "$HOME_RPC"
echo "reactive contract $RX"
got=$(fees "$RX" "$REACTIVE_RPC")
echo "  fees:      $got"

got=$(cast call "$RX" "destinations()((uint256,address)[])" --rpc-url "$REACTIVE_RPC")
DEST=$(grep -oE '[0-9]+[^,(]*, 0x[0-9a-fA-F]{40}' <<<"$got" | sed -E 's/^([0-9]+)[^,]*, /\1 /' || true)
if [[ -z $DEST ]]; then echo "no destinations configured"; exit 0; fi

while read -r id mod; do
  url=$(rpc "$id")
  safe=$(cast call "$mod" "SAFE()(address)" --rpc-url "$url")
  echo "destination Safe $safe on chain $id"
  safe_info "$safe" "$url"
  got=$(cast call "$safe" "isModuleEnabled(address)(bool)" "$mod" --rpc-url "$url")
  echo "  module:    $mod enabled=$got"
  got=$(cast call "$mod" "floor()(uint256)" --rpc-url "$url")
  echo "  floor:     $got"
  got=$(fees "$mod" "$url")
  echo "  fees:      $got"
  got=$(last_event "$mod" "$url")
  echo "  last outcome: $got"
done <<<"$DEST"
