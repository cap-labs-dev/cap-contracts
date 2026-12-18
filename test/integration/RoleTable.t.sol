// SPDX-License-Identifier: MIT
pragma solidity 0.8.36;

import { Registry } from "../../contracts/cap/Registry.sol";
import { IBaseMarket } from "../../contracts/interfaces/IBaseMarket.sol";
import { IBeaconFactory } from "../../contracts/interfaces/IBeaconFactory.sol";
import { IFixedMarket } from "../../contracts/interfaces/IFixedMarket.sol";
import { IFloatingMarket } from "../../contracts/interfaces/IFloatingMarket.sol";
import { IInterestRateModel } from "../../contracts/interfaces/IInterestRateModel.sol";
import { IOracle } from "../../contracts/interfaces/IOracle.sol";
import { IRegistry } from "../../contracts/interfaces/IRegistry.sol";
import { IStablecoin } from "../../contracts/interfaces/IStablecoin.sol";
import { ITranche } from "../../contracts/interfaces/ITranche.sol";
import { IUnderwriter } from "../../contracts/interfaces/IUnderwriter.sol";
import { CapRoles } from "../../contracts/utils/CapRoles.sol";
import { CapDeployer } from "../shared/CapDeployer.sol";
import { UUPSUpgradeable } from "@openzeppelin/contracts-upgradeable/proxy/utils/UUPSUpgradeable.sol";
import { IAccessManaged } from "@openzeppelin/contracts/access/manager/IAccessManaged.sol";
import { IAccessManager } from "@openzeppelin/contracts/access/manager/IAccessManager.sol";
import { IERC4626 } from "@openzeppelin/contracts/interfaces/IERC4626.sol";

