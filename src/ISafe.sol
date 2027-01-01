// SPDX-License-Identifier: MIT
pragma solidity 0.8.30;

/// @notice The four Safe functions the module needs. Same signatures in Safe 1.3.0 and 1.4.1.
interface ISafe {
    function getOwners() external view returns (address[] memory);
    function getThreshold() external view returns (uint256);
    function removeOwner(address prevOwner, address owner, uint256 threshold) external;
    /// @param operation 0 = call, 1 = delegatecall (an enum in the Safe, a uint8 in the ABI).
    function execTransactionFromModule(address to, uint256 value, bytes calldata data, uint8 operation)
        external
        returns (bool success);
}
