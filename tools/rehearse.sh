#!/usr/bin/env bash
# Rehearsal of the deployment on three local anvil chains. Nothing reaches a live chain; the keys are anvil's public ones.
#
# MOCKS: Reactive Network itself is not here. test/mocks/MockSystem.sol stands in for its system contract and
# test/mocks/MockCallbackProxy.sol for the Unichain callback proxy, and relay() below carries the home Safe's log to
# react() and the requested callback to the proxy. So this proves our contracts, scripts and Safe transactions, and
# proves nothing about the live network's delivery, timing or fees.
# REAL: the Safe 1.4.1 bytecode, read (eth_getCode) from public Unichain; the scripts check its code hashes.
#
#   tools/rehearse.sh               # exits 0 only if the signer is gone on the destination Safe
#   SKIP_RELAY=1 tools/rehearse.sh  # must fail: nothing carries the event across
#   PORT=19545                      # first of three ports
set -euo pipefail
export RUST_LOG=off # cast can write a log line to stdout beside its answer
cd "$(dirname "$0")/.."

unset PRIVATE_KEY SIGNER_KEYS ETH_RPC_URL ETH_FROM HOME_CHAIN DEST_CHAIN # never use a real key or RPC by accident
CODE_RPC=${CODE_RPC:-https://unichain-rpc.publicnode.com}
PORT=${PORT:-19545}
E=http://127.0.0.1:$PORT B=http://127.0.0.1:$((PORT + 1)) L=http://127.0.0.1:$((PORT + 2))
SYSTEM=0x8888888888888888888888888888888888888888
PROXY=0x754120EC7a6eF81E4c5c835AA603C63Da64693E6
W=$(mktemp -d)
export FOUNDRY_BROADCAST=$W/broadcast
PIDS=()
cleanup() {
  kill "${PIDS[@]}" 2>/dev/null || true
  wait 2>/dev/null || true
  rm -rf "$W"
}
trap cleanup EXIT

say() { printf '\n== %s\n' "$*"; }
die() { echo "FAIL: $*" >&2; exit 1; }

say "three anvils, clock set to 2027-01-02"
start() { # <port> <chain id>
  # A port already in use would mean talking to someone else's node.
  if cast chain-id --rpc-url "http://127.0.0.1:$1" >/dev/null 2>&1; then die "port $1 is in use"; fi
  anvil --port "$1" --chain-id "$2" --timestamp 1798848000 --silent >/dev/null & # newer anvils log to stdout when RUST_LOG is set
  PIDS+=($!)
  for _ in $(seq 50); do cast chain-id --rpc-url "http://127.0.0.1:$1" >/dev/null 2>&1 && return || sleep 0.2; done
  die "anvil on port $1 did not start"
}
start "$PORT" 8453
start $((PORT + 1)) 130
start $((PORT + 2)) 1597

say "Safe 1.4.1 bytecode (real) and Reactive contracts (mocks)"
set_code() { cast rpc anvil_setCode "$1" "$2" --rpc-url "$3" >/dev/null; }
for a in 0x29fcB43b46531BcA003ddC8FCB67FFE91900C762 0x4e1DCf7AD4e460CfD30791CCC4F9c8a4f820ec67 \
  0xfd0732Dc9E303f09fCEf3a7388Ad10A83459Ec99; do
  code=$(cast code "$a" --rpc-url "$CODE_RPC")
  set_code "$a" "$code" "$E"
  set_code "$a" "$code" "$B"
done
set_code $SYSTEM "$(forge inspect MockSystem deployedBytecode)" "$L"
set_code $PROXY "$(forge inspect MockCallbackProxy deployedBytecode)" "$B"

# anvil's public dev mnemonic: 0 deploys, 1-3 are the Safe owners.
key() { cast wallet private-key "test test test test test test test test test test test junk" "$1"; }
export PRIVATE_KEY SIGNER_KEYS
PRIVATE_KEY=$(key 0)
SIGNER_KEYS=$(key 1),$(key 2),$(key 3)
mapfile -t OWNER < <(for i in 1 2 3; do cast wallet address "$(key $i)"; done)
OWNERS="[${OWNER[0]},${OWNER[1]},${OWNER[2]}]"
LEAVER=${OWNER[2]}

run() { # <rpc> <signature> <args...>: one step of script/Offboard.s.sol
  local url=$1 sig=$2
  shift 2
  forge script script/Offboard.s.sol --rpc-url "$url" --broadcast --slow --sig "$sig" "$@" >"$W/log" 2>&1 ||
    { tail -20 "$W/log" >&2; die "$sig"; }
  local f
  f=$W/broadcast/Offboard.s.sol/$(cast chain-id --rpc-url "$url")/${sig%%(*}-latest.json
  echo "${sig%%(*}: gas used $(jq -r '.receipts[].gasUsed' "$f" | while read -r g; do printf '%d ' "$g"; done)" >&2
  grep -oE '(SAFE|REACTIVE|MODULE)=0x[0-9a-fA-F]{40}' "$W/log" | tail -1 | cut -d= -f2 || true
}

say "deploy and configure"
HOME_SAFE=$(run "$E" "createSafe(address[],uint256,uint256)" "$OWNERS" 2 1)
DEST_SAFE=$(run "$B" "createSafe(address[],uint256,uint256)" "$OWNERS" 2 2)
RX=$(run "$L" "deployReactive(address,uint256)" "$HOME_SAFE" 5000000000000000000)
MODULE=$(run "$B" "deployModule(address,address,uint256)" "$RX" "$DEST_SAFE" 50000000000000)
# A floor below the threshold would let the home quorum take the Safe over (README), so the script must refuse it.
if (run "$B" "attach(address,uint256)" "$MODULE" 1) >/dev/null 2>&1; then die "attach accepted a floor below the threshold"; fi
grep -q "floor below the Safe's threshold" "$W/log" || die "attach refused floor 1 for another reason"
run "$B" "attach(address,uint256)" "$MODULE" 2
run "$L" "addDestination(address,address)" "$RX" "$MODULE"

status() { REACTIVE_RPC=$L RPC_8453=$E RPC_130=$B tools/status.sh "$RX"; }
say "status before"
status

# With a dead RPC it must stop, not print empty fields and "none": step 8 would take that for a missed removal.
if REACTIVE_RPC=$L RPC_8453=http://127.0.0.1:1 RPC_130=$B tools/status.sh "$RX" >/dev/null 2>&1; then
  die "status.sh reports success although an RPC is down"
fi

is_owner() { cast call "$1" "isOwner(address)(bool)" "$LEAVER" --rpc-url "$2"; }
[[ $(is_owner "$DEST_SAFE" "$B") == true ]] || die "the leaver should still be an owner on the destination"

say "remove $LEAVER from the home Safe"
FROM=$(($(cast block-number --rpc-url "$E") + 1))
run "$E" "removeSigner(address,address)" "$HOME_SAFE" "$LEAVER"

relay() { # MOCK of Reactive Network: home logs -> subscription match -> react() -> callback proxy
  local n=0 log t0 t1 rec req gas out
  cast rpc anvil_impersonateAccount $SYSTEM --rpc-url "$L" >/dev/null
  cast rpc anvil_setBalance $SYSTEM 0xde0b6b3a7640000 --rpc-url "$L" >/dev/null
  while read -r log; do
    t0=$(jq -r '.topics[0] // "0x0"' <<<"$log")
    t1=$(jq -r '.topics[1] // "0x0"' <<<"$log")
    [[ $(cast call $SYSTEM "matches(address,uint256,address,uint256[4])(bool)" "$RX" 8453 \
      "$(jq -r .address <<<"$log")" "[$t0,$t1,0,0]" --rpc-url "$L") == true ]] || continue
    rec=$(jq -r --arg t0 "$t0" --arg t1 "$t1" '"(8453,\(.address),\($t0),\($t1),0,0,\(.data),\(.blockNumber),\(.topics | length),\(.blockHash),\(.transactionHash),\(.logIndex))"' <<<"$log")
    out=$(cast send "$RX" "react((uint256,address,uint256,uint256,uint256,uint256,bytes,uint256,uint256,uint256,uint256,uint256))" \
      "$rec" --from $SYSTEM --unlocked --rpc-url "$L" --json)
    echo "react(): status $(jq -r .status <<<"$out") gas $(($(jq -r .gasUsed <<<"$out")))"
    n=$((n + 1))
  done < <(cast logs --from-block "$FROM" --address "$HOME_SAFE" --rpc-url "$E" --json | jq -c '.[]')
  ((n == 1)) || die "expected 1 matching home log, got $n"

  req=$(cast call $SYSTEM "request(uint256)((uint256,address,address,uint64,bytes))" 0 --rpc-url "$L")
  [[ $req =~ ^\(([0-9]+).*,\ (0x[0-9a-fA-F]{40}),\ (0x[0-9a-fA-F]{40}),\ ([0-9]+).*,\ (0x[0-9a-f]+)\)$ ]] ||
    die "cannot read the callback request: $req"
  [[ ${BASH_REMATCH[1]} == 130 ]] || die "callback for the wrong chain: ${BASH_REMATCH[1]}"
  gas=${BASH_REMATCH[4]}
  out=$(cast send $PROXY "deliver(address,address,uint64,bytes)" "${BASH_REMATCH[3]}" "${BASH_REMATCH[2]}" "$gas" \
    "${BASH_REMATCH[5]}" --private-key "$PRIVATE_KEY" --gas-limit $((gas + 200000)) --rpc-url "$B" --json)
  echo "callback: status $(jq -r .status <<<"$out") gas $(($(jq -r .gasUsed <<<"$out")))"
}
if [[ ${SKIP_RELAY:-0} == 1 ]]; then say "relay skipped"; else say "relay (mock)"; relay; fi

say "status after"
status

[[ $(is_owner "$HOME_SAFE" "$E") == false ]] || die "$LEAVER is still an owner of the home Safe"
[[ $(is_owner "$DEST_SAFE" "$B") == false ]] || die "$LEAVER is still an owner of the destination Safe"
say "PASS: $LEAVER is gone on the destination Safe"