/// @notice Pins the role that every gated selector is wired to on a freshly deployed instance.
///
/// This exists because AccessManager returns role 0 for a selector nobody configured, and
/// {CapRoles-ADMIN} is 0. A forgotten selector and one deliberately held at ADMIN are therefore
/// indistinguishable from storage, so reading the wiring code is the only way to tell them apart.
/// Seventeen selectors had reached ADMIN by omission: every UUPS `upgradeToAndCall`, borrow /
/// borrowMore / extend before {IBaseMarket-setBorrowerRole}, and the seven underwriter capital
/// selectors before {IUnderwriter-setAllocatorRole} / {IUnderwriter-setDepositorRole}. The post-
/// setter tables could not see that window. Birth-state tests and explicit ADMIN upgrades close it.
///
/// Covers every gated selector in the protocol, across per-market instances and the shared
/// infrastructure, including the closed roles assigned at create. The table is a snapshot and
/// does not discover new selectors by itself. What it does do is make the intended role explicit
/// for each one, so a selector that is later rewired, or a new instance wired differently from
/// the last, fails here.
contract RoleTableTest is CapDeployer {
    /// @dev AccessManager's open role, used where a selector is deliberately callable by anyone
    uint64 internal constant PUBLIC_ROLE = type(uint64).max;

    function setUp() public {
        _deployCap();
    }

    function _expectRole(address target, bytes4 selector, uint64 expected, string memory what) internal view {
        assertEq(accessManager.getTargetFunctionRole(target, selector), expected, what);
    }

    /// @dev Borrow selectors must be a closed child of the owner, never ADMIN-by-omission.
    function _assertClosedBorrowerRole(address market, uint64 ownerRole) internal view {
        uint64 borrowerRole = accessManager.getTargetFunctionRole(market, IFloatingMarket.borrow.selector);
        assertTrue(borrowerRole != 0 && borrowerRole != CapRoles.ADMIN, "borrow is not ADMIN by omission");
        _expectRole(market, IFixedMarket.borrow.selector, borrowerRole, "fixed borrow");
        _expectRole(market, IFixedMarket.borrowMore.selector, borrowerRole, "borrowMore");
        _expectRole(market, IFixedMarket.extend.selector, borrowerRole, "extend");
        assertEq(accessManager.getRoleAdmin(borrowerRole), ownerRole, "owner administers the closed borrower role");
        (bool ownerHolds,) = accessManager.hasRole(borrowerRole, defaultMarketOwner);
        assertFalse(ownerHolds, "closed until the owner admits a borrower");
    }

    function _assertAdminUpgrade(address target, string memory what) internal view {
        _expectRole(target, UUPSUpgradeable.upgradeToAndCall.selector, CapRoles.ADMIN, what);
    }

    function test_floatingMarketRoleTable() public {
        (address market, address[] memory tranches) =
            _createMarket("roles", defaultMarketOwner, defaultBorrower, capConfig.defaultTrancheWeights);
        uint64 ownerRole = _operatorRoleOf(defaultMarketOwner);
        uint64 borrowerRole = _operatorRoleOf(defaultBorrower);
        assertTrue(ownerRole != 0 && borrowerRole != 0, "operator roles must not collide with ADMIN");

        // the market owner tunes its own market's risk, pricing and tranche weights
        _expectRole(market, IBaseMarket.setLoanToValue.selector, ownerRole, "setLoanToValue");
        _expectRole(market, IBaseMarket.setTrancheWeights.selector, ownerRole, "setTrancheWeights");
        _expectRole(market, IBaseMarket.setUnderwriterRate.selector, ownerRole, "setUnderwriterRate");
        _expectRole(market, IBaseMarket.createTranche.selector, ownerRole, "createTranche");
        _expectRole(market, IBaseMarket.removeTranche.selector, ownerRole, "removeTranche");
        _expectRole(market, IBaseMarket.setOwnerRole.selector, ownerRole, "setOwnerRole");
        _expectRole(market, IBaseMarket.setTranches.selector, CapRoles.REGISTRY, "setTranches");

        // only the designated borrower can draw credit
        _expectRole(market, IFloatingMarket.borrow.selector, borrowerRole, "borrow");

        // governance owns the parameters that bound every market
        _expectRole(market, IBaseMarket.setTargetHealth.selector, CapRoles.GOVERNOR, "setTargetHealth");
        _expectRole(market, IBaseMarket.setMarketMultiplier.selector, CapRoles.GOVERNOR, "setMarketMultiplier");

        // the guardian tightens risk and recognises losses
        _expectRole(market, IBaseMarket.setBuffer.selector, CapRoles.GUARDIAN, "setBuffer");
        _expectRole(market, IFloatingMarket.writeOff.selector, CapRoles.GUARDIAN, "writeOff");
        _expectRole(market, IBaseMarket.increaseDefaultedDebt.selector, CapRoles.GUARDIAN, "increaseDefaultedDebt");
        _expectRole(market, IBaseMarket.decreaseDefaultedDebt.selector, CapRoles.GUARDIAN, "decreaseDefaultedDebt");

        _expectRole(market, IFloatingMarket.liquidate.selector, CapRoles.LIQUIDATOR, "liquidate");

        // markets, and only markets, drive the rate model and slash their tranches
        _expectRole(
            address(irm), IInterestRateModel.updateUnderwriterRate.selector, CapRoles.MARKET, "irm underwriter rate"
        );
        (bool isMarket,) = accessManager.hasRole(CapRoles.MARKET, market);
        assertTrue(isMarket, "market holds MARKET");
        (bool isWhitelisted,) = accessManager.hasRole(CapRoles.WHITELISTED, market);
        assertFalse(isWhitelisted, "market is not a user launcher");

        _assertTrancheRoleTable(tranches[0], ownerRole);
    }

    /// @dev {Registry-createFloatingMarket} used to leave borrow unwired. AccessManager reports
    /// that as ADMIN, and the post-{IBaseMarket-setBorrowerRole} table could not see it.
    function test_createMarket_borrowStartsClosedNotAdmin() public {
        (address market,) = registry.createFloatingMarket(
            _uniformAssets(2), capConfig.defaultTrancheWeights, "birth-borrow", _operatorRoleOf(defaultMarketOwner)
        );
        _assertClosedBorrowerRole(market, _operatorRoleOf(defaultMarketOwner));
    }

    function test_fixedMarketRoleTable() public {
        (address market, address[] memory tranches) =
            _createFixedMarket("fixed-roles", defaultMarketOwner, defaultBorrower, capConfig.defaultTrancheWeights);
        uint64 ownerRole = _operatorRoleOf(defaultMarketOwner);
        uint64 borrowerRole = _operatorRoleOf(defaultBorrower);

        _expectRole(market, IFixedMarket.borrow.selector, borrowerRole, "fixed borrow");
        _expectRole(market, IFixedMarket.borrowMore.selector, borrowerRole, "borrowMore");
        _expectRole(market, IFixedMarket.extend.selector, borrowerRole, "extend");
        // rolling an overdue loan is routine and must not wait on the owner, but it raises debt,
        // so it sits with the keeper rather than with the borrower
        _expectRole(market, IFixedMarket.extendAdmin.selector, CapRoles.KEEPER, "extendAdmin");
        _expectRole(market, IFixedMarket.setTermLimits.selector, CapRoles.GOVERNOR, "setTermLimits");
        _expectRole(market, IFixedMarket.liquidate.selector, CapRoles.LIQUIDATOR, "fixed liquidate");
        _expectRole(market, IFixedMarket.writeOff.selector, CapRoles.GUARDIAN, "fixed writeOff");

        _assertTrancheRoleTable(tranches[0], ownerRole);
    }

    /// @dev Same birth-state gate as the floating market: fixed borrow / borrowMore / extend
    /// must not sit at ADMIN between create and {IBaseMarket-setBorrowerRole}.
    function test_createFixedMarket_borrowStartsClosedNotAdmin() public {
        (address market,) = registry.createFixedMarket(
            _uniformAssets(2),
            capConfig.defaultTrancheWeights,
            "birth-fixed-borrow",
            _operatorRoleOf(defaultMarketOwner),
            capConfig.defaultMaximumTermLimit,
            capConfig.defaultMinimumTermLimit,
            capConfig.defaultGrace
        );
        _assertClosedBorrowerRole(market, _operatorRoleOf(defaultMarketOwner));
    }

    function test_whitelistedUserCanCreateChildRoles() public {
        address user = makeAddr("whitelistedUser");
        address member = makeAddr("groupMember");
        accessManager.grantRole(CapRoles.WHITELISTED, user, 0);

        address[][] memory members = new address[][](1);
        members[0] = new address[](1);
        members[0][0] = member;

        vm.prank(user);
        uint64 roleId = registry.createChildRoles(CapRoles.GOVERNOR, members)[0];

        assertTrue(registry.isOperatorRole(roleId));
        (bool holdsRole,) = accessManager.hasRole(roleId, member);
        assertTrue(holdsRole);
    }

    function test_createChildRoles_registersAndGrantsTheRole() public {
        address operator = makeAddr("operator");
        uint64 roleId = _assignOperator(operator);

        assertTrue(registry.isOperatorRole(roleId));
        (bool holdsRole,) = accessManager.hasRole(roleId, operator);
        assertTrue(holdsRole);
    }

    function test_createChildRoles_createsAndSeedsABatch() public {
        address first = makeAddr("firstChildMember");
        address second = makeAddr("secondChildMember");
        address coMember = makeAddr("secondChildCoMember");
        uint64 parentRole = _operatorRoleOf(defaultMarketOwner);

        address[][] memory members = new address[][](2);
        members[0] = new address[](1);
        members[0][0] = first;
        members[1] = new address[](2);
        members[1][0] = second;
        members[1][1] = coMember;

        uint64[] memory roleIds = registry.createChildRoles(parentRole, members);

        assertEq(roleIds.length, 2);
        assertEq(roleIds[1], roleIds[0] + 1);
        for (uint256 i; i < roleIds.length; ++i) {
            assertTrue(registry.isOperatorRole(roleIds[i]));
            assertEq(accessManager.getRoleAdmin(roleIds[i]), parentRole);
        }
        (bool firstHoldsRole,) = accessManager.hasRole(roleIds[0], first);
        (bool secondHoldsRole,) = accessManager.hasRole(roleIds[1], second);
        (bool coMemberHoldsRole,) = accessManager.hasRole(roleIds[1], coMember);
        assertTrue(firstHoldsRole && secondHoldsRole && coMemberHoldsRole);
    }

    function test_createChildRoles_rejectsPublicParentRole() public {
        vm.expectRevert(IRegistry.PublicRole.selector);
        registry.createChildRoles(PUBLIC_ROLE, new address[][](0));
    }

    /// @dev A future operator id cannot be reserved as a parent, so no role can administer itself
    function test_createChildRoles_rejectsAParentThatDoesNotExistYet() public {
        address[][] memory members = new address[][](1);
        members[0] = new address[](1);
        members[0][0] = makeAddr("member");
        uint64[] memory roleIds = registry.createChildRoles(CapRoles.GOVERNOR, members);

        vm.expectRevert(IRegistry.NotOperatorRole.selector);
        registry.createChildRoles(roleIds[0] + 1, members);

        uint64[] memory children = registry.createChildRoles(roleIds[0], members);
        assertEq(accessManager.getRoleAdmin(children[0]), roleIds[0], "an existing operator role can parent");
    }

    function test_createChildRoles_rejectsZeroAddressMember() public {
        address[][] memory members = new address[][](1);
        members[0] = new address[](1);

        vm.expectRevert(IRegistry.ZeroAddress.selector);
        registry.createChildRoles(_operatorRoleOf(defaultMarketOwner), members);
    }

    function test_nonWhitelistedAccountCannotCreateRolesOrInstances() public {
        address stranger = makeAddr("unapprovedCreator");
        uint64 ownerRole = _operatorRoleOf(defaultMarketOwner);
        bytes memory unauthorized = abi.encodeWithSelector(IAccessManaged.AccessManagedUnauthorized.selector, stranger);

        vm.prank(stranger);
        vm.expectRevert(unauthorized);
        registry.createChildRoles(ownerRole, new address[][](0));

        vm.prank(stranger);
        vm.expectRevert(unauthorized);
        registry.createFloatingMarket(_uniformAssets(2), capConfig.defaultTrancheWeights, "floating", ownerRole);

        vm.prank(stranger);
        vm.expectRevert(unauthorized);
        registry.createFixedMarket(_uniformAssets(2), capConfig.defaultTrancheWeights, "fixed", ownerRole, 0, 0, 0);

        vm.prank(stranger);
        vm.expectRevert(unauthorized);
        registry.createUnderwriter(address(collateral), "Underwriter", "UW", ownerRole);

        vm.prank(stranger);
        vm.expectRevert(IRegistry.UnknownInstance.selector);
        registry.setDepositorRole(ownerRole);

        vm.prank(stranger);
        vm.expectRevert(IRegistry.UnknownMarket.selector);
        registry.setBorrowerRole(ownerRole);

        vm.prank(stranger);
        vm.expectRevert(IRegistry.UnknownInstance.selector);
        registry.setAllocatorRole(ownerRole);

        vm.prank(stranger);
        vm.expectRevert(IRegistry.UnknownMarket.selector);
        registry.createTranche(address(collateral), capConfig.defaultTrancheWeights, 12 hours);
    }

    function test_createMarket_acceptsRegisteredOperatorRoleIds() public {
        address coOwner = makeAddr("coOwner");
        uint64 ownerRole = _operatorRoleOf(defaultMarketOwner);
        accessManager.grantRole(ownerRole, coOwner, 0);

        (address market,) =
            registry.createFloatingMarket(_uniformAssets(2), capConfig.defaultTrancheWeights, "role-owned", ownerRole);

        vm.prank(coOwner);
        IBaseMarket(market).setLoanToValue(capConfig.defaultLoanToValue);
    }

    function test_whitelistedCreatorDoesNotNeedTheMarketOwnerRole() public {
        address creator = makeAddr("whitelistedCreator");
        address owner = makeAddr("marketOwner");
        accessManager.grantRole(CapRoles.WHITELISTED, creator, 0);

        address[][] memory members = new address[][](1);
        members[0] = new address[](1);
        members[0][0] = owner;

        vm.prank(creator);
        uint64 ownerRole = registry.createChildRoles(CapRoles.GOVERNOR, members)[0];

        vm.prank(creator);
        (address market,) =
            registry.createFloatingMarket(_uniformAssets(2), capConfig.defaultTrancheWeights, "third-party", ownerRole);

        (bool creatorIsOwner,) = accessManager.hasRole(ownerRole, creator);
        assertFalse(creatorIsOwner);

        vm.prank(creator);
        vm.expectRevert(abi.encodeWithSelector(IAccessManaged.AccessManagedUnauthorized.selector, creator));
        IBaseMarket(market).setLoanToValue(capConfig.defaultLoanToValue);

        vm.prank(owner);
        IBaseMarket(market).setLoanToValue(capConfig.defaultLoanToValue);
    }

    function test_instanceCannotLaunch() public {
        (address market,) =
            _createMarket("no-launch", defaultMarketOwner, defaultBorrower, capConfig.defaultTrancheWeights);
        vm.prank(market);
        vm.expectRevert(abi.encodeWithSelector(IAccessManaged.AccessManagedUnauthorized.selector, market));
        registry.createFloatingMarket(_uniformAssets(2), capConfig.defaultTrancheWeights, "hijack", 0);
    }

    function test_createMarket_rejectsRolesThatAreNotOperatorRoles() public {
        vm.expectRevert(IRegistry.OperatorNotAssigned.selector);
        registry.createFloatingMarket(
            _uniformAssets(2), capConfig.defaultTrancheWeights, "protocol-role", CapRoles.GOVERNOR
        );

        (, address[] memory tranches) =
            _createMarket("capability-role", defaultMarketOwner, defaultBorrower, capConfig.defaultTrancheWeights);
        uint64 depositorRole = _depositorRole(tranches[0]);
        assertTrue(registry.isOperatorRole(depositorRole), "every minted role is an operator role");
    }

    function _assertTrancheRoleTable(address tranche, uint64 ownerRole) internal view {
        // premium is pushed in by whichever market charged it, so this may not be open
        _expectRole(tranche, ITranche.fund.selector, CapRoles.MARKET, "fund");
        _expectRole(tranche, ITranche.setMaxCapital.selector, CapRoles.GOVERNOR, "setMaxCapital");
        _expectRole(tranche, ITranche.recoverRemainder.selector, CapRoles.GOVERNOR, "recoverRemainder");

        // admission is a row like any other, same as on the underwriter: the entry points are
        // gated to a role of their own, and the market owner administers that role's membership
        // rather than a list on the tranche
        uint64 depositorRole = _depositorRole(tranche);
        assertTrue(depositorRole != 0 && depositorRole != ownerRole, "depositors are their own role");
        _expectRole(tranche, IERC4626.deposit.selector, depositorRole, "tranche deposit");
        _expectRole(tranche, IERC4626.mint.selector, depositorRole, "tranche mint");
        assertEq(accessManager.getRoleAdmin(depositorRole), ownerRole, "administered by the market owner");
        (bool isWhitelisted,) = accessManager.hasRole(CapRoles.WHITELISTED, tranche);
        assertFalse(isWhitelisted, "tranche is not a user launcher");
    }

    /// @dev The Registry keeps no copy of the market owner role, so handing a market to a new
    /// owner through the AccessManager is enough: the tranches minted afterwards follow.
    function test_marketOwnerRoleFollowsTheAccessManager() public {
        (address marketAddr, address[] memory existing) =
            _createMarket("rehomed", defaultMarketOwner, defaultBorrower, capConfig.defaultTrancheWeights);
        uint64 originalRole = _operatorRoleOf(defaultMarketOwner);
        assertEq(registry.marketOwnerRole(marketAddr), originalRole, "the deploying owner to begin with");

        address newOwner = makeAddr("newMarketOwner");
        uint64 newRole = _assignOperator(newOwner);

        bytes4[] memory ownerSelectors = new bytes4[](2);
        ownerSelectors[0] = IBaseMarket.setLoanToValue.selector;
        ownerSelectors[1] = IBaseMarket.createTranche.selector;
        accessManager.setTargetFunctionRole(marketAddr, ownerSelectors, newRole);

        assertEq(registry.marketOwnerRole(marketAddr), newRole, "and the new one once it is rehomed");

        // and the next tranche is wired to the new owner rather than the old one
        uint256[] memory weights = new uint256[](3);
        weights[0] = 0.5e27;
        weights[1] = 0.3e27;
        weights[2] = 0.2e27;

        vm.expectRevert(abi.encodeWithSelector(IAccessManaged.AccessManagedUnauthorized.selector, address(this)));
        IBaseMarket(marketAddr).createTranche(address(collateral), weights, 12 hours);

        vm.prank(newOwner);
        address added = IBaseMarket(marketAddr).createTranche(address(collateral), weights, 12 hours);

        assertEq(accessManager.getRoleAdmin(_depositorRole(added)), newRole, "the next tranche follows the new owner");
        assertEq(
            accessManager.getRoleAdmin(_depositorRole(existing[0])), originalRole, "the older tranches do not move"
        );
    }

    function test_setOwnerRole_movesEveryOwnerPower() public {
        (address marketAddr, address[] memory tranches) =
            _createMarket("handover", defaultMarketOwner, defaultBorrower, capConfig.defaultTrancheWeights);
        uint64 oldRole = _operatorRoleOf(defaultMarketOwner);
        uint64 newRole = _assignOperator(makeAddr("newMarketOwner"));

        vm.expectEmit(address(registry));
        emit IRegistry.SetMarketOwnerRole(marketAddr, oldRole, newRole);
        IBaseMarket(marketAddr).setOwnerRole(newRole);

        assertEq(registry.marketOwnerRole(marketAddr), newRole);
        assertEq(accessManager.getTargetFunctionRole(marketAddr, IBaseMarket.setBorrowerRole.selector), newRole);
        assertEq(accessManager.getTargetFunctionRole(marketAddr, IBaseMarket.setOwnerRole.selector), newRole);
        for (uint256 i; i < tranches.length; ++i) {
            assertEq(accessManager.getTargetFunctionRole(tranches[i], ITranche.setDepositorRole.selector), newRole);
            assertEq(accessManager.getRoleAdmin(_depositorRole(tranches[i])), oldRole, "role admins never move");
        }
    }

    function test_setOwnerRole_validation() public {
        (address marketAddr,) =
            _createMarket("handover", defaultMarketOwner, defaultBorrower, capConfig.defaultTrancheWeights);
        uint64 newRole = _assignOperator(makeAddr("newMarketOwner"));

        address stranger = makeAddr("stranger");
        vm.prank(stranger);
        vm.expectRevert(abi.encodeWithSelector(IAccessManaged.AccessManagedUnauthorized.selector, stranger));
        IBaseMarket(marketAddr).setOwnerRole(newRole);

        vm.expectRevert(IRegistry.PublicRole.selector);
        IBaseMarket(marketAddr).setOwnerRole(type(uint64).max);
        vm.expectRevert(IRegistry.NotOperatorRole.selector);
        IBaseMarket(marketAddr).setOwnerRole(CapRoles.GOVERNOR);

        vm.expectRevert(IRegistry.UnknownMarket.selector);
        registry.setMarketOwnerRole(newRole);
    }

    function test_marketOwnerRole_isZeroForAMarketItDidNotDeploy() public {
        assertFalse(registry.isMarket(makeAddr("notAMarket")));
        assertEq(registry.marketOwnerRole(makeAddr("notAMarket")), 0);
    }

    /// @dev Each tranche gets its own depositor role, so one level of a waterfall can be open
    /// while another stays closed.
    function test_trancheDepositorRolesAreNotShared() public {
        (, address[] memory tranches) =
            _createMarket("split-admission", defaultMarketOwner, defaultBorrower, capConfig.defaultTrancheWeights);

        assertTrue(_depositorRole(tranches[0]) != _depositorRole(tranches[1]), "a role each");

        address depositor = makeAddr("trancheDepositor");
        _admitDepositor(tranches[0], depositor);

        assertTrue(_mayDeposit(tranches[0], depositor), "admitted to the senior tranche");
        assertFalse(_mayDeposit(tranches[1], depositor), "and not to the junior one");
    }

    function test_marketOwnerCanSetEachTrancheDepositorRole() public {
        (, address[] memory tranches) =
            _createMarket("shared-admission", defaultMarketOwner, defaultBorrower, capConfig.defaultTrancheWeights);
        uint64 juniorRole = _depositorRole(tranches[1]);

        address[][] memory members = new address[][](1);
        members[0] = new address[](1);
        members[0][0] = makeAddr("marketDepositors");
        uint64 roleId = registry.createChildRoles(_operatorRoleOf(defaultMarketOwner), members)[0];
        ITranche(tranches[0]).setDepositorRole(roleId);

        _expectRole(tranches[0], IERC4626.deposit.selector, roleId, "senior deposit");
        _expectRole(tranches[1], IERC4626.deposit.selector, juniorRole, "junior deposit");
        assertEq(accessManager.getRoleAdmin(roleId), _operatorRoleOf(defaultMarketOwner));
    }

    function test_underwriterRoleTable() public {
        address underwriter = address(_deployUnderwriter());
        uint64 curatorRole = _operatorRoleOf(address(this));
        assertTrue(curatorRole != 0, "curator role must not collide with ADMIN");

        // the allocator moves capital; the curator administers that role
        uint64 allocatorRole = _allocatorRole(underwriter);
        assertTrue(allocatorRole != 0 && allocatorRole != curatorRole, "allocator is a distinct role");
        _expectRole(underwriter, IUnderwriter.allocate.selector, allocatorRole, "allocate");
        _expectRole(underwriter, IUnderwriter.deallocate.selector, allocatorRole, "deallocate");
        _expectRole(underwriter, IUnderwriter.deallocateAsync.selector, allocatorRole, "deallocateAsync");
        _expectRole(
            underwriter, IUnderwriter.finalizeDeallocateAsync.selector, allocatorRole, "finalizeDeallocateAsync"
        );
        assertEq(accessManager.getRoleAdmin(allocatorRole), curatorRole, "allocator administered by curator");

        // the curator controls strategy membership
        _expectRole(underwriter, IUnderwriter.addTranche.selector, curatorRole, "addTranche");
        _expectRole(underwriter, IUnderwriter.removeTranche.selector, curatorRole, "removeTranche");
        _expectRole(underwriter, IUnderwriter.setCuratorFee.selector, curatorRole, "setCuratorFee");

        // the allocator moves capital and selects its default route
        _expectRole(underwriter, IUnderwriter.setDefaultTranche.selector, allocatorRole, "setDefaultTranche");

        _expectRole(underwriter, IUnderwriter.report.selector, CapRoles.KEEPER, "report");
        _expectRole(underwriter, IUnderwriter.recoverRemainder.selector, CapRoles.GOVERNOR, "recoverRemainder");

        // admission is a row like any other: the entry points are gated to a role of their own,
        // and the curator administers that role's membership rather than a list on the vault
        uint64 depositorRole = _depositorRole(underwriter);
        assertTrue(depositorRole != 0 && depositorRole != curatorRole, "depositors are their own role");
        _expectRole(underwriter, IERC4626.deposit.selector, depositorRole, "deposit");
        _expectRole(underwriter, IERC4626.mint.selector, depositorRole, "mint");
        assertEq(accessManager.getRoleAdmin(depositorRole), curatorRole, "administered by the curator");
        (bool isWhitelisted,) = accessManager.hasRole(CapRoles.WHITELISTED, underwriter);
        assertFalse(isWhitelisted, "underwriter is not a user launcher");
    }

    /// @dev {Registry-createUnderwriter} used to leave allocate / deposit unwired. The post-
    /// setter table could not see that ADMIN window.
    function test_createUnderwriter_allocateAndDepositStartClosedNotAdmin() public {
        uint64 curatorRole = _operatorRoleOf(address(this));
        address underwriter = registry.createUnderwriter(address(collateral), "Birth", "bUW", curatorRole);

        uint64 allocatorRole = accessManager.getTargetFunctionRole(underwriter, IUnderwriter.allocate.selector);
        assertTrue(allocatorRole != 0 && allocatorRole != CapRoles.ADMIN, "allocate is not ADMIN by omission");
        _expectRole(underwriter, IUnderwriter.deallocate.selector, allocatorRole, "deallocate");
        _expectRole(underwriter, IUnderwriter.deallocateAsync.selector, allocatorRole, "deallocateAsync");
        _expectRole(underwriter, IUnderwriter.finalizeDeallocateAsync.selector, allocatorRole, "finalize");
        _expectRole(underwriter, IUnderwriter.setDefaultTranche.selector, allocatorRole, "setDefaultTranche");
        assertEq(accessManager.getRoleAdmin(allocatorRole), curatorRole, "curator administers the closed allocator");
        (bool curatorAllocates,) = accessManager.hasRole(allocatorRole, address(this));
        assertFalse(curatorAllocates, "closed until the curator admits an allocator");

        uint64 depositorRole = accessManager.getTargetFunctionRole(underwriter, IERC4626.deposit.selector);
        assertTrue(depositorRole != 0 && depositorRole != CapRoles.ADMIN, "deposit is not ADMIN by omission");
        _expectRole(underwriter, IERC4626.mint.selector, depositorRole, "mint");
        assertEq(accessManager.getRoleAdmin(depositorRole), curatorRole, "curator administers the closed depositor");
        (bool curatorDeposits,) = accessManager.hasRole(depositorRole, address(this));
        assertFalse(curatorDeposits, "closed until the curator admits a depositor");
    }

    function test_roleSetterEventsAreEmittedByRegistry() public {
        (address market, address[] memory tranches) =
            _createMarket("role-events", defaultMarketOwner, defaultBorrower, capConfig.defaultTrancheWeights);
        uint64 depositorRole = _assignOperator(makeAddr("eventDepositor"));
        uint64 borrowerRole = _assignOperator(makeAddr("eventBorrower"));

        vm.expectEmit(true, true, false, true, address(registry));
        emit IRegistry.SetDepositorRole(tranches[0], depositorRole);
        vm.prank(defaultMarketOwner);
        ITranche(tranches[0]).setDepositorRole(depositorRole);

        vm.expectEmit(true, true, false, true, address(registry));
        emit IRegistry.SetBorrowerRole(market, borrowerRole);
        vm.prank(defaultMarketOwner);
        IBaseMarket(market).setBorrowerRole(borrowerRole);

        address underwriter = address(_deployUnderwriter());
        uint64 allocatorRole = _assignOperator(makeAddr("eventAllocator"));
        vm.expectEmit(true, true, false, true, address(registry));
        emit IRegistry.SetAllocatorRole(underwriter, allocatorRole);
        IUnderwriter(underwriter).setAllocatorRole(allocatorRole);
    }

    function test_setBorrowerAndAllocatorRole_rejectPublicAndNonOperatorRoles() public {
        (address market,) =
            _createMarket("role-gates", defaultMarketOwner, defaultBorrower, capConfig.defaultTrancheWeights);

        address underwriter = address(_deployUnderwriter());

        vm.startPrank(market);
        vm.expectRevert(IRegistry.PublicRole.selector);
        registry.setBorrowerRole(PUBLIC_ROLE);
        vm.expectRevert(IRegistry.NotOperatorRole.selector);
        registry.setBorrowerRole(CapRoles.GOVERNOR);
        vm.stopPrank();

        vm.startPrank(underwriter);
        vm.expectRevert(IRegistry.PublicRole.selector);
        registry.setAllocatorRole(PUBLIC_ROLE);
        vm.expectRevert(IRegistry.NotOperatorRole.selector);
        registry.setAllocatorRole(CapRoles.GOVERNOR);
        vm.stopPrank();
    }

    /// @dev Each registry setter serves one kind of instance. A deployed instance of another kind
    /// is turned away even though the Registry knows it.
    function test_registrySetters_rejectInstancesOfTheWrongKind() public {
        (address market, address[] memory tranches) =
            _createMarket("wrong-kind", defaultMarketOwner, defaultBorrower, capConfig.defaultTrancheWeights);
        address underwriter = address(_deployUnderwriter());
        uint64 role = _assignOperator(makeAddr("wrongKindOperator"));

        vm.prank(market);
        vm.expectRevert(IRegistry.UnknownInstance.selector);
        registry.setDepositorRole(role);

        vm.prank(market);
        vm.expectRevert(IRegistry.UnknownInstance.selector);
        registry.setAllocatorRole(role);

        vm.prank(tranches[0]);
        vm.expectRevert(IRegistry.UnknownMarket.selector);
        registry.setBorrowerRole(role);

        vm.prank(tranches[0]);
        vm.expectRevert(IRegistry.UnknownInstance.selector);
        registry.setAllocatorRole(role);

        vm.prank(underwriter);
        vm.expectRevert(IRegistry.UnknownMarket.selector);
        registry.setBorrowerRole(role);

        vm.prank(underwriter);
        vm.expectRevert(IRegistry.UnknownMarket.selector);
        registry.createTranche(address(collateral), capConfig.defaultTrancheWeights, 12 hours);
    }

    function test_createUnderwriter_rejectsARoleThatIsNotAnOperatorRole() public {
        vm.expectRevert(IRegistry.OperatorNotAssigned.selector);
        registry.createUnderwriter(address(collateral), "Invalid", "INV", CapRoles.GOVERNOR);
    }

    /// @dev The shared infrastructure, wired by {Registry-initialize} rather than by the deploy
    /// script. Included so the table covers every gated selector in the protocol, not just the
    /// ones on per-market instances.
    function test_infraRoleTable() public view {
        // Markets recognize losses on their own credit; the guardian recognizes exceptional
        // reserve losses. Covering a shortfall burns the caller's own cUSD and is permissionless.
        // Parking idle reserve and bringing it back is keeper maintenance.
        _expectRole(address(stablecoin), IStablecoin.mintCreditBacked.selector, CapRoles.MARKET, "mintCreditBacked");
        _expectRole(address(stablecoin), IStablecoin.burnCreditBacked.selector, CapRoles.MARKET, "burnCreditBacked");
        _expectRole(
            address(stablecoin),
            IStablecoin.recognizeBadDebtInCredit.selector,
            CapRoles.MARKET,
            "recognizeBadDebtInCredit"
        );
        _expectRole(
            address(stablecoin),
            IStablecoin.recognizeBadDebtInReserve.selector,
            CapRoles.GUARDIAN,
            "recognizeBadDebtInReserve"
        );
        _expectRole(address(stablecoin), IStablecoin.pause.selector, CapRoles.GUARDIAN, "pause");
        _expectRole(address(stablecoin), IStablecoin.unpause.selector, CapRoles.GUARDIAN, "unpause");
        _expectRole(address(stablecoin), IStablecoin.fundCreditBacked.selector, CapRoles.MARKET, "fundCreditBacked");
        _expectRole(address(stablecoin), IStablecoin.invest.selector, CapRoles.KEEPER, "invest");
        _expectRole(address(stablecoin), IStablecoin.recall.selector, CapRoles.KEEPER, "recall");
        _expectRole(address(stablecoin), IStablecoin.setReserveVault.selector, CapRoles.GOVERNOR, "setReserveVault");

        // the rate curve is economic policy; the per-market knobs are wired to MARKET by the
        // Registry and asserted alongside the market table
        _expectRole(address(irm), IInterestRateModel.setLiquiditySlopes.selector, CapRoles.GOVERNOR, "slopes");
        _expectRole(address(irm), IInterestRateModel.setTermMultiplierSlope.selector, CapRoles.GOVERNOR, "term slope");
        _expectRole(address(irm), IInterestRateModel.setAssetRisk.selector, CapRoles.GOVERNOR, "asset risk");
        _expectRole(address(irm), IInterestRateModel.setBuffer.selector, CapRoles.GOVERNOR, "default buffer");
        _expectRole(
            address(irm), IInterestRateModel.setTargetHealth.selector, CapRoles.GOVERNOR, "default target health"
        );
        _expectRole(address(oracle), IOracle.setSource.selector, CapRoles.GOVERNOR, "setSource");

        // users create groups and instances. The instance-facing setters and createTranche are not
        // role-wired: the Registry admits only callers it deployed, of the matching kind
        _expectRole(address(registry), Registry.createChildRoles.selector, CapRoles.WHITELISTED, "createChildRoles");
        _expectRole(
            address(registry), Registry.createFloatingMarket.selector, CapRoles.WHITELISTED, "createFloatingMarket"
        );
        _expectRole(address(registry), Registry.createFixedMarket.selector, CapRoles.WHITELISTED, "createFixedMarket");
        _expectRole(address(registry), Registry.createUnderwriter.selector, CapRoles.WHITELISTED, "createUnderwriter");
        _expectRole(address(registry), Registry.setProtocolFee.selector, CapRoles.GOVERNOR, "setProtocolFee");

        // only the Registry deploys through the factory
        _expectRole(address(beaconFactory), IBeaconFactory.create.selector, CapRoles.REGISTRY, "factory create");

        // UUPS upgrades are restricted and used to resolve to ADMIN only because nobody wired
        // them. Naming the role here is what lets this table tell intent from omission.
        _assertAdminUpgrade(address(registry), "registry upgrade");
        _assertAdminUpgrade(address(stablecoin), "stablecoin upgrade");
        _assertAdminUpgrade(address(oracle), "oracle upgrade");
        _assertAdminUpgrade(address(irm), "irm upgrade");
        _assertAdminUpgrade(address(beaconFactory), "factory upgrade");
        _assertAdminUpgrade(address(wrapper), "wrapper upgrade");
    }

    /// @dev The role admin delegation is what replaced the vault's whitelist, so pin that it works
    /// in both directions and that it is genuinely the curator's to use rather than governance's.
    function test_curatorAdmitsAndRemovesDepositors() public {
        address underwriter = address(_deployUnderwriter());
        uint64 depositorRole = _depositorRole(underwriter);
        address depositor = makeAddr("depositor");

        assertFalse(_mayDeposit(underwriter, depositor), "closed by default");

        // this contract is the curator, so it holds the depositor role's admin
        accessManager.grantRole(depositorRole, depositor, 0);
        assertTrue(_mayDeposit(underwriter, depositor), "curator admitted them");

        accessManager.revokeRole(depositorRole, depositor);
        assertFalse(_mayDeposit(underwriter, depositor), "and can remove them again");
    }

    /// @dev The delegation is narrow: administering the depositor role does not extend to any other
    /// role, and an account that is not the curator cannot admit depositors to their vault.
    function test_strangerCannotAdmitDepositors() public {
        address underwriter = address(_deployUnderwriter());
        uint64 depositorRole = _depositorRole(underwriter);
        uint64 curatorRole = _operatorRoleOf(address(this));
        address stranger = makeAddr("stranger");

        // the role named in the error is the curator's, not the depositor's: what the caller lacks
        // is the admin over the depositor role, which is exactly the delegation being tested
        vm.prank(stranger);
        vm.expectRevert(
            abi.encodeWithSelector(IAccessManager.AccessManagerUnauthorizedAccount.selector, stranger, curatorRole)
        );
        accessManager.grantRole(depositorRole, stranger, 0);
    }

    /// @dev Registration is the curator's, so an account that is not this vault's curator cannot
    /// list a tranche on it.
    function test_strangerCannotRegisterATranche() public {
        address underwriter = address(_deployUnderwriter());
        address stranger = makeAddr("stranger");

        vm.prank(stranger);
        vm.expectRevert(abi.encodeWithSelector(IAccessManaged.AccessManagedUnauthorized.selector, stranger));
        IUnderwriter(underwriter).addTranche(makeAddr("not-a-tranche"));
    }
}
