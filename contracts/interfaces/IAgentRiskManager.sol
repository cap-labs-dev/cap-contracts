// SPDX-License-Identifier: BUSL-1.1
pragma solidity ^0.8.28;

/// @title IAgentRiskManager
/// @author kexley, Cap Labs
/// @notice Interface for the manager that splits control of an agent's LTV and liquidation threshold
interface IAgentRiskManager {
    /// @dev AgentRiskManager storage
    /// @param delegation Delegation address
    struct AgentRiskManagerStorage {
        address delegation;
    }

    /// @notice Emitted when the LTV of an agent is set
    /// @param agent Agent address
    /// @param ltv New LTV
    event SetLtv(address indexed agent, uint256 ltv);

    /// @notice Emitted when the liquidation threshold of an agent is set
    /// @param agent Agent address
    /// @param liquidationThreshold New liquidation threshold
    event SetLiquidationThreshold(address indexed agent, uint256 liquidationThreshold);

    /// @notice Initialize the agent risk manager
    /// @param _accessControl Access control address
    /// @param _delegation Delegation address
    function initialize(address _accessControl, address _delegation) external;

    /// @notice Set the LTV of an agent, leaving its liquidation threshold unchanged
    /// @dev Bounds are enforced by the delegation: the liquidation threshold must stay at or above the new LTV
    /// plus the LTV buffer, unless the LTV is set to zero
    /// @param _agent Agent address
    /// @param _ltv New LTV, in ray (1e27 = 100%)
    function setLtv(address _agent, uint256 _ltv) external;

    /// @notice Set the liquidation threshold of an agent, leaving its LTV unchanged
    /// @dev Bounds are enforced by the delegation: the liquidation threshold cannot exceed 100% and must stay at
    /// or above the LTV plus the LTV buffer, unless the LTV is zero
    /// @param _agent Agent address
    /// @param _liquidationThreshold New liquidation threshold, in ray (1e27 = 100%)
    function setLiquidationThreshold(address _agent, uint256 _liquidationThreshold) external;

    /// @notice Get the delegation address
    /// @return delegationAddress Delegation address
    function delegation() external view returns (address delegationAddress);
}
