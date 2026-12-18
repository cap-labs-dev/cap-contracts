// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.36;

import { IBaseMarket } from "../../interfaces/IBaseMarket.sol";
import { IFloatingMarket } from "../../interfaces/IFloatingMarket.sol";
import { IInterestRateModel } from "../../interfaces/IInterestRateModel.sol";
import { WadRayMath } from "../../utils/WadRayMath.sol";
import { BaseMarket } from "./BaseMarket.sol";
import { Math } from "@openzeppelin/contracts/utils/math/Math.sol";

/// @title FloatingMarket
/// @author kexley, Cap Labs
/// @notice Floating interest rate market
contract FloatingMarket layout at erc7201("cap.storage.FloatingMarket") is IFloatingMarket, BaseMarket {
    using WadRayMath for uint256;

    /// @dev Market-local liquidity index at the last premium charge
    uint256 private lastLiquidityIndex;

    /// @dev Unmultiplied global liquidity index at the last premium charge
    uint256 private lastGlobalIndex;

    /// @dev Last cached underwriter index at premium charge
    uint256 private lastUnderwriterIndex;

    /// @inheritdoc IFloatingMarket
    uint256 public lastPremiumUpdate;

    /// @dev Scaled outstanding debt
    uint256 private scaledDebt;

    /// @custom:oz-upgrades-unsafe-allow constructor
    constructor() {
        _disableInitializers();
    }

    /// @inheritdoc IFloatingMarket
    function initialize(address _authority, address _registry, string memory _name) external initializer {
        __BaseMarket_init(_authority, _registry, _name);

        lastLiquidityIndex = 1e27;
        lastGlobalIndex = IInterestRateModel(irm()).liquidityIndex();
        lastUnderwriterIndex = IInterestRateModel(irm()).underwriterIndex(address(this));
        lastPremiumUpdate = block.timestamp;
        emit PremiumIndexUpdated(lastLiquidityIndex, lastUnderwriterIndex);
    }

    /// @dev Allocate elapsed premium to the current tranches before membership or
    /// weights change, so an already-accrued period is not paid under the new split.
    function _beforeTrancheChange() internal override {
        _chargePremium();
    }

    /// @inheritdoc IBaseMarket
    function setMarketMultiplier(uint256 multiplier)
        external
        override(BaseMarket, IBaseMarket)
        restricted
        nonReentrant
    {
        // accrue at the old multiplier so the new one applies only going forward
        _chargePremium();
        _setMarketMultiplier(multiplier);
    }

    /// @inheritdoc IFloatingMarket
    function borrow(address recipient, uint256 principal)
        external
        restricted
        nonReentrant
        returns (uint256 actualPrincipal)
    {
        _chargePremium();

        uint256 requested = _creditCheck(availableCredit(), principal);
        (scaledDebt, actualPrincipal) = _borrowWithin(requested);

        _borrow(recipient, actualPrincipal);
    }

    /// @inheritdoc IFloatingMarket
    function repay(uint256 amount) external nonReentrant returns (uint256 repaid) {
        _chargePremium();
        uint256 debt = totalDebt();
        (scaledDebt, repaid) = _repayWithin(debt, _debtCheck(_repayable(debt), amount), false);
        _repay(repaid);
    }

    /// @inheritdoc IFloatingMarket
    function liquidate(address recipient, uint256 amount)
        external
        restricted
        nonReentrant
        returns (uint256 repaid, uint256 valueSlashed)
    {
        _chargePremium();
        uint256 debt = totalDebt();
        (uint256 liquidatable, uint256[] memory perDebts) = _checkLiquidation(debt);
        uint256 requested = Math.min(amount, liquidatable);
        uint256 defaulted = defaultedDebt();
        bool clearsDefault = defaulted > 0 && requested >= defaulted;
        (uint256 remainingScaled, uint256 cleared) = _repayWithin(debt, requested, clearsDefault);
        (repaid, valueSlashed) = _liquidate(recipient, cleared, clearsDefault ? cleared : liquidatable, perDebts);
        scaledDebt = remainingScaled;
    }

    /// @inheritdoc IFloatingMarket
    function chargePremium() external nonReentrant {
        _chargePremium();
    }

    /// @inheritdoc IFloatingMarket
    function writeOff() external restricted nonReentrant returns (uint256 amount) {
        _chargePremium();
        uint256 debt = totalDebt();
        (uint256 remainingScaled, uint256 cleared) = _repayWithin(debt, unrecoverableDebt(), false);
        amount = cleared;
        // record against the pre-write-off debt, since {_writeOff} bounds itself by
        // {unrecoverableDebt} and that would read as nothing once scaledDebt has moved
        _writeOff(amount);
        scaledDebt = remainingScaled;
    }

    /// @inheritdoc IBaseMarket
    function totalDebt() public view override(BaseMarket, IBaseMarket) returns (uint256 marketDebt) {
        if (scaledDebt == 0) return 0;
        marketDebt = scaledDebt.rayMul(index());
    }

    /// @inheritdoc IFloatingMarket
    function premium() external view returns (uint256 liquidityPremium, uint256 underwriterPremium) {
        if (scaledDebt > 0 && lastPremiumUpdate != block.timestamp) {
            (uint256 liquidityIndex, uint256 underwriterIndex) = premiumIndices();
            (liquidityPremium, underwriterPremium) =
                _premium(scaledDebt, lastLiquidityIndex, lastUnderwriterIndex, liquidityIndex, underwriterIndex);
        }
    }

    /// @inheritdoc IFloatingMarket
    function premiumIndices() public view returns (uint256 liquidityIndex, uint256 underwriterIndex) {
        if (scaledDebt == 0) {
            return (WadRayMath.RAY, IInterestRateModel(irm()).underwriterIndex(address(this)));
        }
        if (lastPremiumUpdate == block.timestamp) return (lastLiquidityIndex, lastUnderwriterIndex);
        liquidityIndex = _growIndex(
            lastLiquidityIndex, lastGlobalIndex, IInterestRateModel(irm()).liquidityIndex(), marketMultiplier()
        );
        underwriterIndex = IInterestRateModel(irm()).underwriterIndex(address(this));
    }

    /// @inheritdoc IFloatingMarket
    function index() public view returns (uint256 combinedIndex) {
        (uint256 liquidityIndex, uint256 underwriterIndex) = premiumIndices();
        if (scaledDebt == 0) return underwriterIndex;
        combinedIndex = liquidityIndex.rayMul(underwriterIndex);
    }

    /// @dev A representable rise in {totalDebt} that does not exceed `requested`.
    /// Inverse-floor of the cap is conservative under half-up `rayMul` and is not always the
    /// largest representable fill.
    function _borrowWithin(uint256 requested) private view returns (uint256 newScaled, uint256 minted) {
        uint256 idx = index();
        uint256 current = scaledDebt.rayMul(idx);
        newScaled = Math.mulDiv(current + requested, WadRayMath.RAY, idx, Math.Rounding.Floor);
        minted = newScaled.rayMul(idx) - current;
        if (minted == 0) revert InvalidScaledAmount();
    }

    /// @dev A representable drop in {totalDebt} near `requested`. Debt only drops in steps of about
    /// `index / RAY` wei: rounding down gives the largest drop at most `requested`, rounding up the
    /// smallest drop at least `requested`. Liquidations round up when they cover the whole defaulted
    /// debt, so rounding never leaves part of it behind. Half-up `rayMul` can value a balance one wei
    /// either side of the exact product, so the neighbouring balance is checked; since idx >= RAY, one
    /// adjustment suffices.
    /// @param debt The outstanding debt in stablecoin units (18 decimals)
    /// @param requested The drop asked for, in stablecoin units (18 decimals)
    /// @param roundUp Whether to round the drop up instead of down
    function _repayWithin(uint256 debt, uint256 requested, bool roundUp)
        private
        view
        returns (uint256 newScaled, uint256 burned)
    {
        if (requested == 0) return (scaledDebt, 0);
        if (requested >= debt) return (0, debt);

        uint256 idx = index();
        uint256 targetDebt = debt - requested;
        if (roundUp) {
            newScaled = Math.mulDiv(targetDebt, WadRayMath.RAY, idx);
            if ((newScaled + 1).rayMul(idx) <= targetDebt) ++newScaled;
        } else {
            newScaled = Math.mulDiv(targetDebt, WadRayMath.RAY, idx, Math.Rounding.Ceil);
            if (newScaled > 0 && (newScaled - 1).rayMul(idx) >= targetDebt) --newScaled;
        }
        burned = debt - newScaled.rayMul(idx);
        if (burned == 0) revert InvalidScaledAmount();
    }

    /// @dev Accrue premiums for a market
    function _chargePremium() internal {
        // Re-anchor an empty market before growing its local index. This also applies
        // to a full repayment followed by a new borrow in the same block.
        if (scaledDebt == 0) {
            lastLiquidityIndex = WadRayMath.RAY;
            lastGlobalIndex = IInterestRateModel(irm()).liquidityIndex();
            lastUnderwriterIndex = IInterestRateModel(irm()).underwriterIndex(address(this));
            lastPremiumUpdate = block.timestamp;
            emit PremiumIndexUpdated(lastLiquidityIndex, lastUnderwriterIndex);
            return;
        }
        if (lastPremiumUpdate == block.timestamp) return;

        (uint256 liquidityIndex, uint256 underwriterIndex) = premiumIndices();

        (uint256 liquidityPremium, uint256 underwriterPremium) =
            _premium(scaledDebt, lastLiquidityIndex, lastUnderwriterIndex, liquidityIndex, underwriterIndex);
        _chargePremium(liquidityPremium, underwriterPremium);

        lastLiquidityIndex = liquidityIndex;
        lastGlobalIndex = IInterestRateModel(irm()).liquidityIndex();
        lastUnderwriterIndex = underwriterIndex;
        lastPremiumUpdate = block.timestamp;
        emit PremiumIndexUpdated(liquidityIndex, underwriterIndex);
    }

    /// @dev Grow the market-local index by the global growth factor raised to `multiplier`.
    /// `2e27` squares the factor, so a year of 10% is 21%. Splitting that year into any
    /// number of realisations is mathematically identical, subject to fixed-point rounding.
    /// @param lastLocal The market-local index at the last checkpoint
    /// @param lastGlobal The unmultiplied global liquidity index at the last checkpoint
    /// @param globalNow The current unmultiplied global liquidity index
    /// @param multiplier The market multiplier in ray decimals
    /// @return localNow The grown market-local index
    function _growIndex(uint256 lastLocal, uint256 lastGlobal, uint256 globalNow, uint256 multiplier)
        private
        pure
        returns (uint256 localNow)
    {
        if (lastGlobal == 0 || globalNow <= lastGlobal) return lastLocal;
        localNow = lastLocal.rayMul((globalNow.rayDiv(lastGlobal)).rayPowRay(multiplier));
    }

    /// @dev Premium as the rise in {totalDebt}, split underwriting-then-liquidity. Underwriting
    /// accrues against the previous liquidity index; liquidity receives the remaining growth.
    /// More frequent realization can increase underwriting's share for the same index and debt
    /// path, incentivizing eligible underwriters to fund both pools sooner. Each valuation uses
    /// the getter's half-up product, so the components sum exactly to reported debt growth.
    /// Indices are assumed nondecreasing.
    /// @param scaledDebtAmount The scaled debt
    /// @param previousLiquidityIndex The last liquidity index
    /// @param previousUnderwriterIndex The last underwriter index
    /// @param currentLiquidityIndex The current liquidity index
    /// @param currentUnderwriterIndex The current underwriter index
    /// @return liquidityPremium The liquidity premium
    /// @return underwriterPremium The underwriter premium
    function _premium(
        uint256 scaledDebtAmount,
        uint256 previousLiquidityIndex,
        uint256 previousUnderwriterIndex,
        uint256 currentLiquidityIndex,
        uint256 currentUnderwriterIndex
    ) internal pure returns (uint256 liquidityPremium, uint256 underwriterPremium) {
        uint256 previousDebt = scaledDebtAmount.rayMul(previousLiquidityIndex.rayMul(previousUnderwriterIndex));
        uint256 debtAfterUnderwriting = scaledDebtAmount.rayMul(previousLiquidityIndex.rayMul(currentUnderwriterIndex));
        uint256 currentDebt = scaledDebtAmount.rayMul(currentLiquidityIndex.rayMul(currentUnderwriterIndex));
        underwriterPremium = debtAfterUnderwriting - previousDebt;
        liquidityPremium = currentDebt - debtAfterUnderwriting;
    }
}
