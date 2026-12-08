// SPDX-License-Identifier: BUSL-1.1
pragma solidity ^0.8.28;

import { AccessControl } from "../../contracts/access/AccessControl.sol";
import { AgentRiskManager } from "../../contracts/delegation/AgentRiskManager.sol";
import { Delegation } from "../../contracts/delegation/Delegation.sol";
import { IAgentRiskManager } from "../../contracts/interfaces/IAgentRiskManager.sol";
import { IDelegation } from "../../contracts/interfaces/IDelegation.sol";
import { IAccessControl as IOZAccessControl } from "@openzeppelin/contracts/access/IAccessControl.sol";
import { ERC1967Proxy } from "@openzeppelin/contracts/proxy/ERC1967/ERC1967Proxy.sol";
import { Test } from "forge-std/Test.sol";

/// @dev Agent risk manager tests: split control of LTV (dev multisig) and liquidation threshold (timelock).
/// Self-contained: deploys only access control, delegation and the manager, so no fork is needed.
contract AgentRiskManagerTest is Test {
    AccessControl accessControl;
    Delegation delegation;
    AgentRiskManager riskManager;

    address admin = makeAddr("access_control_admin");
    address devMultisig = makeAddr("dev_multisig");
    address timelock = makeAddr("timelock");
    address network = makeAddr("network");
    address agent = makeAddr("agent");

    function setUp() public {
        accessControl = AccessControl(_proxy(address(new AccessControl())));
        accessControl.initialize(admin);

        delegation = Delegation(_proxy(address(new Delegation())));
        delegation.initialize(address(accessControl), makeAddr("oracle"), 1 days);

        riskManager = AgentRiskManager(_proxy(address(new AgentRiskManager())));
        riskManager.initialize(address(accessControl), address(delegation));

        vm.startPrank(admin);
        accessControl.grantAccess(delegation.registerNetwork.selector, address(delegation), admin);
        accessControl.grantAccess(delegation.addAgent.selector, address(delegation), admin);
        // The manager is the only caller of modifyAgent
        accessControl.grantAccess(delegation.modifyAgent.selector, address(delegation), address(riskManager));
        accessControl.grantAccess(riskManager.setLtv.selector, address(riskManager), devMultisig);
        accessControl.grantAccess(riskManager.setLiquidationThreshold.selector, address(riskManager), timelock);

        delegation.registerNetwork(network);
        delegation.addAgent(agent, network, 0.5e27, 0.9e27);
        vm.stopPrank();
    }

    function _proxy(address _implementation) internal returns (address) {
        return address(new ERC1967Proxy(_implementation, ""));
    }

    /// @dev Expect the access control revert for a caller lacking a selector on a contract
    function _expectDenied(address _caller, bytes4 _selector, address _contract) internal {
        vm.expectRevert(
            abi.encodeWithSelector(
                IOZAccessControl.AccessControlUnauthorizedAccount.selector,
                _caller,
                accessControl.role(_selector, _contract)
            )
        );
    }

    function test_initialize() public {
        assertEq(riskManager.delegation(), address(delegation));

        vm.expectRevert();
        riskManager.initialize(address(accessControl), address(delegation));
    }

    function test_set_ltv() public {
        vm.expectEmit(true, false, false, true, address(riskManager));
        emit IAgentRiskManager.SetLtv(agent, 0.6e27);
        vm.prank(devMultisig);
        riskManager.setLtv(agent, 0.6e27);

        assertEq(delegation.ltv(agent), 0.6e27);
        assertEq(delegation.liquidationThreshold(agent), 0.9e27, "liquidation threshold unchanged");
    }

    function test_set_liquidation_threshold() public {
        vm.expectEmit(true, false, false, true, address(riskManager));
        emit IAgentRiskManager.SetLiquidationThreshold(agent, 0.8e27);
        vm.prank(timelock);
        riskManager.setLiquidationThreshold(agent, 0.8e27);

        assertEq(delegation.liquidationThreshold(agent), 0.8e27);
        assertEq(delegation.ltv(agent), 0.5e27, "ltv unchanged");
    }

    function test_set_ltv_access() public {
        address random = makeAddr("random");

        _expectDenied(timelock, riskManager.setLtv.selector, address(riskManager));
        vm.prank(timelock);
        riskManager.setLtv(agent, 0.6e27);

        _expectDenied(random, riskManager.setLtv.selector, address(riskManager));
        vm.prank(random);
        riskManager.setLtv(agent, 0.6e27);

        assertEq(delegation.ltv(agent), 0.5e27);
    }

    function test_set_liquidation_threshold_access() public {
        address random = makeAddr("random");

        _expectDenied(devMultisig, riskManager.setLiquidationThreshold.selector, address(riskManager));
        vm.prank(devMultisig);
        riskManager.setLiquidationThreshold(agent, 0.8e27);

        _expectDenied(random, riskManager.setLiquidationThreshold.selector, address(riskManager));
        vm.prank(random);
        riskManager.setLiquidationThreshold(agent, 0.8e27);

        assertEq(delegation.liquidationThreshold(agent), 0.9e27);
    }

    function test_modify_agent_only_through_manager() public {
        _expectDenied(devMultisig, delegation.modifyAgent.selector, address(delegation));
        vm.prank(devMultisig);
        delegation.modifyAgent(agent, 0.6e27, 0.95e27);

        _expectDenied(timelock, delegation.modifyAgent.selector, address(delegation));
        vm.prank(timelock);
        delegation.modifyAgent(agent, 0.6e27, 0.95e27);
    }

    function test_set_ltv_respects_buffer() public {
        uint256 buffer = delegation.ltvBuffer();

        // Highest LTV the current liquidation threshold allows
        vm.prank(devMultisig);
        riskManager.setLtv(agent, 0.9e27 - buffer);
        assertEq(delegation.ltv(agent), 0.9e27 - buffer);

        vm.prank(devMultisig);
        vm.expectRevert(IDelegation.LiquidationThresholdTooCloseToLtv.selector);
        riskManager.setLtv(agent, 0.9e27 - buffer + 1);
    }

    function test_set_liquidation_threshold_respects_bounds() public {
        uint256 buffer = delegation.ltvBuffer();

        vm.prank(timelock);
        vm.expectRevert(IDelegation.InvalidLiquidationThreshold.selector);
        riskManager.setLiquidationThreshold(agent, 1e27 + 1);

        vm.prank(timelock);
        vm.expectRevert(IDelegation.LiquidationThresholdTooCloseToLtv.selector);
        riskManager.setLiquidationThreshold(agent, 0.5e27 + buffer - 1);

        vm.prank(timelock);
        riskManager.setLiquidationThreshold(agent, 0.5e27 + buffer);
        assertEq(delegation.liquidationThreshold(agent), 0.5e27 + buffer);
    }

    function test_set_ltv_to_zero() public {
        vm.prank(devMultisig);
        riskManager.setLtv(agent, 0);

        assertEq(delegation.ltv(agent), 0);
        assertEq(delegation.liquidationThreshold(agent), 0.9e27);
    }

    function test_unknown_agent_reverts() public {
        address unknown = makeAddr("unknown_agent");

        vm.prank(devMultisig);
        vm.expectRevert(IDelegation.AgentDoesNotExist.selector);
        riskManager.setLtv(unknown, 0);

        vm.prank(timelock);
        vm.expectRevert(IDelegation.AgentDoesNotExist.selector);
        riskManager.setLiquidationThreshold(unknown, 0.9e27);
    }

    function test_upgrade_access() public {
        address newImplementation = address(new AgentRiskManager());

        _expectDenied(devMultisig, bytes4(0), address(riskManager));
        vm.prank(devMultisig);
        riskManager.upgradeToAndCall(newImplementation, "");

        vm.prank(admin);
        accessControl.grantAccess(bytes4(0), address(riskManager), timelock);

        vm.prank(timelock);
        riskManager.upgradeToAndCall(newImplementation, "");
        assertEq(riskManager.delegation(), address(delegation));
    }
}
