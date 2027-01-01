// SPDX-License-Identifier: MIT
pragma solidity 0.8.30;

import {Script, console} from "forge-std/Script.sol";
import {IPayable} from "@reactive/src/interfaces/IPayable.sol";
import {ISafe} from "../src/ISafe.sol";
import {OffboardModule} from "../src/OffboardModule.sol";
import {OffboardReactive} from "../src/OffboardReactive.sol";

/// @notice The rest of the Safe 1.4.1 functions the deploy flow uses.
interface ISafeTx is ISafe {
    function setup(
        address[] calldata owners,
        uint256 threshold,
        address to,
        bytes calldata data,
        address fallbackHandler,
        address paymentToken,
        uint256 payment,
        address payable paymentReceiver
    ) external;
    function execTransaction(
        address to,
        uint256 value,
        bytes calldata data,
        uint8 operation,
        uint256 safeTxGas,
        uint256 baseGas,
        uint256 gasPrice,
        address gasToken,
        address payable refundReceiver,
        bytes memory signatures
    ) external payable returns (bool);
    function getTransactionHash(
        address to,
        uint256 value,
        bytes calldata data,
        uint8 operation,
        uint256 safeTxGas,
        uint256 baseGas,
        uint256 gasPrice,
        address gasToken,
        address refundReceiver,
        uint256 nonce
    ) external view returns (bytes32);
    function nonce() external view returns (uint256);
    function enableModule(address module) external;
}

interface ISafeProxyFactory {
    function createProxyWithNonce(address singleton, bytes memory initializer, uint256 saltNonce)
        external
        returns (address);
}

interface IDepositTo {
    function depositTo(address contract_) external payable;
}

