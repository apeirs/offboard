# Offboard

When a signer is removed from a team's home Safe, Offboard removes the same signer from the team's Safes on other chains.

**Live on mainnet.** In our own test, a signer was removed from a Safe on Base. The Safe on Unichain dropped the same signer 2 seconds later, by the chains'
block times: [removal on Base](https://basescan.org/tx/0x8c613cd8ff71660ece998ed57ff8180ca80896c83cc00d25c18998444cece412), [`react()` on Reactive](https://reactscan.net/tx/0x12d23dccfa9b56ab84fe704d33fba3e5d540542cc2ce0c406fc8c730d5448482),
[removal on Unichain](https://uniscan.xyz/tx/0x87e7814eaaae9c73af4ee020c3b896071d161c541b21bf229148643211662d6a). [Owners before and after](#live-runs) ·
[Video](https://apeirs.github.io/offboard/demo.mp4) (no sound)

| Contract | Chain | Address |
|---|---|---|
| `OffboardReactive` | Reactive | [`0x70C9B076fFBF393e88E687C0c0Bf75ccD26464d8`](https://reactscan.net/address/0x70C9B076fFBF393e88E687C0c0Bf75ccD26464d8) |
| `OffboardModule` | Unichain | [`0xd5DFa13F54363d4D1FA2fa9f24447DF35b138639`](https://uniscan.xyz/address/0xd5DFa13F54363d4D1FA2fa9f24447DF35b138639) |
| Home Safe (demo) | Base | [`0x947F14bD71F9d3a2057482c8dd4C32c05BECd722`](https://basescan.org/address/0x947F14bD71F9d3a2057482c8dd4C32c05BECd722) |
| Other Safe (demo) | Unichain | [`0x0F6846C5C17E87ad42BfC0b03335827C6e4aCCe2`](https://uniscan.xyz/address/0x0F6846C5C17E87ad42BfC0b03335827C6e4aCCe2) |

Both contracts are verified on Sourcify, exact match: [reactive](https://repo.sourcify.dev/1597/0x70C9B076fFBF393e88E687C0c0Bf75ccD26464d8), [module](https://repo.sourcify.dev/130/0xd5DFa13F54363d4D1FA2fa9f24447DF35b138639).

## The problem

Each Safe keeps its own owner list, on its own chain. If a signer leaves or loses a key, removing them on one chain
changes nothing on the others. A proposal on Safe's own forum describes it: "Currently, when users want to change a
signer in such a wallet, they must manually create, sign, and approve the same transaction across all blockchains or
rollups where the wallet exists." ([source](https://forum.safefoundation.org/t/draft-discussion-obra-cross-chain-signers-synchronization-for-multi-sig-wallets/5811))
Until someone does that, the old key still counts everywhere else.

**Check your own Safes:** [this page](https://apeirs.github.io/offboard/) (source in `docs/`) shows a Safe's owners and threshold
on Ethereum, Base, Unichain, OP Mainnet and Arbitrum One, and marks signers who were removed on one chain but still count on
another. It only reads, works without our contracts, and also shows an Offboard deployment's state.

## How it works

1. The home Safe removes a signer in a normal Safe transaction and emits `RemovedOwner`. `swapOwner` emits it too.
2. `OffboardReactive` (Reactive Network) is subscribed to that event. It checks chain, contract and topic, and requests
   one callback per configured destination.
3. `OffboardModule` (one per destination Safe, enabled by that Safe) finds the signer in the current owner list and has
   the Safe call `removeOwner`. It emits one outcome, unless the callback itself fails (e.g. out of gas, above about
   115 owners):
   - `Removed`, `AlreadyGone`, or `Replayed` (this event was already settled).
   - `BlockedByFloor`: the signer is still an owner. This is final; the Safe must act itself.
   - `SafeRefused`: the signer is still an owner because the Safe rejected the call, e.g. module not enabled.

Both event encodings are read: Safe [1.3.0](https://github.com/safe-global/safe-smart-account/blob/v1.3.0/contracts/base/OwnerManager.sol#L10)
puts the owner in the data; [1.4.1](https://github.com/safe-global/safe-smart-account/blob/v1.4.1/contracts/base/OwnerManager.sol#L14) (also 1.4.0 and 1.5.0) indexes it.

**The floor.** The Safe sets one number with `setFloor`. A removal never leaves fewer owners than that. The threshold
changes only when it would exceed the owners left, and is then lowered to that count, so never below the floor. With
the floor equal to the threshold, the threshold never drops. Until a floor is set, every removal is blocked.

## Why Reactive, and not a bot

A bot can do this job too, and we don't claim that Offboard is faster. Either way, nothing is installed on the home Safe: the
trigger is the `RemovedOwner` event that a Safe already emits. The differences:

- **The watcher is a contract.** It subscribes to that one event of that one Safe, on another chain. Anyone can read from it
  which Safe it follows and which destinations it serves.
- **No server and no hot key.** Between the removal and the callback only contracts and Reactive Network run. A bot needs a machine that
  is always on, and on each destination chain a key with gas that the Safe has to trust.
- **The rule is on chain.** The module accepts a removal only through the chain's callback proxy, and only when it comes from our
  reactive contract, whose code can't name a signer that the home Safe didn't remove.

The price is trusting Reactive Network's callback path, and keeping two deposits filled. Both are covered next.

## Trust and limits

- Enabling the module gives the home Safe's quorum, and Reactive Network's callback path, the power to remove owners.
- **Keep the floor at or above the destination's threshold, and raise it first whenever you raise the threshold.** Below
  it, the home Safe's quorum can take the destination over by removing the others: with home 2-of-4, destination 3-of-4
  and floor 2, two keys end up controlling both. The contract doesn't enforce this; our setup script does, at setup only.
- The home quorum can also remove a signer who exists only on the destination, by adding them at home and removing them.
- A compromised callback could remove any signers it chooses, down to the floor. An attacker who also holds as many
  keys as the floor could then control the Safe. Choose the floor with that in mind.
  With the floor equal to the threshold, one remaining key that refuses to sign can block the Safe.
- It could not add an owner, move the Safe's funds, change the floor or make any other call. It could also stay silent,
  so check the outcome events.
- Callbacks are paid from the module's deposit, and [Reactive charges failed ones too](https://dev.reactive.network/economy).
  Anyone who aims callbacks at the module can use that deposit up, and a module in debt gets no callbacks until someone
  pays (`depositTo` on the proxy, or `coverDebt`). The reactive contract pays for its own runs in REACT, and in debt it
  gets no events. Removals missed meanwhile are not sent again: watch both debts with `tools/status.sh`, and don't rely
  on Offboard as the only way a signer is removed.
- Removals made at home before a destination is added are not applied to it. Compare the owner lists after adding one.
- ETH sent to the module only pays callback fees, and REACT sent to the reactive contract only pays for its runs. Neither can
  be withdrawn.
- The reactive contract's config owner can add or drop destinations, but cannot name a signer to remove.
- Each home event (chain, transaction, log index) is settled once per destination, so a repeat cannot remove a signer
  who was added back, except after `SafeRefused`, which settles nothing. A first delivery that arrives after the signer was added back does still remove them. A home
  chain reorg that moves the log to another index looks like a new event.
- Failed or refused callbacks are not retried. The new signer from a `swapOwner` is not added anywhere, so repeated
  rotations bring a destination down to its floor, where removals are blocked.

## Prior art

**[Candide's Safe Unified Account](https://docs.candide.dev/wallet/guides/chain-abstraction-overview/)** is released, has an
audited [Safe module](https://github.com/candidelabs/safe-4337-multi-chain-signature-module), and is close to this. Its
docs list "Replace owner on 5 chains" as one signature: you prepare one ERC-4337 operation per chain, sign the Merkle
root of all of them once, and each chain checks that signature itself. It can make any change, not only removals, and
needs no cross-chain messenger.

Offboard differs in what starts it. Nobody prepares or signs anything for the other chains: an ordinary removal on the
home Safe, made with any Safe app, is the trigger. The price is trusting Reactive Network's callback path, within the
floor, and it only removes. If your team will sign every owner change through Candide's flow, you don't need Offboard.

Two forum proposals sync whole owner sets; we found no released code for either: the zk-proof design linked above, and
an [Optimism hub contract](https://gov.optimism.io/t/unified-safe-owner-management-across-superchain/10430).

## Run the tests

Needs [Foundry](https://getfoundry.sh) (tested with 1.5.1 and 1.11.0); it fetches solc 0.8.30 and 0.7.6. `forge test`
takes a few minutes. Run all tests at once: a `--match` filter skips compiling the Safe contracts, and the tests then
fail. Dependencies are not in git, so run this in the repo's folder:

    get() { git clone -q "https://github.com/$1" "lib/$2" && git -C "lib/$2" checkout -q "$3"; }
    get foundry-rs/forge-std forge-std dc647cc030d9d65910d8f1172a0cde48d7106e32
    get Reactive-Network/reactive-lib-omni reactive-lib-omni 3ade0dcf1d27e67e5783ef807e73a1b9e0c0cce8
    get safe-global/safe-smart-account safe-v1.3.0 186a21a74b327f17fc41217a927dea7064f74604
    get safe-global/safe-smart-account safe-v1.4.1 bf943f80fec5ac647159d26161446ac5d716a294
    forge test
    node --test test/page.test.cjs    # the page, needs Node

The Safes are the real 1.3.0 and 1.4.1 contracts, with signed transactions. The Reactive system contract and callback
proxies are mocks, and all "chains" share one local EVM. Most tests run twice, once per home Safe version.
`OffboardInvariant.t.sol` runs random sequences of Safe changes and callbacks and checks the limits above after each one.

## Rehearse the deployment

`tools/rehearse.sh` runs the whole flow in `script/Offboard.s.sol` on three local anvil chains: create both Safes, deploy,
enable the module, remove a signer at home, and check that the signer is gone on the other chain. It needs `jq` and
reads the real Safe 1.4.1 bytecode from a public RPC. The Reactive relay, system contract and callback proxy are mocks.
The script runs the deployment steps in order, so it is also the guide to them.

`tools/status.sh REACTIVE_ADDRESS` prints the state of a deployment. `tools/evidence.sh` checks that three transactions form
one complete removal, on the home chain, Reactive and the destination. Both only read.

## Live runs

There is no audit, and there are no outside users. A live run of our own is listed here, with its three transactions, after
`tools/evidence.sh` has passed on it. 

**One loop, run by us as a test.**

Signer removed: `0xa0aaa89dda06577b700aacd1629bce9aca74887d`

| Step | Chain | Block | Time (UTC) | Gas used | Transaction |
|---|---|---|---|---|---|
| Signer removed from the home Safe | Base | 77859226 | 2027-01-01 00:10:20 | 93383 | https://basescan.org/tx/0x8c613cd8ff71660ece998ed57ff8180ca80896c83cc00d25c18998444cece412 |
| `react()` | Reactive | 14376320 | 2027-01-01 00:10:20 | 116018 | https://reactscan.net/tx/0x12d23dccfa9b56ab84fe704d33fba3e5d540542cc2ce0c406fc8c730d5448482 |
| Callback: signer removed from the other Safe | Unichain | 68013863 | 2027-01-01 00:10:22 | 171351 | https://uniscan.xyz/tx/0x87e7814eaaae9c73af4ee020c3b896071d161c541b21bf229148643211662d6a |

First to last: 2 seconds, by the chains' block times. Gas is for the whole transaction.

| Safe | When | Owners | Threshold |
|---|---|---|---|
| Home, Base | before | 3: 0xf85d...567D, 0x4891...BFFB, 0xa0aa...887d | 2 |
| Home, Base | after | 2: 0xf85d...567D, 0x4891...BFFB | 2 |
| Destination, Unichain | before | 3: 0xf85d...567D, 0x4891...BFFB, 0xa0aa...887d | 2 |
| Destination, Unichain | after | 2: 0xf85d...567D, 0x4891...BFFB | 2 |
