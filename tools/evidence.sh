#!/usr/bin/env bash
# Proof of one complete loop, as Markdown. Read-only: sends nothing, needs no key.
#   tools/evidence.sh REACTIVE MODULE HOME_SAFE DEST_SAFE HOME_TX REACT_TX CALLBACK_TX
# It prints only after every check has passed: each transaction exists and succeeded, all three belong to the same
# removal, and the signer was an owner of both Safes before and of neither after. Otherwise: one FAIL line, exit 1.
# RPCs: REACTIVE_RPC, and RPC_<chain id> for the others. They must serve old state (eth_call at a past block).
set -euo pipefail
export RUST_LOG=off # cast can write a log line to stdout beside its answer
shopt -s inherit_errexit # a failed check inside $(...) must stop the script too

die() { echo "FAIL: $*" >&2; exit 1; }
[[ $# == 7 ]] || die "usage: tools/evidence.sh REACTIVE MODULE HOME_SAFE DEST_SAFE HOME_TX REACT_TX CALLBACK_TX"
names=(REACTIVE MODULE HOME_SAFE DEST_SAFE HOME_TX REACT_TX CALLBACK_TX)
args=("$@")
for i in "${!names[@]}"; do
  want=40 what=address
  if ((i > 3)); then want=64 what="transaction hash"; fi
  # The value isn't echoed: it might be a key pasted by mistake.
  [[ ${args[i]} =~ ^0x[0-9a-fA-F]{$want}$ ]] || die "${names[i]} is missing or not a $what (0x and $want hex digits)"
done
low() { tr '[:upper:]' '[:lower:]' <<<"$1"; }
RX=$(low "$1") MOD=$(low "$2") HOME_SAFE=$(low "$3") DEST_SAFE=$(low "$4")
TX=("$(low "$5")" "$(low "$6")" "$(low "$7")")

REACTIVE_RPC=${REACTIVE_RPC:-https://mainnet-rpc.rnk.dev/}
RPC_8453=${RPC_8453:-https://mainnet.base.org}
RPC_130=${RPC_130:-https://mainnet.unichain.org} # publicnode's free endpoint has no old state
rpc() { local v=RPC_$1; [[ -n ${!v:-} ]] || die "set RPC_$1 for chain $1"; echo "${!v}"; }

call() { # <what> <rpc> <address> <signature> [cast options]
  local what=$1 url=$2 to=$3 sig=$4
  shift 4
  cast call "$to" "$sig" --rpc-url "$url" "$@" 2>/dev/null || die "cannot read $what"
}

# ---- the four addresses belong together
got=$(call "HOME_CHAIN_ID of REACTIVE: wrong address or RPC?" "$REACTIVE_RPC" "$RX" "HOME_CHAIN_ID()(uint256)")
HOME_ID=${got%% *}
got=$(call "HOME_SAFE of REACTIVE" "$REACTIVE_RPC" "$RX" "HOME_SAFE()(address)")
[[ $(low "$got") == "$HOME_SAFE" ]] || die "REACTIVE watches Safe $got, not HOME_SAFE"
got=$(call "destinations of REACTIVE" "$REACTIVE_RPC" "$RX" "destinations()((uint256,address)[])")
DEST_ID=$(low "$got" | grep -oE "[0-9]+[^,(]*, $MOD" | grep -oE '^[0-9]+' | head -1 || true)
[[ -n $DEST_ID ]] || die "MODULE is not a destination of REACTIVE"
HOME_RPC=$(rpc "$HOME_ID")
DEST_RPC=$(rpc "$DEST_ID")
got=$(call "SAFE of MODULE" "$DEST_RPC" "$MOD" "SAFE()(address)")
[[ $(low "$got") == "$DEST_SAFE" ]] || die "MODULE serves Safe $got, not DEST_SAFE"
REACTIVE_ID=$(cast chain-id --rpc-url "$REACTIVE_RPC" 2>/dev/null) || die "cannot reach REACTIVE_RPC"

IDS=("$HOME_ID" "$REACTIVE_ID" "$DEST_ID") URLS=("$HOME_RPC" "$REACTIVE_RPC" "$DEST_RPC")
CHAINS=() EXPLORERS=()
for i in 0 1 2; do
  got=$(cast chain-id --rpc-url "${URLS[i]}" 2>/dev/null) || die "cannot reach the RPC of chain ${IDS[i]}"
  [[ $got == "${IDS[i]}" ]] || die "the RPC given for chain ${IDS[i]} is chain $got"
  case ${IDS[i]} in
    8453) CHAINS+=(Base) EXPLORERS+=(https://basescan.org/tx/) ;;
    130) CHAINS+=(Unichain) EXPLORERS+=(https://uniscan.xyz/tx/) ;;
    1597) CHAINS+=(Reactive) EXPLORERS+=(https://reactscan.net/tx/) ;;
    *) die "no name and explorer known for chain ${IDS[i]}: add it to tools/evidence.sh" ;;
  esac
done

# ---- three receipts, all successful
STEPS=("HOME_TX" "REACT_TX" "CALLBACK_TX") RECEIPT=() BLOCK=() TIME=() GAS=()
for i in 0 1 2; do
  where="${STEPS[i]} ${TX[i]} on ${CHAINS[i]}"
  r=$(cast rpc eth_getTransactionReceipt "${TX[i]}" --rpc-url "${URLS[i]}" 2>/dev/null) || die "RPC error reading $where"
  [[ -n $r && $r != null ]] || die "$where not found: wrong hash, wrong chain, or not mined yet"
  s=$(jq -r '.status // "none"' <<<"$r")
  [[ $s != 0x0 ]] || die "$where reverted"
  [[ $s == 0x1 ]] || die "$where has no success status ($s)"
  RECEIPT+=("$r")
  BLOCK+=($(($(jq -r .blockNumber <<<"$r"))))
  GAS+=($(($(jq -r .gasUsed <<<"$r"))))
  t=$(cast rpc eth_getBlockByNumber "$(jq -r .blockNumber <<<"$r")" false --rpc-url "${URLS[i]}" 2>/dev/null |
    jq -r '.timestamp // empty') || true
  [[ -n $t ]] || die "cannot read the block time of $where"
  TIME+=($((t)))
done

# ---- the three are the same loop
logs() { # <receipt index> <emitter> <event signature>: matching logs, one JSON per line
  jq -c --arg a "$2" --arg t "$(cast keccak "$3")" \
    '.logs[] | select((.address | ascii_downcase) == $a and .topics[0] == $t)' <<<"${RECEIPT[$1]}"
}
removed=$(logs 0 "$HOME_SAFE" "RemovedOwner(address)" | jq -r 'if (.topics | length) == 2 then .topics[1] else .data end')
[[ -n $removed ]] || die "HOME_TX has no RemovedOwner event from HOME_SAFE"
got=$(logs 1 "$RX" "OffboardRequested(bytes32,address,uint256,uint256)")
[[ -n $got ]] || die "REACT_TX has no OffboardRequested event from REACTIVE: not a reaction, or the event was a duplicate"
got=$(jq -r --arg h "${TX[0]}" 'select(.data[0:66] == $h) | [.topics[1], .topics[2]] | @tsv' <<<"$got")
[[ -n $got ]] || die "REACT_TX reacted to another home transaction, not to HOME_TX"

EVENT="" SIGNER="" other=""
while read -r id signer; do
  grep -qx "$signer" <<<"$removed" || die "REACT_TX names a signer that HOME_TX did not remove"
  logs 1 "$RX" "CallbackRequested(bytes32,uint256,address)" | jq -e --arg id "$id" --arg m "$MOD" \
    'select(.topics[1] == $id and .topics[3][26:] == $m[2:])' >/dev/null || continue
  for sig in "Removed(bytes32,address,uint256,uint256)" "AlreadyGone(bytes32,address)" "Replayed(bytes32,address)" \
    "BlockedByFloor(bytes32,address,uint256,uint256)" "SafeRefused(bytes32,address)"; do
    logs 2 "$MOD" "$sig" | jq -e --arg id "$id" 'select(.topics[1] == $id)' >/dev/null || continue
    if [[ $sig == Removed* ]]; then EVENT=$id SIGNER=0x${signer:26}; else other=${sig%%(*}; fi
  done
done <<<"$got"
if [[ -z $EVENT ]]; then
  [[ -z $other ]] || die "the callback arrived but its outcome was $other, so it removed nobody"
  die "CALLBACK_TX has no outcome event from MODULE for this removal: a failed callback, or another loop's"
fi

# ---- owners at the end of the block before, and of the block itself
side() { # <safe> <rpc> <block> <chain>
  local owners threshold
  owners=$(call "the owners of $1 on $4 at block $3: use an archive RPC (RPC_<chain id>)" "$2" "$1" \
    "getOwners()(address[])" --block "$3")
  threshold=$(call "the threshold of $1 on $4 at block $3" "$2" "$1" "getThreshold()(uint256)" --block "$3")
  echo "$(grep -oE '0x[0-9a-fA-F]{40}' <<<"$owners" | paste -sd ' ') ${threshold%% *}"
}
short() { echo "${1:0:6}...${1: -4}"; }
row() { # <label> <when> <"owners... threshold">
  local list="" o words
  read -ra words <<<"$3"
  for o in "${words[@]:0:${#words[@]}-1}"; do list+="${list:+, }$(short "$o")"; done
  echo "| $1 | $2 | $((${#words[@]} - 1)): $list | ${words[-1]} |"
}
hb=$(side "$HOME_SAFE" "$HOME_RPC" $((BLOCK[0] - 1)) "${CHAINS[0]}")
ha=$(side "$HOME_SAFE" "$HOME_RPC" "${BLOCK[0]}" "${CHAINS[0]}")
db=$(side "$DEST_SAFE" "$DEST_RPC" $((BLOCK[2] - 1)) "${CHAINS[2]}")
da=$(side "$DEST_SAFE" "$DEST_RPC" "${BLOCK[2]}" "${CHAINS[2]}")
has() { [[ $(low "$1") == *"$SIGNER"* ]]; }
has "$hb" || die "$SIGNER was not an owner of the home Safe before HOME_TX"
has "$db" || die "$SIGNER was not an owner of the destination Safe before CALLBACK_TX"
! has "$ha" || die "$SIGNER is still an owner of the home Safe after HOME_TX"
! has "$da" || die "$SIGNER is still an owner of the destination Safe after CALLBACK_TX"

# ---- print
local_run=0
for u in "${URLS[@]}"; do
  if [[ $(cast client --rpc-url "$u" 2>/dev/null || true) =~ [Aa]nvil|[Hh]ardhat|[Gg]anache ||
    $u =~ ://(localhost|127\.|0\.0\.0\.0|\[::1\]) ]]; then local_run=1; fi
done
LABEL=("Signer removed from the home Safe" "\`react()\`" "Callback: signer removed from the other Safe")
if ((local_run)); then
  echo "**LOCAL REHEARSAL on test chains with a mock relay. Not a live run.**"
else
  echo "**One loop, run by us as a test.**"
fi
echo
echo "Signer removed: \`$SIGNER\`"
echo
echo "| Step | Chain | Block | Time (UTC) | Gas used | Transaction |"
echo "|---|---|---|---|---|---|"
for i in 0 1 2; do
  link="${EXPLORERS[i]}${TX[i]}"
  if ((local_run)); then link="\`${TX[i]}\` (local, no explorer)"; fi
  echo "| ${LABEL[i]} | ${CHAINS[i]} | ${BLOCK[i]} | $(date -u -d "@${TIME[i]}" '+%F %T') | ${GAS[i]} | $link |"
done
echo
secs=$((TIME[2] - TIME[0])) skew=""
if ((secs < 0)); then skew=" (negative because the chains' clocks differ)"; fi
echo "First to last: $secs seconds$skew, by the chains' block times. Gas is for the whole transaction."
echo
echo "| Safe | When | Owners | Threshold |"
echo "|---|---|---|---|"
row "Home, ${CHAINS[0]}" "before" "$hb"
row "Home, ${CHAINS[0]}" "after" "$ha"
row "Destination, ${CHAINS[2]}" "before" "$db"
row "Destination, ${CHAINS[2]}" "after" "$da"
