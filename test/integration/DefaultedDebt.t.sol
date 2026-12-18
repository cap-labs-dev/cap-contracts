// SPDX-License-Identifier: MIT
pragma solidity 0.8.36;

import { Tranche } from "../../contracts/cap/Tranche.sol";
import { FixedMarket } from "../../contracts/cap/market/FixedMarket.sol";
import { FloatingMarket } from "../../contracts/cap/market/FloatingMarket.sol";
import { IBaseMarket } from "../../contracts/interfaces/IBaseMarket.sol";
import { CapDeployer } from "../shared/CapDeployer.sol";
import { IAccessManaged } from "@openzeppelin/contracts/access/manager/IAccessManaged.sol";

/// @notice Guardian-declared defaulted debt can be liquidated while the market is healthy, and holds
/// every tranche exit and new borrowing until it is liquidated or written off. Only the debt above it
/// can be repaid.
contract DefaultedDebtTest is CapDeployer {
    FloatingMarket internal market;
    address internal senior;
    address internal junior;

    function setUp() public {
        _deployCap();
        address marketAddr;
        (marketAddr, senior, junior) = _createMarket("Defaulted");
        market = FloatingMarket(marketAddr);
        _setMarketSlopes(marketAddr);
        _setMaxCapital(market, 100_000e18);
        _fundTranche(senior, makeAddr("senior"), 1_000e18);
        _fundTranche(junior, makeAddr("junior"), 1_000e18);

        vm.prank(defaultBorrower);
        market.borrow(defaultBorrower, 200e18);
    }

    function test_defaultedDebt_onlyGuardianAndCappedAtDebt() public {
        address stranger = makeAddr("stranger");
        vm.startPrank(stranger);
        vm.expectRevert(abi.encodeWithSelector(IAccessManaged.AccessManagedUnauthorized.selector, stranger));
        market.increaseDefaultedDebt(1);
        vm.expectRevert(abi.encodeWithSelector(IAccessManaged.AccessManagedUnauthorized.selector, stranger));
        market.decreaseDefaultedDebt(1);
        vm.stopPrank();

        market.increaseDefaultedDebt(type(uint256).max);
        assertEq(market.defaultedDebt(), market.totalDebt(), "capped at total debt");
        market.decreaseDefaultedDebt(market.totalDebt() - 100e18);
        assertEq(market.defaultedDebt(), 100e18);
        market.increaseDefaultedDebt(20e18);
        assertEq(market.defaultedDebt(), 120e18, "adds to the outstanding default");
        market.increaseDefaultedDebt(type(uint256).max);
        assertEq(market.defaultedDebt(), market.totalDebt(), "a later increase is capped too");
        market.decreaseDefaultedDebt(type(uint256).max);
        assertEq(market.defaultedDebt(), 0, "does not underflow");
    }

    function test_decreaseDefaultedDebt_removesTheAmountWithoutUnderflow() public {
        market.increaseDefaultedDebt(100e18);
        market.decreaseDefaultedDebt(30e18);
        assertEq(market.defaultedDebt(), 70e18, "removes the amount");
        market.decreaseDefaultedDebt(150e18);
        assertEq(market.defaultedDebt(), 0, "does not underflow");
    }

    /// @dev A second default declared after a partial liquidation of the first must not restore it
    function test_aSecondDefaultDoesNotRestoreALiquidatedFirst() public {
        market.increaseDefaultedDebt(100e18);

        // the liquidator clears 40 of the first default before the guardian's second declaration lands
        _mintStable(defaultLiquidator, 40e18);
        vm.prank(defaultLiquidator);
        market.liquidate(defaultLiquidator, 40e18);
        assertEq(market.defaultedDebt(), 60e18);

        market.increaseDefaultedDebt(30e18);
        assertEq(market.defaultedDebt(), 90e18, "the remaining 60 plus the new 30");
    }

    function test_defaultedDebtIsLiquidatableWhileHealthy() public {
        assertGe(market.healthiness(), 1e27, "healthy");
        assertEq(market.maxLiquidatable(), 0);

        market.increaseDefaultedDebt(100e18);
        assertEq(market.maxLiquidatable(), 100e18, "the default alone is liquidatable");

        _mintStable(defaultLiquidator, 150e18);
        uint256 debtBefore = market.totalDebt();
        vm.prank(defaultLiquidator);
        (uint256 repaid, uint256 slashed) = market.liquidate(defaultLiquidator, 150e18);

        assertEq(repaid, 100e18, "capped at the defaulted debt");
        assertGt(slashed, repaid, "paid at the bonus");
        assertEq(market.defaultedDebt(), 0, "the liquidation clears the default");
        assertEq(market.totalDebt(), debtBefore - 100e18);
        assertEq(market.maxLiquidatable(), 0, "healthy again");
        assertEq(Tranche(senior).unlockedSupply(), Tranche(senior).totalSupply(), "released once cleared");

        vm.prank(defaultBorrower);
        market.borrow(defaultBorrower, 1e18);
    }

    function test_defaultedDebtLocksExitsAndBorrowing() public {
        assertEq(Tranche(senior).unlockedSupply(), Tranche(senior).totalSupply(), "senior free before");

        market.increaseDefaultedDebt(100e18);
        assertEq(market.lockedValue(senior), Tranche(senior).totalCapital(), "every listed tranche is held");
        assertEq(Tranche(senior).unlockedSupply(), 0);
        assertEq(Tranche(junior).unlockedSupply(), 0);

        vm.prank(defaultBorrower);
        vm.expectRevert(IBaseMarket.Defaulted.selector);
        market.borrow(defaultBorrower, 1e18);

        market.decreaseDefaultedDebt(type(uint256).max);
        assertEq(Tranche(senior).unlockedSupply(), Tranche(senior).totalSupply(), "released once cleared");
    }

    function test_defaultedDebtBlocksTrancheRemoval() public {
        uint256[] memory weights = new uint256[](1);
        weights[0] = 1e27;

        market.increaseDefaultedDebt(100e18);
        vm.expectRevert(IBaseMarket.Defaulted.selector);
        market.removeTranche(junior, weights);

        market.decreaseDefaultedDebt(type(uint256).max);
        market.removeTranche(junior, weights);
        assertEq(market.lockedValue(junior), 0, "released once the default is cleared");
    }

    function test_onlyTheDebtAboveTheDefaultCanBeRepaid() public {
        market.increaseDefaultedDebt(150e18);

        vm.startPrank(defaultBorrower);
        assertEq(market.repay(type(uint256).max), 50e18, "repays down to the defaulted debt");
        vm.expectRevert(IBaseMarket.InvalidAmount.selector);
        market.repay(1e18);
        vm.stopPrank();

        assertEq(market.totalDebt(), 150e18);
        assertEq(market.defaultedDebt(), 150e18, "a repayment leaves the default for liquidation");
        assertEq(Tranche(senior).unlockedSupply(), 0, "still held");
    }

    function test_writeOffClearsTheUnrecoverableDefault() public {
        market.increaseDefaultedDebt(200e18);
        // 2,000 tokens at $0.05 back only $100 of the $200 debt
        _setPrice(address(collateral), 0.05e18);

        _mintStable(defaultLiquidator, 200e18);
        vm.prank(defaultLiquidator);
        (uint256 repaid,) = market.liquidate(defaultLiquidator, type(uint256).max);
        assertLt(repaid, 200e18, "capped at what the collateral recovers");
        assertEq(market.defaultedDebt(), 200e18 - repaid, "the shortfall is still marked");

        assertGt(market.writeOff(), 0);
        assertEq(market.defaultedDebt(), 0, "the write-off clears the rest");
        assertEq(Tranche(senior).unlockedSupply(), Tranche(senior).totalSupply(), "released once cleared");
    }

    function test_defaultedDebtLimitsFixedRepaymentsAndBlocksExtensions() public {
        (address fixedAddr, address fixedSenior, address fixedJunior) = _createFixedMarket("Defaulted fixed");
        FixedMarket fixedMarket = FixedMarket(fixedAddr);
        fixedMarket.setUnderwriterRate(capConfig.defaultUnderwriterRate);
        _setMaxCapital(fixedMarket, 100_000e18);
        _fundTranche(fixedSenior, makeAddr("fixed senior"), 1_000e18);
        _fundTranche(fixedJunior, makeAddr("fixed junior"), 1_000e18);

        vm.prank(defaultBorrower);
        (uint256 id,) = fixedMarket.borrow(defaultBorrower, 100e18, 7 days, type(uint256).max);

        uint256 defaulted = fixedMarket.totalDebt() - 50e18;
        fixedMarket.increaseDefaultedDebt(defaulted);
        vm.startPrank(defaultBorrower);
        vm.expectRevert(IBaseMarket.Defaulted.selector);
        fixedMarket.extend(id, 1 days, type(uint256).max);

        assertEq(fixedMarket.repay(id, type(uint256).max), 50e18, "repays down to the defaulted debt");
        vm.expectRevert(IBaseMarket.InvalidAmount.selector);
        fixedMarket.repay(id, 1e18);
        vm.stopPrank();
        assertEq(fixedMarket.defaultedDebt(), defaulted);
    }
}
