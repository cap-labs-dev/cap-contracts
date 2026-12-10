// SPDX-License-Identifier: MIT
pragma solidity 0.8.36;

import { FeeReceiverV1Upgrade } from "../../../contracts/migration/FeeReceiverV1Upgrade.sol";
import { IFeeReceiverV1 } from "../../../contracts/migration/IFeeReceiverV1.sol";
import { BaseTest } from "../../shared/BaseTest.sol";
import { MockERC20 } from "../../shared/mocks/MockERC20.sol";
import { UUPSUpgradeable } from "@openzeppelin/contracts-upgradeable/proxy/utils/UUPSUpgradeable.sol";

/// @dev v1 AccessControl's check, reduced to one allow-listed caller
contract AccessControlV1 {
    address public allowed;

    function allow(address caller) external {
        allowed = caller;
    }

    function checkAccess(bytes4, address, address caller) external view returns (bool) {
        return caller == allowed;
    }
}

/// @dev v1 stcUSD's release surface
contract StakedCapV1 {
    uint256 public lastNotify;
    uint256 public lockDuration = 1 days;
    uint256 public notified;

    function notify() external {
        lastNotify = block.timestamp;
        ++notified;
    }
}

/// @notice The upgrade adds the getter the migrator checks while keeping v1's storage and behaviour
contract FeeReceiverV1UpgradeTest is BaseTest {
    bytes32 internal constant FEE_RECEIVER_STORAGE = 0x22a89b069b09957a754cd7ed12b4d4d4fefa3dc957ead0f6120654eb51bf3900;
    bytes32 internal constant ACCESS_STORAGE = 0xb413d65cb88f23816c329284a0d3eb15a99df7963ab7402ade4c5da22bff6b00;

    AccessControlV1 internal accessControl;
    MockERC20 internal cusd;
    StakedCapV1 internal staked;
    IFeeReceiverV1 internal receiver;

    function setUp() public {
        accessControl = new AccessControlV1();
        accessControl.allow(address(this));
        cusd = new MockERC20("Cap USD", "cUSD", 18);
        staked = new StakedCapV1();
        // the proxy needs a call to deploy; a view stands in for the initializer the live proxy already ran
        receiver = IFeeReceiverV1(
            _deployProxy(address(new FeeReceiverV1Upgrade()), abi.encodeCall(IFeeReceiverV1.stakedCapToken, ()))
        );

        // what the live v1 proxy already holds
        vm.store(address(receiver), ACCESS_STORAGE, bytes32(uint256(uint160(address(accessControl)))));
        vm.store(address(receiver), FEE_RECEIVER_STORAGE, bytes32(uint256(uint160(address(cusd)))));
        vm.store(
            address(receiver), bytes32(uint256(FEE_RECEIVER_STORAGE) + 1), bytes32(uint256(uint160(address(staked))))
        );
    }

    function test_stakedCapToken_readsV1Storage() public {
        assertEq(receiver.stakedCapToken(), address(staked));

        address migrator = makeAddr("migrator");
        vm.expectEmit(address(receiver));
        emit IFeeReceiverV1.StakedCapTokenSet(migrator);
        receiver.setStakedCapToken(migrator);
        assertEq(receiver.stakedCapToken(), migrator);
    }

    function test_distribute_sendsToTheStakedTokenAndNotifies() public {
        cusd.mint(address(receiver), 100e18);
        vm.warp(2 days);
        receiver.distribute();
        assertEq(cusd.balanceOf(address(staked)), 100e18);
        assertEq(staked.notified(), 1);
    }

    function test_settersAndUpgrade_checkV1Access() public {
        address stranger = makeAddr("stranger");
        vm.startPrank(stranger);
        vm.expectRevert(IFeeReceiverV1.AccessDenied.selector);
        receiver.setStakedCapToken(stranger);
        vm.expectRevert(IFeeReceiverV1.AccessDenied.selector);
        receiver.setProtocolFeeReceiver(stranger);
        address implementation = address(new FeeReceiverV1Upgrade());
        vm.expectRevert(IFeeReceiverV1.AccessDenied.selector);
        UUPSUpgradeable(address(receiver)).upgradeToAndCall(implementation, "");
        vm.stopPrank();

        vm.expectRevert(IFeeReceiverV1.ZeroAddressNotValid.selector);
        receiver.setStakedCapToken(address(0));
    }
}
