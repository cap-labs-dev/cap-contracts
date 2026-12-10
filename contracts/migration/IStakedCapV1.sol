// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.36;

/// @title IStakedCapV1
/// @author kexley, Cap Labs
/// @notice Interface for the valuation and release surface of v1 stcUSD
interface IStakedCapV1 {
    /// @notice Get the assets backing the shares
    /// @dev `storedTotal - lockedProfit()`: profit still releasing, or not yet notified, is left out.
    /// @return total The total assets, in cUSD units (18 decimals)
    function totalAssets() external view returns (uint256 total);

    /// @notice Start releasing any cUSD received since the last notify
    function notify() external;

    /// @notice Get when the current release started
    /// @return timestamp The last notify timestamp
    function lastNotify() external view returns (uint256 timestamp);

    /// @notice Get how long a release takes
    /// @return duration The release duration in seconds
    function lockDuration() external view returns (uint256 duration);
}
