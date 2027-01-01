#!/usr/bin/env bash
# Every removal that one Offboard contract requested for one Safe, oldest first, with the time each took, as Markdown.
# Read-only: sends nothing, needs no key. A row says Removed only after tools/evidence.sh has passed on its three transactions.
#   tools/loops.sh REACTIVE MODULE HOME_SAFE DEST_SAFE
# RPCs as in tools/evidence.sh, plus LOGS_RPC for the destination's log search (default: RPC_<its chain id>). It looks back 29000 blocks on
# Reactive and LOOKBACK (default 45000) on the destination. An error stops it. A request without an outcome is listed as such.
set -euo pipefail
export RUST_LOG=off # cast can write a log line to stdout beside its answer
shopt -s inherit_errexit

[[ $# == 4 ]] || { echo "usage: tools/loops.sh REACTIVE MODULE HOME_SAFE DEST_SAFE" >&2; exit 1; }
RX=$1 MOD=$2
HERE=$(dirname "$0")
export REACTIVE_RPC=${REACTIVE_RPC:-https://mainnet-rpc.rnk.dev/}
export RPC_8453=${RPC_8453:-https://mainnet.base.org} RPC_130=${RPC_130:-https://mainnet.unichain.org}
LOOKBACK=${LOOKBACK:-45000}
link() {
  case $1 in 8453) echo "https://basescan.org/tx/$2" ;; 130) echo "https://uniscan.xyz/tx/$2" ;; 1597) echo "https://reactscan.net/tx/$2" ;; esac
}
cell() { echo "[${2:0:8}...]($(link "$1" "$2"))"; }

HOME_ID=$(cast call "$RX" "HOME_CHAIN_ID()(uint256)" --rpc-url "$REACTIVE_RPC" | cut -d' ' -f1)
DEST_ID=$(cast call "$RX" "destinations()((uint256,address)[])" --rpc-url "$REACTIVE_RPC" | tr '[:upper:]' '[:lower:]' |
  grep -oE "[0-9]+[^,(]*, ${MOD,,}" | grep -oE '^[0-9]+')
v=RPC_$DEST_ID
LOGS_RPC=${LOGS_RPC:-${!v}}

hi=$(cast block-number --rpc-url "$REACTIVE_RPC")
asked=$(cast logs --rpc-url "$REACTIVE_RPC" --from-block $((hi > 29000 ? hi - 29000 : 0)) --address "$RX" \
  "OffboardRequested(bytes32,address,uint256,uint256)" --json | jq -r '.[] | [.topics[1], .topics[2], .data[0:66], .transactionHash] | @tsv')
[[ -n $asked ]] || { echo "FAIL: no removal requested in the last 29000 blocks of Reactive" >&2; exit 1; }

hi=$(cast block-number --rpc-url "$LOGS_RPC")
end=$((hi > LOOKBACK ? hi - LOOKBACK : 0))
answers=""
while ((hi >= end)); do
  lo=$((hi - 8999 > end ? hi - 8999 : end))
  answers+=$(cast logs --rpc-url "$LOGS_RPC" --from-block "$lo" --to-block "$hi" --address "$MOD" --json |
    jq -r '.[] | select(.topics | length == 3) | [.topics[1], .topics[0], .transactionHash] | @tsv')$'\n'
  hi=$((lo - 1))
done
declare -A NAME
for sig in "Removed(bytes32,address,uint256,uint256)" "AlreadyGone(bytes32,address)" "BlockedByFloor(bytes32,address,uint256,uint256)" \
  "SafeRefused(bytes32,address)" "Replayed(bytes32,address)"; do NAME[$(cast keccak "$sig")]=${sig%%(*}; done

rows="" n=0 all=()
while read -r id signer home react; do
  n=$((n + 1)) result="no outcome found" cb="" secs=""
  read -r _ topic cb < <(grep "^$id" <<<"$answers" || echo) || true
  if [[ -n $cb ]]; then result=${NAME[$topic]:-unknown}; fi
  if [[ $result == Removed ]]; then
    proof=$("$HERE/evidence.sh" "$@" "$home" "$react" "$cb")
    secs=$(sed -nE 's/^First to last: (-?[0-9]+) seconds.*/\1/p' <<<"$proof")
    all+=("$secs")
  fi
  rows+="| $n | \`0x${signer:26:4}...${signer: -4}\` | $result | $(cell "$HOME_ID" "$home") | $(cell 1597 "$react") | ${cb:+$(cell "$DEST_ID" "$cb")} | $secs |"$'\n'
done <<<"$asked"

if [[ ${proof:-} == *"LOCAL REHEARSAL"* ]]; then echo "**LOCAL REHEARSAL on test chains with a mock relay. Not live runs; the links lead nowhere.**"$'\n'; fi
echo "| # | Signer removed at home | On the other Safe | Home transaction | Reactive | Callback | Seconds |"
echo "|---|---|---|---|---|---|---|"
printf '%s' "$rows"
echo
if ((${#all[@]})); then
  mapfile -t s < <(printf '%s\n' "${all[@]}" | sort -n)
  k=${#s[@]}
  mid=$(jq -n "(${s[(k - 1) / 2]} + ${s[k / 2]}) / 2")
  echo "$k of $n removed the signer on both chains. Home transaction to callback, by the chains' block times: median $mid s, longest ${s[-1]} s."
else
  echo "0 of $n removed the signer on both chains."
fi
