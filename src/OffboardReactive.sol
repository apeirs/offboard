// SPDX-License-Identifier: MIT
pragma solidity 0.8.30;

import {ISystemContract} from "@reactive/src/interfaces/ISystemContract.sol";
import {IReactive} from "@reactive/src/interfaces/IReactive.sol";
import {AbstractReactive} from "@reactive/src/base/AbstractReactive.sol";
import {OffboardModule} from "./OffboardModule.sol";

/// @title OffboardReactive
/// @author apeir
/// @notice Runs on Reactive Network. Watches one home Safe for `RemovedOwner` and asks the OffboardModule of every
///         configured destination Safe to remove the same signer.
/// @dev The home chain and Safe are immutable. The config owner can add or drop destinations, but has no way to make
///      this contract name a signer the home Safe didn't remove.
contract OffboardReactive is AbstractReactive {
    struct Destination {
        uint256 chainId;
        address module;
    }

    /// @notice The same topic for both encodings: `indexed` is not part of an event's signature.
    uint256 public constant REMOVED_OWNER_TOPIC_0 = uint256(keccak256("RemovedOwner(address)"));

    uint256 public constant MAX_DESTINATIONS = 16;

    /// @notice Gas limit per callback, including up to 200k of proxy overhead. See test_gasOffboard50Owners.
    uint64 public constant CALLBACK_GAS = 600_000;

    uint256 public immutable HOME_CHAIN_ID;
    address public immutable HOME_SAFE;

    /// @notice May edit the destination list. Set to address(0) to freeze it.
    address public owner;
    Destination[] internal _destinations;
    /// @notice Home Safe logs already processed, by event id.
    mapping(bytes32 eventId => bool) public seen;

    event OffboardRequested(bytes32 indexed eventId, address indexed signer, uint256 txHash, uint256 logIndex);
    event CallbackRequested(bytes32 indexed eventId, uint256 indexed chainId, address indexed module);
    event Duplicate(bytes32 indexed eventId);
    event DestinationAdded(uint256 indexed chainId, address indexed module);
    event DestinationRemoved(uint256 indexed chainId, address indexed module);
    event OwnerSet(address indexed owner);

    error NotOwner();
    error BadConfig();

    modifier onlyOwner() {
        if (msg.sender != owner) revert NotOwner();
        _;
    }

    /// @param homeChainId_ Chain of the home Safe.
    /// @param homeSafe_ The Safe whose removals are followed.
    constructor(uint256 homeChainId_, address homeSafe_) payable {
        if (homeChainId_ == 0 || homeSafe_ == address(0)) revert BadConfig();
        HOME_CHAIN_ID = homeChainId_;
        HOME_SAFE = homeSafe_;
        owner = msg.sender;
        emit OwnerSet(msg.sender);
        SYSTEM.subscribe(
            homeChainId_, homeSafe_, REMOVED_OWNER_TOPIC_0, REACTIVE_IGNORE, REACTIVE_IGNORE, REACTIVE_IGNORE
        );
    }

    /// @inheritdoc IReactive
    /// @dev Logs that don't fit fall through without reverting: a revert is still billed.
    function react(LogRecord calldata log_) external onlySystem {
        if (log_.chainId != HOME_CHAIN_ID || log_.contractAddress != HOME_SAFE || log_.topic0 != REMOVED_OWNER_TOPIC_0) return;
        (bool ok, address signer) = _decodeSigner(log_);
        if (!ok) return;

        bytes32 eventId = keccak256(abi.encode(log_.chainId, log_.txHash, log_.logIndex));
        if (seen[eventId]) {
            emit Duplicate(eventId);
            return;
        }
        seen[eventId] = true;
        emit OffboardRequested(eventId, signer, log_.txHash, log_.logIndex);

        // One independent callback per destination: a failing one can't hold up the others.
        uint256 n = _destinations.length;
        for (uint256 i; i < n; ++i) {
            Destination memory d = _destinations[i];
            SYSTEM.requestCallbackV_1_0(
                ISystemContract.CallbackConfiguration_V_1_0({
                    chainId: d.chainId,
                    recipient: d.module,
                    gasLimit: CALLBACK_GAS,
                    // First argument is a placeholder the network overwrites with this contract's address.
                    payload: abi.encodeCall(OffboardModule.offboard, (address(0), eventId, signer))
                })
            );
            emit CallbackRequested(eventId, d.chainId, d.module);
        }
    }

    // ---------------------------------------------------------------- configuration (on Reactive Network)

    function addDestination(uint256 chainId_, address module_) external onlyOwner {
        if (chainId_ == 0 || module_ == address(0) || _destinations.length >= MAX_DESTINATIONS) revert BadConfig();
        (bool exists,) = _find(chainId_, module_);
        if (exists) revert BadConfig();
        _destinations.push(Destination(chainId_, module_));
        emit DestinationAdded(chainId_, module_);
    }

    function removeDestination(uint256 chainId_, address module_) external onlyOwner {
        (bool exists, uint256 i) = _find(chainId_, module_);
        if (!exists) revert BadConfig();
        _destinations[i] = _destinations[_destinations.length - 1];
        _destinations.pop();
        emit DestinationRemoved(chainId_, module_);
    }

    function setOwner(address owner_) external onlyOwner {
        owner = owner_;
        emit OwnerSet(owner_);
    }

    /// @notice Settles any debt to the system contract from this contract's balance. Anyone may call it.
    function coverDebt() external {
        _coverDebt();
    }

    function destinations() external view returns (Destination[] memory) {
        return _destinations;
    }

    // ---------------------------------------------------------------- internals

    /// @dev Safe 1.3.0 puts the owner in the data (LOG1); 1.4.1 puts it in topic 1 (LOG2, no data).
    function _decodeSigner(LogRecord calldata log_) private pure returns (bool ok_, address signer_) {
        uint256 word;
        if (log_.opCode == 2 && log_.data.length == 0) word = log_.topic1;
        else if (log_.opCode == 1 && log_.data.length == 32) word = uint256(bytes32(log_.data));
        else return (false, address(0));
        if (word > type(uint160).max) return (false, address(0));
        // forge-lint: disable-next-line(unsafe-typecast) -- range checked on the line above.
        return (true, address(uint160(word)));
    }

    function _find(uint256 chainId_, address module_) private view returns (bool, uint256) {
        for (uint256 i; i < _destinations.length; ++i) {
            if (_destinations[i].chainId == chainId_ && _destinations[i].module == module_) return (true, i);
        }
        return (false, 0);
    }
}
