// SPDX-License-Identifier: BUSL-1.1
pragma solidity ^0.8.28;

import { Access } from "../access/Access.sol";
import { IAgentRiskManager } from "../interfaces/IAgentRiskManager.sol";
import { IDelegation } from "../interfaces/IDelegation.sol";
import { AgentRiskManagerStorageUtils } from "../storage/AgentRiskManagerStorageUtils.sol";
import { UUPSUpgradeable } from "@openzeppelin/contracts-upgradeable/proxy/utils/UUPSUpgradeable.sol";

/// @title AgentRiskManager
/// @author kexley, Cap Labs
/// @notice Manages the LTV and liquidation threshold of agents with separate permissions for each
/// @dev The delegation only exposes `modifyAgent`, which sets both values under a single permission. This contract
/// should be the only holder of that permission so the two values can be controlled by different parties: the LTV
/// by the dev multisig and the liquidation threshold by the timelock.
contract AgentRiskManager is IAgentRiskManager, UUPSUpgradeable, Access, AgentRiskManagerStorageUtils {
    /// @custom:oz-upgrades-unsafe-allow constructor
    constructor() {
        _disableInitializers();
    }

    /// @inheritdoc IAgentRiskManager
    function initialize(address _accessControl, address _delegation) external initializer {
        __Access_init(_accessControl);
        __UUPSUpgradeable_init();
        getAgentRiskManagerStorage().delegation = _delegation;
    }

    /// @inheritdoc IAgentRiskManager
    function setLtv(address _agent, uint256 _ltv) external checkAccess(this.setLtv.selector) {
        IDelegation _delegation = IDelegation(getAgentRiskManagerStorage().delegation);
        _delegation.modifyAgent(_agent, _ltv, _delegation.liquidationThreshold(_agent));
        emit SetLtv(_agent, _ltv);
    }

    /// @inheritdoc IAgentRiskManager
    function setLiquidationThreshold(address _agent, uint256 _liquidationThreshold)
        external
        checkAccess(this.setLiquidationThreshold.selector)
    {
        IDelegation _delegation = IDelegation(getAgentRiskManagerStorage().delegation);
        _delegation.modifyAgent(_agent, _delegation.ltv(_agent), _liquidationThreshold);
        emit SetLiquidationThreshold(_agent, _liquidationThreshold);
    }

    /// @inheritdoc IAgentRiskManager
    function delegation() external view returns (address delegationAddress) {
        delegationAddress = getAgentRiskManagerStorage().delegation;
    }

    /// @inheritdoc UUPSUpgradeable
    function _authorizeUpgrade(address) internal override checkAccess(bytes4(0)) { }
}
