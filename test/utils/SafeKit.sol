// SPDX-License-Identifier: MIT
pragma solidity 0.8.30;

import {ISafe} from "../../src/ISafe.sol";
import {OmniSim} from "./OmniSim.sol";

interface ISafeFull is ISafe {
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
    function isOwner(address owner) external view returns (bool);
    function enableModule(address module) external;
    function disableModule(address prevModule, address module) external;
    function addOwnerWithThreshold(address owner, uint256 threshold) external;
    function swapOwner(address prevOwner, address oldOwner, address newOwner) external;
    function VERSION() external view returns (string memory);
}

/// @notice Deploys real Safes (1.3.0 and 1.4.1) behind their own proxies and runs properly signed Safe transactions.
abstract contract SafeKit is OmniSim {
    address internal constant SENTINEL = address(0x1);

    address internal singleton130;
    address internal singleton141;
    mapping(address signer => uint256 key) internal keyOf;

    function _deploySingletons() internal {
        singleton130 = deployCode("GnosisSafe.sol:GnosisSafe");
        singleton141 = deployCode("Safe.sol:Safe");
    }

    function _signer(string memory name_) internal returns (address a_) {
        uint256 k;
        (a_, k) = makeAddrAndKey(name_);
        keyOf[a_] = k;
    }

    function _newSafe(bool v141_, address[] memory owners_, uint256 threshold_) internal returns (ISafeFull s_) {
        s_ = ISafeFull(
            v141_
                ? deployCode("SafeProxy.sol:SafeProxy", abi.encode(singleton141))
                : deployCode("GnosisSafeProxy.sol:GnosisSafeProxy", abi.encode(singleton130))
        );
        s_.setup(owners_, threshold_, address(0), "", address(0), address(0), 0, payable(0));
        assertEq(s_.VERSION(), v141_ ? "1.4.1" : "1.3.0");
    }

    /// @dev A Safe transaction signed by the first `threshold` current owners, in ascending address order.
    function _safeTx(ISafeFull s_, address to_, bytes memory data_) internal {
        bytes memory sigs = _signatures(s_, _txHash(s_, to_, data_));
        assertTrue(s_.execTransaction(to_, 0, data_, 0, 0, 0, 0, address(0), payable(0), sigs), "safe tx failed");
    }

    function _txHash(ISafeFull s_, address to_, bytes memory data_) internal view returns (bytes32) {
        uint256 nonce = s_.nonce();
        return s_.getTransactionHash(to_, 0, data_, 0, 0, 0, 0, address(0), address(0), nonce);
    }

    function _signatures(ISafeFull s_, bytes32 hash_) private view returns (bytes memory sigs_) {
        address[] memory o = s_.getOwners();
        for (uint256 i; i < o.length; ++i) {
            for (uint256 j = i + 1; j < o.length; ++j) {
                if (o[j] < o[i]) (o[i], o[j]) = (o[j], o[i]);
            }
        }
        uint256 n = s_.getThreshold();
        for (uint256 i; i < n; ++i) {
            sigs_ = bytes.concat(sigs_, _sign(o[i], hash_));
        }
    }

    function _sign(address signer_, bytes32 hash_) internal view returns (bytes memory) {
        (uint8 v, bytes32 r, bytes32 s) = vm.sign(keyOf[signer_], hash_);
        return abi.encodePacked(r, s, v);
    }

    function _prevOf(ISafeFull s_, address owner_) internal view returns (address prev_) {
        address[] memory o = s_.getOwners();
        prev_ = SENTINEL;
        for (uint256 i; i < o.length && o[i] != owner_; ++i) {
            prev_ = o[i];
        }
    }

    function _removeOwner(ISafeFull s_, address owner_, uint256 threshold_) internal {
        _safeTx(s_, address(s_), abi.encodeCall(ISafe.removeOwner, (_prevOf(s_, owner_), owner_, threshold_)));
    }

    function _addOwner(ISafeFull s_, address owner_) internal {
        _safeTx(s_, address(s_), abi.encodeCall(ISafeFull.addOwnerWithThreshold, (owner_, s_.getThreshold())));
    }
}
