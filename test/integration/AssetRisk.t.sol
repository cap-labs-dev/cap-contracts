// SPDX-License-Identifier: MIT
pragma solidity 0.8.36;

import { FloatingMarket } from "../../contracts/cap/market/FloatingMarket.sol";
import { IBaseMarket } from "../../contracts/interfaces/IBaseMarket.sol";
import { IRegistry } from "../../contracts/interfaces/IRegistry.sol";
import { WadRayMath } from "../../contracts/utils/WadRayMath.sol";
import { CapDeployer } from "../shared/CapDeployer.sol";
import { MockERC20 } from "../shared/mocks/MockERC20.sol";

/// @notice Liquidation threshold and bonus belong to the collateral asset, not the market. A
/// market holding a liquid senior and a riskier junior values, lends against, locks and
/// liquidates each tranche at its own asset's parameters.
contract AssetRiskTest is CapDeployer {
    using WadRayMath for uint256;

    FloatingMarket internal market;
    address internal senior;
    address internal junior;
    MockERC20 internal risky;

    /// @dev Senior in the default collateral (LT 80%, bonus 2%), junior in a riskier asset
    /// (LT 50%, bonus 10%), 1,000 of each at $1. LTV 50%, buffer 10%.
    function setUp() public {
        _deployCap();
        risky = _newCollateral("Risky", "RSK", 18, 1e18);

        address[] memory assets = new address[](2);
        assets[0] = address(collateral);
        assets[1] = address(risky);
        address marketAddr;
        address[] memory tranches;
        (marketAddr, tranches) =
            _createMarket("Mixed", defaultMarketOwner, defaultBorrower, assets, capConfig.defaultTrancheWeights);
        market = FloatingMarket(marketAddr);
        senior = tranches[0];
        junior = tranches[1];

        irm.setAssetRisk(address(risky), 0.5e27, 0.1e27);
        _setMaxCapital(market, 100_000e18);
        _fundTranche(senior, makeAddr("senior"), 1_000e18);
        _fundTranche(junior, address(risky), makeAddr("junior"), 1_000e18);
    }

    function test_marketValuesEachTrancheAtItsAssetsParameters() public view {
        assertEq(market.liquidationThreshold(), 0.65e27, "capital-weighted threshold");
        assertEq(market.debtLiquidationThreshold(), 1_300e18, "800 + 500");
        assertEq(market.creditLimit(), 900e18, "senior at the 50% LTV, junior capped at 50% - 10%");
        assertEq(
            market.recoverableDebt(),
            uint256(1_000e18).rayDiv(1.02e27) + uint256(1_000e18).rayDiv(1.1e27),
            "each tranche clears at its own bonus"
        );
    }

    function test_marketWithoutCapitalTakesTheLowestThreshold() public {
        address[] memory assets = new address[](2);
        assets[0] = address(collateral);
        assets[1] = address(risky);
        (address empty,) = registry.createFloatingMarket(
            assets, capConfig.defaultTrancheWeights, "Empty", _operatorRoleOf(defaultMarketOwner)
        );
        assertEq(IBaseMarket(empty).liquidationThreshold(), 0.5e27, "unfunded tranches carry no weight");
    }

    function test_loanToValueAndBufferAreBoundedByTheDerivedThreshold() public {
        vm.expectRevert(IBaseMarket.InvalidLoanToValue.selector);
        market.setLoanToValue(0.55e27 + 1);
        market.setLoanToValue(0.55e27);

        vm.expectRevert(IBaseMarket.InvalidBuffer.selector);
        market.setBuffer(0.65e27);
    }

    function test_exitLockCountsEachTrancheAtItsOwnCreditRatio() public {
        vm.prank(defaultBorrower);
        market.borrow(defaultBorrower, 600e18);

        // the junior backs 1,000 × (50% - 10%) = 400, the senior the remaining 200 at 80% - 10%
        assertEq(market.lockedValue(senior), (200e18 * RAY + 0.7e27 - 1) / 0.7e27, "200 / 0.7, rounded up");
        assertEq(market.lockedValue(junior), 1_500e18, "600 / 0.4, more than it holds");
    }

    function test_liquidationClearsTheJuniorAtItsOwnBonusFirst() public {
        vm.prank(defaultBorrower);
        market.borrow(defaultBorrower, 900e18);
        _setPrice(address(risky), 0.1e18);
        assertLt(market.healthiness(), RAY, "unhealthy");

        uint256 juniorDebt = uint256(100e18).rayDiv(1.1e27);
        uint256 liquidatable = market.maxLiquidatable();
        assertGt(liquidatable, juniorDebt, "reaches past the junior");

        _mintStable(defaultLiquidator, liquidatable);
        vm.prank(defaultLiquidator);
        (uint256 repaid, uint256 slashed) = market.liquidate(defaultLiquidator, liquidatable);

        assertEq(repaid, liquidatable);
        assertEq(risky.balanceOf(defaultLiquidator), 1_000e18, "junior cleared first, at 10%");
        assertApproxEqRel(slashed, 100e18 + (repaid - juniorDebt).rayMul(1.02e27), 1e12, "senior at 2%");
        assertApproxEqRel(market.healthiness(), market.targetHealth(), 1e12, "lands on target health");
    }

    function test_createTrancheRejectsAnUnconfiguredAsset() public {
        MockERC20 unrated = new MockERC20("Unrated", "UNR", 18);
        vm.mockCall(address(oracle), abi.encodeWithSignature("price(address)", address(unrated)), abi.encode(1e18));

        uint256[] memory weights = new uint256[](3);
        weights[0] = 0.9e27;
        weights[1] = 0.05e27;
        weights[2] = 0.05e27;
        vm.expectRevert(IRegistry.UnconfiguredAsset.selector);
        market.createTranche(address(unrated), weights, 12 hours);
    }
}
