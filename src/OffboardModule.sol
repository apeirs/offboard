// SPDX-License-Identifier: MIT
pragma solidity 0.8.30;

import {IPayable} from "@reactive/src/interfaces/IPayable.sol";
import {AbstractCallback} from "@reactive/src/base/AbstractCallback.sol";
import {ISafe} from "./ISafe.sol";

/// @title OffboardModule
/// @author apeir
/// @notice One per destination Safe, enabled as a module by that Safe. When a signer is removed on the home Safe,
///         the Reactive Network callback proxy calls `offboard()` and this module removes the same signer here.
/// @dev Safety properties, enforced here and covered by tests:
///      - The only call it ever makes the Safe execute is `SAFE.removeOwner(...)`: value 0, plain call.
///      - `offboard()` runs only when called by the callback proxy AND the injected sender is our reactive contract.
///      - A removal never leaves fewer than `floor` owners. The threshold is touched only if it would exceed the
///        owners left, and then becomes exactly that number, so it is never lowered below `floor` either.
///      - `floor` starts at 0, which means "not configured": every removal is blocked until the Safe sets it.
///      - Each origin event is settled at most once, so a repeated delivery can't remove a signer who was re-added.
contract OffboardModule is AbstractCallback {
    /// @dev Head of the Safe's linked list of owners.
    address private constant SENTINEL_OWNERS = address(0x1);

    /// @notice The Safe this module serves. The only contract it calls, besides paying the callback proxy.
    ISafe public immutable SAFE;

    /// @notice Fewest owners a removal may leave, and lowest value the threshold may be lowered to. 0 = blocked.
    uint256 public floor;

    /// @notice Origin events already settled (`Removed`, `AlreadyGone` or `BlockedByFloor`).
    mapping(bytes32 eventId => bool) public handled;

    event Removed(bytes32 indexed eventId, address indexed owner, uint256 ownersLeft, uint256 threshold);
    /// @notice The address is not an owner here. Nothing to do.
    event AlreadyGone(bytes32 indexed eventId, address indexed owner);
    /// @notice The signer is STILL AN OWNER here, and this event won't be retried. The Safe has to act itself.
    event BlockedByFloor(bytes32 indexed eventId, address indexed owner, uint256 ownersNow, uint256 floor);
    /// @notice The signer is STILL AN OWNER here: the Safe refused the call (for example, module not enabled).
    ///         The event isn't settled, but nothing sends it again: remove the signer on the Safe itself.
    event SafeRefused(bytes32 indexed eventId, address indexed owner);
    event Replayed(bytes32 indexed eventId, address indexed owner);
    event FloorSet(uint256 floor);

    error OnlySafe();
    error BadConfig();

    /// @param callbackProxy_ Reactive Network callback proxy on this chain.
    /// @param reactive_ The OffboardReactive contract on Reactive Network (the only accepted callback sender).
    /// @param safe_ The Safe that will enable this module.
    constructor(IPayable callbackProxy_, address reactive_, ISafe safe_)
        payable
        AbstractCallback(callbackProxy_, reactive_)
    {
        if (address(callbackProxy_) == address(0) || reactive_ == address(0) || address(safe_).code.length == 0) {
            revert BadConfig();
        }
        SAFE = safe_;
    }

    /// @notice Sets the floor. Only the Safe itself, by a normal Safe transaction. 0 pauses the module.
    function setFloor(uint256 floor_) external {
        if (msg.sender != address(SAFE)) revert OnlySafe();
        floor = floor_;
        emit FloorSet(floor_);
    }

    /// @notice Removes `owner_` from the Safe, if it is an owner and the floor allows it.
    /// @param sender_ Overwritten by the network with the address of the reactive contract that asked for the callback.
    /// @param eventId_ Identifies the home Safe's RemovedOwner log (chain id, tx hash, log index).
    /// @param owner_ Signer removed on the home Safe.
    function offboard(address sender_, bytes32 eventId_, address owner_)
        external
        onlyServiceProvider
        onlyCallbackSender(sender_)
    {
        if (handled[eventId_]) {
            emit Replayed(eventId_, owner_);
            return;
        }
        handled[eventId_] = true;

        address[] memory owners = SAFE.getOwners();
        (bool found, address prevOwner) = _findPrev(owners, owner_);
        if (!found) {
            emit AlreadyGone(eventId_, owner_);
            return;
        }

        // `found` implies owners.length >= 1. `floor == 0` is "not configured", so the last owner is always safe.
        uint256 left = owners.length - 1;
        uint256 min = floor;
        if (min == 0 || left < min) {
            emit BlockedByFloor(eventId_, owner_, owners.length, min);
            return;
        }

        uint256 threshold = SAFE.getThreshold();
        if (threshold > left) threshold = left;

        bytes memory data = abi.encodeCall(ISafe.removeOwner, (prevOwner, owner_, threshold));
        // The Safe returns false if the inner call fails and reverts if this module isn't enabled. Neither may
        // revert the callback: the outcome should be visible on chain.
        try SAFE.execTransactionFromModule(address(SAFE), 0, data, 0) returns (bool ok) {
            if (ok) {
                emit Removed(eventId_, owner_, left, threshold);
                return;
            }
        } catch {}
        handled[eventId_] = false;
        emit SafeRefused(eventId_, owner_);
    }

    /// @notice Settles any callback debt from this contract's own balance. Anyone may call it.
    function coverDebt() external {
        _coverDebt();
    }

    /// @dev Looks the owner up in the list as it is now. address(0) and the sentinel are never in that list.
    function _findPrev(address[] memory owners_, address owner_) private pure returns (bool found_, address prev_) {
        prev_ = SENTINEL_OWNERS;
        for (uint256 i; i < owners_.length; ++i) {
            if (owners_[i] == owner_) return (true, prev_);
            prev_ = owners_[i];
        }
        return (false, address(0));
    }
}
