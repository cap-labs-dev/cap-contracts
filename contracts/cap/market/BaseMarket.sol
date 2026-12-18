// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.36;

import { IBaseMarket } from "../../interfaces/IBaseMarket.sol";
import { IInterestRateModel } from "../../interfaces/IInterestRateModel.sol";
import { IPremiumVesting } from "../../interfaces/IPremiumVesting.sol";
import { IRegistry } from "../../interfaces/IRegistry.sol";
import { IStablecoin } from "../../interfaces/IStablecoin.sol";
import { ITranche } from "../../interfaces/ITranche.sol";
import { MarketLimits } from "../../utils/MarketLimits.sol";
import { WadRayMath } from "../../utils/WadRayMath.sol";
import {
    AccessManagedUpgradeable
} from "@openzeppelin/contracts-upgradeable/access/manager/AccessManagedUpgradeable.sol";
import { ReentrancyGuardTransient } from "@openzeppelin/contracts/utils/ReentrancyGuardTransient.sol";
import { Math } from "@openzeppelin/contracts/utils/math/Math.sol";

/// @title BaseMarket
/// @author kexley, Cap Labs
/// @notice Shared base contract for fixed and floating markets
/// @dev Beacon instances. Upgrade via {UpgradeableBeacon-upgradeTo} on the market beacon.
abstract contract BaseMarket is IBaseMarket, AccessManagedUpgradeable, ReentrancyGuardTransient {
    using WadRayMath for uint256;

    // keccak256(abi.encode(uint256(keccak256("cap.storage.BaseMarket")) - 1)) & ~bytes32(uint256(0xff))
    /// @dev ERC-7201 storage slot for BaseMarket
    bytes32 private constant BASE_MARKET_STORAGE_LOCATION =
        0x3084c044a22fd484d804b5e5eef3193432b474e4843f6459770a418b6e662700;

    /// @dev Get the ERC-7201 namespaced storage pointer
    /// @return $ The BaseMarket storage struct
    function _getBaseMarketStorage() private pure returns (BaseMarketStorage storage $) {
        assembly {
            $.slot := BASE_MARKET_STORAGE_LOCATION
        }
    }

    /// @custom:oz-upgrades-unsafe-allow constructor
    constructor() {
        _disableInitializers();
    }

    /// @dev Initialize shared market storage from the registry
    /// @param _authority The access manager address
    /// @param _registry The registry providing shared market configuration
    /// @param _name The market name
    // forge-lint: disable-next-item(mixed-case-function)
    function __BaseMarket_init(address _authority, address _registry, string memory _name) internal onlyInitializing {
        __AccessManaged_init(_authority);
        BaseMarketStorage storage $ = _getBaseMarketStorage();
        $.name = _name;
        $.registry = _registry;

        $.irm = IRegistry(_registry).irm();
        $.stablecoin = IRegistry(_registry).stablecoin();
        IInterestRateModel irm_ = IInterestRateModel($.irm);
        $.buffer = irm_.buffer();
        if ($.buffer < MarketLimits.MIN_BUFFER || $.buffer >= MarketLimits.MAX_LT) revert InvalidBuffer();
        $.targetHealth = irm_.targetHealth();
    }

    /// @inheritdoc IBaseMarket
    function setBorrowerRole(uint64 roleId) external restricted nonReentrant {
        IRegistry(_getBaseMarketStorage().registry).setBorrowerRole(roleId);
    }

    /// @inheritdoc IBaseMarket
    function setOwnerRole(uint64 roleId) external restricted nonReentrant {
        IRegistry(_getBaseMarketStorage().registry).setMarketOwnerRole(roleId);
    }

    /// @inheritdoc IBaseMarket
    function createTranche(address asset, uint256[] calldata weights, uint256 vestingPeriod)
        external
        restricted
        returns (address tranche)
    {
        // not nonReentrant: the registry calls back into {setTranches}, which is
        tranche = IRegistry(_getBaseMarketStorage().registry).createTranche(asset, weights, vestingPeriod);
    }

    /// @inheritdoc IBaseMarket
    function removeTranche(address tranche, uint256[] calldata weights) external restricted nonReentrant {
        _requireNotDefaulted();
        BaseMarketStorage storage $ = _getBaseMarketStorage();
        if (weights.length + 1 != $.tranches.length) revert InvalidTrancheCount();
        Tranche[] memory remaining = new Tranche[](weights.length);
        bool passed;
        for (uint256 i; i < weights.length; ++i) {
            if ($.tranches[i].tranche == tranche) passed = true;
            // past the removed tranche, read one slot ahead
            remaining[i] = Tranche({ tranche: $.tranches[passed ? i + 1 : i].tranche, weight: weights[i] });
        }
        // the loop never reads the last slot, so a tranche it did not pass must sit there
        if (!passed && $.tranches[weights.length].tranche != tranche) revert TrancheNotSet();
        _setTranches(remaining);

        // its holders leave unlocked, so the rest must carry the whole exit lock, each at its cap
        uint256 debt = totalDebt();
        if (debt > 0) {
            uint256 covered;
            for (uint256 i; i < remaining.length; ++i) {
                covered += _backing(remaining[i].tranche);
            }
            if (covered < debt) revert Undercovered();
        }

        ITranche(tranche).retire();
        emit RemoveTranche(tranche);
    }

    /// @inheritdoc IBaseMarket
    function setLoanToValue(uint256 _loanToValue) external restricted nonReentrant {
        BaseMarketStorage storage $ = _getBaseMarketStorage();
        if (_loanToValue + $.buffer > liquidationThreshold()) revert InvalidLoanToValue();
        $.loanToValue = _loanToValue;
        emit SetLoanToValue(_loanToValue);
    }

    /// @inheritdoc IBaseMarket
    function setBuffer(uint256 _buffer) external restricted nonReentrant {
        BaseMarketStorage storage $ = _getBaseMarketStorage();
        if (_buffer < MarketLimits.MIN_BUFFER || _buffer >= liquidationThreshold()) revert InvalidBuffer();
        $.buffer = _buffer;
        emit SetBuffer(_buffer);
    }

    /// @inheritdoc IBaseMarket
    function increaseDefaultedDebt(uint256 amount) external restricted nonReentrant {
        _increaseDefaulted(_getBaseMarketStorage(), amount);
    }

    /// @inheritdoc IBaseMarket
    function decreaseDefaultedDebt(uint256 amount) external restricted nonReentrant {
        _reduceDefaulted(_getBaseMarketStorage(), amount);
    }

    /// @inheritdoc IBaseMarket
    function setTargetHealth(uint256 _targetHealth) external restricted nonReentrant {
        BaseMarketStorage storage $ = _getBaseMarketStorage();
        if (_targetHealth < MarketLimits.MIN_TARGET_HEALTH || _targetHealth > MarketLimits.MAX_TARGET_HEALTH) {
            revert InvalidTargetHealth();
        }
        $.targetHealth = _targetHealth;
        emit SetTargetHealth(_targetHealth);
    }

    /// @inheritdoc IBaseMarket
    function setTranches(Tranche[] calldata _tranches) external restricted nonReentrant {
        _setTranches(_tranches);
    }

    /// @inheritdoc IBaseMarket
    function setTrancheWeights(uint256[] calldata _weights) external restricted nonReentrant {
        BaseMarketStorage storage $ = _getBaseMarketStorage();
        if (_weights.length != $.tranches.length) revert InvalidTrancheCount();
        Tranche[] memory updatedTranches = new Tranche[]($.tranches.length);
        for (uint256 i; i < $.tranches.length; ++i) {
            updatedTranches[i] = Tranche({ tranche: $.tranches[i].tranche, weight: _weights[i] });
        }
        _setTranches(updatedTranches);
    }

    /// @inheritdoc IBaseMarket
    function setUnderwriterRate(uint256 rate) external restricted nonReentrant {
        BaseMarketStorage storage $ = _getBaseMarketStorage();
        IInterestRateModel($.irm).updateUnderwriterRate(rate);
        emit SetUnderwriterRate(rate);
    }

    /// @inheritdoc IBaseMarket
    function setMarketMultiplier(uint256 multiplier) external virtual restricted nonReentrant {
        _setMarketMultiplier(multiplier);
    }

    /// @dev Store a multiplier inside the IRM band. Floating overrides {setMarketMultiplier} to
    /// accrue first so the new factor applies only to subsequent growth.
    /// @param multiplier The new market multiplier in ray decimals
    function _setMarketMultiplier(uint256 multiplier) internal {
        BaseMarketStorage storage $ = _getBaseMarketStorage();
        IInterestRateModel irm_ = IInterestRateModel($.irm);
        if (multiplier < irm_.minimumMarketMultiplier() || multiplier > irm_.maximumMarketMultiplier()) {
            revert IInterestRateModel.InvalidMultiplier();
        }
        $.marketMultiplier = multiplier;
        emit SetMarketMultiplier(multiplier);
    }

    /// @inheritdoc IBaseMarket
    function name() public view returns (string memory nameString) {
        BaseMarketStorage storage $ = _getBaseMarketStorage();
        nameString = $.name;
    }

    /// @inheritdoc IBaseMarket
    function stablecoin() public view returns (address stablecoinAddress) {
        BaseMarketStorage storage $ = _getBaseMarketStorage();
        stablecoinAddress = $.stablecoin;
    }

    /// @inheritdoc IBaseMarket
    function irm() public view returns (address irmAddress) {
        BaseMarketStorage storage $ = _getBaseMarketStorage();
        irmAddress = $.irm;
    }

    /// @inheritdoc IBaseMarket
    function registry() public view returns (address registryAddress) {
        BaseMarketStorage storage $ = _getBaseMarketStorage();
        registryAddress = $.registry;
    }

    /// @inheritdoc IBaseMarket
    function liquidationThreshold() public view returns (uint256 threshold) {
        BaseMarketStorage storage $ = _getBaseMarketStorage();
        uint256 capital;
        uint256 minimum = type(uint256).max;
        for (uint256 i; i < $.tranches.length; ++i) {
            (uint256 trancheThreshold,) = _assetRisk($.tranches[i].tranche);
            uint256 trancheCapital = ITranche($.tranches[i].tranche).totalCapital();
            threshold += trancheThreshold * trancheCapital;
            capital += trancheCapital;
            if (trancheThreshold < minimum) minimum = trancheThreshold;
        }
        if (capital > 0) threshold /= capital;
        else if ($.tranches.length > 0) threshold = minimum;
    }

    /// @inheritdoc IBaseMarket
    function buffer() public view returns (uint256 bufferValue) {
        BaseMarketStorage storage $ = _getBaseMarketStorage();
        bufferValue = $.buffer;
    }

    /// @inheritdoc IBaseMarket
    function defaultedDebt() public view returns (uint256 amount) {
        amount = _getBaseMarketStorage().defaultedDebt;
    }

    /// @inheritdoc IBaseMarket
    function targetHealth() public view returns (uint256 targetHealthValue) {
        BaseMarketStorage storage $ = _getBaseMarketStorage();
        targetHealthValue = $.targetHealth;
    }

    /// @inheritdoc IBaseMarket
    function loanToValue() public view returns (uint256 loanToValueRatio) {
        BaseMarketStorage storage $ = _getBaseMarketStorage();
        loanToValueRatio = $.loanToValue;
    }

    /// @inheritdoc IBaseMarket
    function marketMultiplier() public view returns (uint256 multiplier) {
        multiplier = _getBaseMarketStorage().marketMultiplier;
        if (multiplier == 0) multiplier = 1e27;
    }

    /// @inheritdoc IBaseMarket
    function tranches() public view returns (Tranche[] memory) {
        BaseMarketStorage storage $ = _getBaseMarketStorage();
        return $.tranches;
    }

    /// @inheritdoc IBaseMarket
    function totalDebt() public view virtual returns (uint256) { }

    /// @inheritdoc IBaseMarket
    function debtLiquidationThreshold() public view returns (uint256 threshold) {
        BaseMarketStorage storage $ = _getBaseMarketStorage();
        for (uint256 i; i < $.tranches.length; ++i) {
            (uint256 trancheThreshold,) = _assetRisk($.tranches[i].tranche);
            threshold += ITranche($.tranches[i].tranche).totalCapital().rayMul(trancheThreshold);
        }
    }

    /// @inheritdoc IBaseMarket
    function healthiness() public view returns (uint256) {
        uint256 debt = totalDebt();
        if (debt == 0) return 1e27;
        return Math.mulDiv(debtLiquidationThreshold(), WadRayMath.RAY, debt, Math.Rounding.Floor);
    }

    /// @inheritdoc IBaseMarket
    function utilization() public view returns (uint256) {
        uint256 credit = creditLimit();
        if (credit == 0) return 0;
        return totalDebt().rayDiv(credit);
    }

    /// @inheritdoc IBaseMarket
    function maxLiquidatable() public view returns (uint256 liquidatable) {
        uint256 debt = totalDebt();
        (liquidatable,,) = _maxLiquidatable(debt);
        liquidatable = _withDefaulted(liquidatable, debt);
    }

    /// @dev Walk the waterfall junior first, as {_liquidate} slashes, clearing each tranche at its
    /// own threshold and bonus until the market reaches its target health or the capital runs out.
    /// @param debt The outstanding debt in stablecoin units (18 decimals)
    /// @return liquidatable The maximum debt that may be repaid
    /// @return debtThreshold The debt capacity at the liquidation threshold, before liquidation
    /// @return perDebts Each tranche's {_slashPerDebt}, in tranche order, for {_liquidate}
    function _maxLiquidatable(uint256 debt)
        private
        view
        returns (uint256 liquidatable, uint256 debtThreshold, uint256[] memory perDebts)
    {
        BaseMarketStorage storage $ = _getBaseMarketStorage();
        uint256[] memory capitals = new uint256[]($.tranches.length);
        uint256[] memory thresholds = new uint256[](capitals.length);
        perDebts = new uint256[](capitals.length);
        for (uint256 i; i < capitals.length; ++i) {
            uint256 bonus;
            (thresholds[i], bonus) = _assetRisk($.tranches[i].tranche);
            perDebts[i] = _slashPerDebt(bonus);
            capitals[i] = ITranche($.tranches[i].tranche).totalCapital();
            debtThreshold += capitals[i].rayMul(thresholds[i]);
        }
        if (debt <= debtThreshold) return (0, debtThreshold, perDebts);

        uint256 target = $.targetHealth;
        uint256 threshold = debtThreshold;
        for (uint256 i = capitals.length; i > 0;) {
            i--;
            uint256 targetDebt = target.rayMul(debt);
            if (targetDebt <= threshold) break;
            uint256 needed = (targetDebt - threshold).rayDiv(target - perDebts[i].rayMul(thresholds[i]));
            uint256 available = Math.min(debt, capitals[i].rayDiv(perDebts[i]));
            if (needed <= available) return (liquidatable + needed, debtThreshold, perDebts);
            liquidatable += available;
            debt -= available;
            threshold -= capitals[i].rayMul(thresholds[i]);
        }
    }

    /// @inheritdoc IBaseMarket
    function recoverableDebt() public view returns (uint256 recoverable) {
        BaseMarketStorage storage $ = _getBaseMarketStorage();
        for (uint256 i; i < $.tranches.length; ++i) {
            (, uint256 bonus) = _assetRisk($.tranches[i].tranche);
            recoverable += ITranche($.tranches[i].tranche).totalCapital().rayDiv(_slashPerDebt(bonus));
        }
    }

    /// @inheritdoc IBaseMarket
    function unrecoverableDebt() public view returns (uint256 unrecoverable) {
        uint256 debt = totalDebt();
        uint256 recoverable = recoverableDebt();
        if (debt > recoverable) unrecoverable = debt - recoverable;
    }

    /// @inheritdoc IBaseMarket
    function lockedValue(address tranche) public view returns (uint256 value) {
        uint256 debt = totalDebt();
        // nothing to lock, and walking the stack would price every junior for no reason
        if (debt == 0) return 0;

        BaseMarketStorage storage $ = _getBaseMarketStorage();
        uint256 length = $.tranches.length;
        uint256 index;
        while (index < length && $.tranches[index].tranche != tranche) ++index;
        // a removed tranche backs nothing, so its exits must not wait on the listed tranches' feeds
        if (index == length) return 0;
        // a declared default holds every listed tranche until it is liquidated or written off
        if ($.defaultedDebt > 0) return ITranche(tranche).totalCapital();

        for (uint256 i = length - 1; i > index; --i) {
            uint256 backing = _backing($.tranches[i].tranche);
            if (backing >= debt) return 0;
            debt -= backing;
        }
        (uint256 threshold,) = _assetRisk(tranche);
        uint256 ratio = _creditRatio(threshold);
        // a tranche whose asset backs no credit cannot cover the rest, so all of it stays
        if (ratio == 0) return ITranche(tranche).totalCapital();
        value = Math.mulDiv(debt, WadRayMath.RAY, ratio, Math.Rounding.Ceil);
    }

    /// @inheritdoc IBaseMarket
    function totalCapital() public view returns (uint256 capital) {
        BaseMarketStorage storage $ = _getBaseMarketStorage();
        for (uint256 i; i < $.tranches.length; ++i) {
            capital += ITranche($.tranches[i].tranche).totalCapital();
        }
    }

    /// @inheritdoc IBaseMarket
    function availableCredit() public view virtual returns (uint256 credit) {
        uint256 debt = totalDebt();
        uint256 limit = creditLimit();
        credit = debt < limit ? limit - debt : 0;
    }

    /// @inheritdoc IBaseMarket
    function creditLimit() public view returns (uint256 limit) {
        BaseMarketStorage storage $ = _getBaseMarketStorage();
        for (uint256 i; i < $.tranches.length; ++i) {
            (uint256 threshold,) = _assetRisk($.tranches[i].tranche);
            limit += ITranche($.tranches[i].tranche).capitalLimit()
                .rayMul(Math.min($.loanToValue, _creditRatio(threshold)));
        }
    }

    /// @dev Mint credit-backed stablecoin to the recipient
    /// @param recipient The account receiving the minted principal
    /// @param principal The amount of credit-backed stablecoin to mint
    function _borrow(address recipient, uint256 principal) internal {
        _requireNotDefaulted();
        BaseMarketStorage storage $ = _getBaseMarketStorage();
        IStablecoin($.stablecoin).mintCreditBacked(recipient, principal);
        emit Borrow(recipient, principal);
    }

    /// @dev Burn credit-backed stablecoin from the caller
    /// @param amount The amount of credit-backed stablecoin to burn, in stablecoin units (18 decimals)
    function _repay(uint256 amount) internal {
        BaseMarketStorage storage $ = _getBaseMarketStorage();
        IStablecoin($.stablecoin).burnCreditBacked(msg.sender, amount);
        emit Repay(msg.sender, amount);
    }

    /// @dev Collateral released per unit of debt repaid from a tranche: `1 + liquidationBonus`, at par.
    /// @param bonus The liquidation bonus of the tranche's asset, in ray decimals
    /// @return perDebt The collateral value released per unit of debt, in ray decimals
    function _slashPerDebt(uint256 bonus) private pure returns (uint256 perDebt) {
        perDebt = 1e27 + bonus;
    }

    /// @dev Check health and size liquidation using the same capital valuation and debt balance.
    /// @param debt The outstanding debt before liquidation in stablecoin units (18 decimals)
    /// @return liquidatable The maximum debt that may be repaid
    /// @return perDebts Each tranche's {_slashPerDebt}, in tranche order, for {_liquidate}
    function _checkLiquidation(uint256 debt) internal view returns (uint256 liquidatable, uint256[] memory perDebts) {
        if (debt == 0) revert Healthy();
        uint256 debtThreshold;
        (liquidatable, debtThreshold, perDebts) = _maxLiquidatable(debt);
        liquidatable = _withDefaulted(liquidatable, debt);
        if (debtThreshold >= debt && liquidatable == 0) revert Healthy();
    }

    /// @dev Raise a liquidation cap to the defaulted debt, which may be liquidated whatever the
    /// market's health, up to what the collateral can recover
    /// @param liquidatable The health-based cap in stablecoin units (18 decimals)
    /// @param debt The outstanding debt in stablecoin units (18 decimals)
    /// @return The larger of the two caps
    function _withDefaulted(uint256 liquidatable, uint256 debt) private view returns (uint256) {
        uint256 defaulted = Math.min(_getBaseMarketStorage().defaultedDebt, debt);
        if (defaulted <= liquidatable) return liquidatable;
        return Math.min(defaulted, recoverableDebt());
    }

    /// @dev Increase the defaulted debt, capped so it never exceeds {totalDebt}
    /// @param $ The market storage
    /// @param amount The newly defaulted debt, in stablecoin units (18 decimals)
    function _increaseDefaulted(BaseMarketStorage storage $, uint256 amount) private {
        uint256 remaining = totalDebt() - $.defaultedDebt;
        if (amount > remaining) amount = remaining;
        if (amount == 0) return;
        $.defaultedDebt += amount;
        emit IncreaseDefaulted(amount);
    }

    /// @dev Reduce the defaulted debt by debt that has been liquidated or written off
    /// @param $ The market storage
    /// @param amount The debt cleared, in stablecoin units (18 decimals)
    function _reduceDefaulted(BaseMarketStorage storage $, uint256 amount) private {
        uint256 defaulted = $.defaultedDebt;
        if (amount > defaulted) amount = defaulted;
        if (amount == 0) return;
        $.defaultedDebt = defaulted - amount;
        emit ReduceDefaulted(amount);
    }

    /// @dev Debt the borrower may repay, leaving the defaulted debt for liquidation or write-off
    /// @param debt The outstanding debt in stablecoin units (18 decimals)
    /// @return The repayable debt in stablecoin units (18 decimals)
    function _repayable(uint256 debt) internal view returns (uint256) {
        return debt - Math.min(_getBaseMarketStorage().defaultedDebt, debt);
    }

    /// @dev Revert while defaulted debt is outstanding, so new debt cannot dilute the loss
    function _requireNotDefaulted() internal view {
        if (_getBaseMarketStorage().defaultedDebt > 0) revert Defaulted();
    }

    /// @dev Repay debt and slash tranche collateral within the cap returned by {_checkLiquidation}.
    /// The caller must check health and calculate the cap before changing the debt balance.
    /// @param recipient The account receiving slashed collateral
    /// @param amount The debt the caller is offering to repay, in stablecoin units (18 decimals)
    /// @param liquidatable The maximum repayment returned by {_checkLiquidation}
    /// @param perDebts The per-tranche slash rates returned by {_checkLiquidation}
    /// @return repaid The debt actually repaid, in stablecoin units (18 decimals)
    /// @return slashed The collateral value slashed, in USD (18 decimals)
    function _liquidate(address recipient, uint256 amount, uint256 liquidatable, uint256[] memory perDebts)
        internal
        returns (uint256 repaid, uint256 slashed)
    {
        BaseMarketStorage storage $ = _getBaseMarketStorage();
        repaid = Math.min(amount, liquidatable);
        if (repaid == 0) return (0, 0);

        _repay(repaid);
        _reduceDefaulted($, repaid);

        // Each slash reports only the value it delivered, at that tranche's bonus. Only an
        // exhausted tranche offers its remainder to the next; a rounding remainder is uncollected.
        uint256 uncovered = repaid;
        for (uint256 i = $.tranches.length; i > 0;) {
            i--;
            uint256 toSlash = uncovered.rayMul(perDebts[i]);
            (uint256 slashedAmount, bool exhausted) = ITranche($.tranches[i].tranche).slash(toSlash, recipient);
            slashed += slashedAmount;
            if (!exhausted || slashedAmount == toSlash) break;
            uncovered -= Math.min(uncovered, slashedAmount.rayDiv(perDebts[i]));
            if (uncovered == 0) break;
        }

        emit Liquidate(msg.sender, recipient, repaid, slashed);
    }

    /// @dev Record at most the pre-write-off shortfall as bad debt. The market must already be
    /// unhealthy; positive {unrecoverableDebt} alone does not permit writing off a healthy market.
    /// Callers then reduce their debt without slashing collateral. The remaining debt may be
    /// healthy, blocking liquidation while health stays at or above one ray unless defaulted debt
    /// remains. No borrowing pause is imposed beyond {Defaulted}; future draws remain subject to
    /// {creditLimit}.
    /// @param amount The amount of debt to write off
    function _writeOff(uint256 amount) internal {
        BaseMarketStorage storage $ = _getBaseMarketStorage();
        if (healthiness() >= 1e27) revert Healthy();
        if (amount == 0) revert InvalidAmount();
        if (amount > unrecoverableDebt()) revert ExceedsUnrecoverableDebt();
        IStablecoin($.stablecoin).recognizeBadDebtInCredit(amount);
        _reduceDefaulted($, amount);
        // callers have not yet reduced their books; subtract here so the log is post-write-off
        emit WriteOff(msg.sender, amount, totalDebt() - amount);
    }

    /// @dev Floating realises outstanding premium under the current list first.
    /// Fixed has nothing outstanding: term premium is charged when it is minted.
    function _beforeTrancheChange() internal virtual { }

    /// @dev A tranche's liquidation parameters, read live from the IRM by its asset
    /// @param tranche The tranche to read
    /// @return threshold The asset's liquidation threshold in ray decimals
    /// @return bonus The asset's liquidation bonus in ray decimals
    function _assetRisk(address tranche) private view returns (uint256 threshold, uint256 bonus) {
        (threshold, bonus) = IInterestRateModel(_getBaseMarketStorage().irm).assetRisk(ITranche(tranche).asset());
    }

    /// @dev Credit per unit of capital at a liquidation threshold: `threshold - buffer`, or zero
    /// @param threshold The liquidation threshold in ray decimals
    /// @return ratio The credit ratio in ray decimals
    function _creditRatio(uint256 threshold) private view returns (uint256 ratio) {
        uint256 bufferValue = _getBaseMarketStorage().buffer;
        if (threshold > bufferValue) ratio = threshold - bufferValue;
    }

    /// @dev Debt a tranche can back while tranches exit: its capped capital at its credit ratio,
    /// rounded down so an exit cannot start from an overstated backing
    /// @param tranche The tranche to value
    /// @return backing The debt backed in stablecoin units (18 decimals)
    function _backing(address tranche) private view returns (uint256 backing) {
        (uint256 threshold,) = _assetRisk(tranche);
        backing = Math.mulDiv(_cappedCapital(tranche), _creditRatio(threshold), WadRayMath.RAY);
    }

    /// @dev A tranche's capital up to its cap, as in {creditLimit}, so capital governance has not
    /// priced in cannot stand in for capital it has
    /// @param tranche The tranche to value
    /// @return capital The capped capital in USD (18 decimals)
    function _cappedCapital(address tranche) private view returns (uint256 capital) {
        capital = Math.min(ITranche(tranche).totalCapital(), ITranche(tranche).maxCapital());
    }

    /// @dev Set the tranches and weights
    /// @param _tranches The tranches and their weights, index 0 is most senior
    function _setTranches(Tranche[] memory _tranches) internal {
        if (_tranches.length > MarketLimits.MAX_TRANCHES) revert TooManyTranches();
        _beforeTrancheChange();
        BaseMarketStorage storage $ = _getBaseMarketStorage();
        delete $.tranches;
        uint256 totalWeight;
        for (uint256 i; i < _tranches.length; ++i) {
            if (_tranches[i].tranche == address(0)) revert ZeroAddress();
            if (ITranche(_tranches[i].tranche).market() != address(this)) revert InvalidMarket();
            for (uint256 j; j < i; ++j) {
                if (_tranches[j].tranche == _tranches[i].tranche) revert TrancheAlreadySet();
            }
            $.tranches.push(_tranches[i]);
            totalWeight += _tranches[i].weight;
            emit SetTranche(_tranches[i].tranche, _tranches[i].weight, i);
        }
        if (totalWeight != 1e27) revert InvalidTrancheWeightsTotal();
        if (healthiness() < 1e27) revert Unhealthy();
    }

    /// @dev Check available credit before a borrow
    /// @param credit The credit available
    /// @param principal The principal requested, or `type(uint256).max` for the full credit
    /// @return actualPrincipal The principal that will be drawn
    function _creditCheck(uint256 credit, uint256 principal) internal pure returns (uint256 actualPrincipal) {
        if (principal == 0) revert InvalidPrincipal();
        actualPrincipal = principal == type(uint256).max ? credit : principal;
        // a maximum with no credit left is the same shortfall as an amount above it
        if (actualPrincipal == 0 || actualPrincipal > credit) revert InsufficientLiquidity();
    }

    /// @dev Check debt before a repayment
    /// @param debt The outstanding debt
    /// @param repayAmount The amount offered, or `type(uint256).max` for the full debt
    /// @return actualToRepay The amount that will be repaid
    function _debtCheck(uint256 debt, uint256 repayAmount) internal pure returns (uint256 actualToRepay) {
        if (repayAmount == type(uint256).max) actualToRepay = debt;
        else actualToRepay = Math.min(debt, repayAmount);
        if (actualToRepay == 0) revert InvalidAmount();
    }

    /// @dev Charge the premium
    /// @dev The protocol fee configured on the registry is taken off each leg first and minted
    /// to the fee receiver in cUSD; the borrower's charge is unchanged, only its split. Alive
    /// tranches that still hold assets and have opted-in shares take their weight of the
    /// remaining underwriter premium. Killed or empty tranches do not: a dust remainder after a
    /// slash must not keep a senior's weight. Ineligible weight goes to the senior if it still
    /// earns, or vests on the stablecoin. Already-funded premium is not touched. Eligibility does
    /// not price collateral, so an oracle outage cannot block a charge or a repayment.
    /// @param liquidityPremium The amount of liquidity premium to charge
    /// @param underwriterPremium The amount of underwriter premium to charge
    function _chargePremium(uint256 liquidityPremium, uint256 underwriterPremium) internal {
        BaseMarketStorage storage $ = _getBaseMarketStorage();

        (uint256 liquidityFee, uint256 underwriterFee) = _chargeProtocolFee(liquidityPremium, underwriterPremium);
        liquidityPremium -= liquidityFee;
        underwriterPremium -= underwriterFee;

        if (liquidityPremium > 0) {
            IStablecoin($.stablecoin).fundCreditBacked(liquidityPremium);
            emit ChargeLiquidityPremium(liquidityPremium);
        }

        if (underwriterPremium == 0) return;

        uint256 remaining = underwriterPremium;
        bool seniorActive;
        uint256 length = $.tranches.length;
        for (uint256 i; i < length; ++i) {
            address tranche = $.tranches[i].tranche;
            if (!_earnsPremium(tranche)) continue;
            if (i == 0) {
                seniorActive = true;
                continue;
            }
            uint256 premium = underwriterPremium.rayMul($.tranches[i].weight);
            if (premium > remaining) premium = remaining;
            if (premium == 0) continue;
            remaining -= premium;
            IStablecoin($.stablecoin).mintCreditBacked(tranche, premium);
            ITranche(tranche).fund(premium);
            emit ChargeUnderwriterPremium(tranche, premium);
        }

        if (remaining == 0) return;

        if (seniorActive) {
            address senior = $.tranches[0].tranche;
            IStablecoin($.stablecoin).mintCreditBacked(senior, remaining);
            ITranche(senior).fund(remaining);
            emit ChargeUnderwriterPremium(senior, remaining);
        } else {
            IStablecoin($.stablecoin).fundCreditBacked(remaining);
            emit ChargeLiquidityPremium(remaining);
        }
    }

    /// @dev Take the protocol fee off both premium legs and mint it to the fee receiver
    /// @dev Read live from the registry so one governor setting covers every market. A zero
    /// receiver or zero rates charge nothing. The fee is credit-backed cUSD like the premium it
    /// comes from, so total minted premium still equals reported debt growth.
    /// @param liquidityPremium The liquidity premium before the fee
    /// @param underwriterPremium The underwriter premium before the fee
    /// @return liquidityFee The fee taken from the liquidity premium
    /// @return underwriterFee The fee taken from the underwriter premium
    function _chargeProtocolFee(uint256 liquidityPremium, uint256 underwriterPremium)
        private
        returns (uint256 liquidityFee, uint256 underwriterFee)
    {
        BaseMarketStorage storage $ = _getBaseMarketStorage();
        (address receiver, uint256 liquidityRate, uint256 underwriterRate) = IRegistry($.registry).protocolFee();
        if (receiver == address(0)) return (0, 0);

        liquidityFee = liquidityPremium.rayMul(liquidityRate);
        underwriterFee = underwriterPremium.rayMul(underwriterRate);
        uint256 fee = liquidityFee + underwriterFee;
        if (fee == 0) return (0, 0);

        IStablecoin($.stablecoin).mintCreditBacked(receiver, fee);
        emit ChargeProtocolFee(receiver, liquidityFee, underwriterFee);
    }

    /// @dev New underwriting premium is for holdings that still back the market and can be claimed.
    /// A killed tranche is retired even if a dust of assets remains; paying it its full weight
    /// would let a 0.5-token dead senior out-earn a live junior. Shares survive a wipeout, so
    /// {IPremiumVesting-stakedSupply} alone would keep paying it too. Holdings are
    /// {ITranche-totalAssets}, not {ITranche-totalCapital}: a missing price must not brick
    /// {FloatingMarket-repay} or {IFloatingMarket-chargePremium}.
    /// @param tranche The tranche being considered
    /// @return eligible Whether the tranche should receive a fresh allocation
    function _earnsPremium(address tranche) private view returns (bool eligible) {
        if (ITranche(tranche).killed()) return false;
        if (IPremiumVesting(tranche).stakedSupply() == 0) return false;
        eligible = ITranche(tranche).totalAssets() > 0;
    }
}