/// @notice The deploy flow, one function per step: see tools/rehearse.sh for the commands and their order.
///         Home Safe on Base, destination Safe on Unichain, OffboardReactive on Reactive mainnet. The environment
///         variables HOME_CHAIN and DEST_CHAIN (8453 or 130) change that, for example to Unichain and Base.
/// @dev Keys: PRIVATE_KEY (sends the transactions) and SIGNER_KEYS (comma list, signs Safe transactions) from the
///      environment, or forge's own `--account NAME` keystores plus `--sender ADDRESS`. Never from a file here.
contract Offboard is Script {
    uint256 internal immutable HOME_CHAIN = vm.envOr("HOME_CHAIN", uint256(8453));
    uint256 internal immutable DEST_CHAIN = vm.envOr("DEST_CHAIN", uint256(130));
    uint256 internal constant REACTIVE = 1597;

    /// @dev Callback proxies, from https://dev.reactive.network/origins-and-destinations (2026-12-27).
    address internal constant BASE_PROXY = 0xCc780DdE33f56f55dE778D42c930959374a4a068;
    address internal constant UNICHAIN_PROXY = 0x754120EC7a6eF81E4c5c835AA603C63Da64693E6;

    /// @dev Canonical Safe 1.4.1 addresses and code hashes, the same on both chains, from
    ///      https://github.com/safe-global/safe-deployments/tree/main/src/assets/v1.4.1 (2026-12-22).
    address internal constant SAFE_L2 = 0x29fcB43b46531BcA003ddC8FCB67FFE91900C762;
    bytes32 internal constant SAFE_L2_HASH = 0xb1f926978a0f44a2c0ec8fe822418ae969bd8c3f18d61e5103100339894f81ff;
    address internal constant FACTORY = 0x4e1DCf7AD4e460CfD30791CCC4F9c8a4f820ec67;
    bytes32 internal constant FACTORY_HASH = 0x50c3cdc4074750a7a974204a716c999edd37482f907608d960b2b025ee0b3317;
    address internal constant HANDLER = 0xfd0732Dc9E303f09fCEf3a7388Ad10A83459Ec99;
    bytes32 internal constant HANDLER_HASH = 0x7c6007a5d711cea8dfd5d91f5940ec29c7f200fe511eb1fc1397b367af3c42f9;

    /// @dev 2027-01-01 00:00 UTC. A reactive contract deployed earlier can't enter the January round.
    uint256 internal constant NOT_BEFORE = 1798761600;

    // ------------------------------------------------------------ steps

    /// @notice Home chain and destination chain: a Safe with `owners_`.
    function createSafe(address[] calldata owners_, uint256 threshold_, uint256 saltNonce_) external {
        require(block.chainid == HOME_CHAIN || block.chainid == DEST_CHAIN, "run on the home or destination chain");
        require(SAFE_L2.codehash == SAFE_L2_HASH, "SafeL2 1.4.1: unexpected code");
        require(FACTORY.codehash == FACTORY_HASH, "SafeProxyFactory 1.4.1: unexpected code");
        require(HANDLER.codehash == HANDLER_HASH, "CompatibilityFallbackHandler 1.4.1: unexpected code");
        bytes memory init = abi.encodeCall(
            ISafeTx.setup, (owners_, threshold_, address(0), "", HANDLER, address(0), 0, payable(address(0)))
        );
        _begin();
        address safe = ISafeProxyFactory(FACTORY).createProxyWithNonce(SAFE_L2, init, saltNonce_);
        vm.stopBroadcast();
        console.log("SAFE=%s", safe);
    }

    /// @notice Reactive mainnet: the reactive contract, holding `fund_` wei of REACT for its own fees.
    function deployReactive(address homeSafe_, uint256 fund_) external {
        require(block.chainid == REACTIVE, "run on Reactive mainnet");
        _begin();
        OffboardReactive rx = new OffboardReactive{value: fund_}(HOME_CHAIN, homeSafe_);
        vm.stopBroadcast();
        console.log("REACTIVE=%s", address(rx));
    }

    /// @notice Destination chain: the module for one Safe, with `fund_` wei deposited at the callback proxy for callbacks.
    function deployModule(address reactive_, address safe_, uint256 fund_) external {
        require(block.chainid == DEST_CHAIN, "run on the destination chain");
        require(DEST_CHAIN == 8453 || DEST_CHAIN == 130, "no callback proxy known for this chain");
        address proxy = DEST_CHAIN == 8453 ? BASE_PROXY : UNICHAIN_PROXY;
        _begin();
        OffboardModule m = new OffboardModule(IPayable(payable(proxy)), reactive_, ISafe(safe_));
        if (fund_ != 0) IDepositTo(proxy).depositTo{value: fund_}(address(m));
        vm.stopBroadcast();
        console.log("MODULE=%s", address(m));
    }

    /// @notice Destination chain: two Safe transactions signed by the owners. The floor first, then the module.
    function attach(address module_, uint256 floor_) external {
        require(block.chainid == DEST_CHAIN, "run on the destination chain");
        ISafeTx safe = ISafeTx(address(OffboardModule(payable(module_)).SAFE()));
        require(floor_ >= safe.getThreshold(), "floor below the Safe's threshold: the home quorum could take it over");
        _begin();
        _safeTx(safe, module_, abi.encodeCall(OffboardModule.setFloor, (floor_)));
        _safeTx(safe, address(safe), abi.encodeCall(ISafeTx.enableModule, (module_)));
        vm.stopBroadcast();
    }

    /// @notice Reactive mainnet: tells the reactive contract about the module. Sender must be its owner.
    function addDestination(address reactive_, address module_) external {
        require(block.chainid == REACTIVE, "run on Reactive mainnet");
        _begin();
        OffboardReactive(payable(reactive_)).addDestination(DEST_CHAIN, module_);
        vm.stopBroadcast();
    }

    /// @notice Home chain: removes `signer_` from the home Safe. This is the event everything reacts to.
    function removeSigner(address safe_, address signer_) external {
        require(block.chainid == HOME_CHAIN, "run on the home chain");
        ISafeTx safe = ISafeTx(safe_);
        address[] memory owners = safe.getOwners();
        address prev = address(0x1);
        uint256 i;
        while (i < owners.length && owners[i] != signer_) prev = owners[i++];
        require(i < owners.length, "not an owner of the home Safe");
        uint256 threshold = safe.getThreshold();
        if (threshold > owners.length - 1) threshold = owners.length - 1;
        _begin();
        _safeTx(safe, safe_, abi.encodeCall(ISafe.removeOwner, (prev, signer_, threshold)));
        vm.stopBroadcast();
    }

    // ------------------------------------------------------------ internals

    function _begin() internal {
        require(block.timestamp >= NOT_BEFORE, "nothing may be deployed before 2027-01-01 UTC");
        uint256 key = vm.envOr("PRIVATE_KEY", uint256(0));
        address sender = key == 0 ? msg.sender : vm.rememberKey(key);
        require(sender != DEFAULT_SENDER, "set PRIVATE_KEY, or --account and --sender");
        vm.startBroadcast(sender);
    }

    /// @dev Runs one Safe transaction, signed by its owners.
    function _safeTx(ISafeTx safe_, address to_, bytes memory data_) internal {
        uint256 nonce = safe_.nonce();
        bytes memory sigs =
            _sign(safe_, safe_.getTransactionHash(to_, 0, data_, 0, 0, 0, 0, address(0), address(0), nonce));
        require(
            safe_.execTransaction(to_, 0, data_, 0, 0, 0, 0, address(0), payable(address(0)), sigs), "Safe tx failed"
        );
    }

    /// @dev Signs with as many of the available owner keys as the threshold asks for, in ascending address order.
    function _sign(ISafeTx safe_, bytes32 hash_) internal returns (bytes memory sigs_) {
        uint256[] memory keys = vm.envOr("SIGNER_KEYS", ",", new uint256[](0));
        for (uint256 i; i < keys.length; ++i) {
            vm.rememberKey(keys[i]);
        }
        address[] memory have = vm.getWallets();
        address[] memory owners = safe_.getOwners();
        address last;
        for (uint256 need = safe_.getThreshold(); need != 0; --need) {
            address next = address(type(uint160).max);
            for (uint256 i; i < owners.length; ++i) {
                if (owners[i] > last && owners[i] < next && _in(have, owners[i])) next = owners[i];
            }
            require(next != address(type(uint160).max), "not enough owner keys to reach the Safe's threshold");
            (uint8 v, bytes32 r, bytes32 s) = vm.sign(next, hash_);
            sigs_ = abi.encodePacked(sigs_, r, s, v);
            last = next;
        }
    }

    function _in(address[] memory list_, address a_) private pure returns (bool) {
        for (uint256 i; i < list_.length; ++i) {
            if (list_[i] == a_) return true;
        }
        return false;
    }
}
