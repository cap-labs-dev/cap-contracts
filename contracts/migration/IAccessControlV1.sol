// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.36;

/// @title IAccessControlV1
/// @author kexley, Cap Labs
/// @notice Interface for the permission check of the v1 AccessControl
interface IAccessControlV1 {
    /// @notice Check whether `caller` may run `selector` on `target`
    /// @param selector The function selector
    /// @param target The contract holding the function
    /// @param caller The account to check
    /// @return hasAccess True if the call is allowed
    function checkAccess(bytes4 selector, address target, address caller) external view returns (bool hasAccess);
}
