// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.36;

import { IInterestRateModel } from "../interfaces/IInterestRateModel.sol";
import { IStablecoin } from "../interfaces/IStablecoin.sol";
import { MarketLimits } from "../utils/MarketLimits.sol";
import { MathUtils } from "../utils/MathUtils.sol";
import { WadRayMath } from "../utils/WadRayMath.sol";
import {
    AccessManagedUpgradeable
} from "@openzeppelin/contracts-upgradeable/access/manager/AccessManagedUpgradeable.sol";
import { UUPSUpgradeable } from "@openzeppelin/contracts-upgradeable/proxy/utils/UUPSUpgradeable.sol";

/// @title InterestRateModel
/// @author kexley, Cap Labs
/// @notice Variable and fixed interest rates for the stablecoin
contract InterestRateModel layout at erc7201("cap.storage.InterestRateModel")
    is
    IInterestRateModel,
    AccessManagedUpgradeable,
    UUPSUpgradeable
{
    using WadRayMath for uint256;

    /// @inheritdoc IInterestRateModel
    address public stablecoin;

    /// @inheritdoc IInterestRateModel
    Slopes public liquiditySlopes;

    /// @inheritdoc IInterestRateModel
    uint256 public termMultiplierSlope;

    /// @inheritdoc IInterestRateModel
    uint256 public minimumMarketMultiplier;

    /// @inheritdoc IInterestRateModel
    uint256 public maximumMarketMultiplier;

    /// @inheritdoc IInterestRateModel
    uint256 public maximumUnderwriterRate;

    /// @inheritdoc IInterestRateModel
    RateData public liquidityData;

    /// @inheritdoc IInterestRateModel
    mapping(address market => RateData data) public underwriterData;

    /// @inheritdoc IInterestRateModel
    mapping(address asset => AssetRisk risk) public assetRisk;

    /// @inheritdoc IInterestRateModel
    uint256 public buffer;

    /// @inheritdoc IInterestRateModel
    uint256 public targetHealth;

    /// @inheritdoc IInterestRateModel
    UtilizationAverage public utilizationAverage;

    /// @inheritdoc IInterestRateModel
    uint256 public averagingPeriod;

    /// @inheritdoc IInterestRateModel
    uint256 public retentionPerSecond;

    /// @inheritdoc IInterestRateModel
    uint256 public constant MINIMUM_AVERAGING_PERIOD = 5 minutes;

    /// @inheritdoc IInterestRateModel
    uint256 public constant MAXIMUM_AVERAGING_PERIOD = 1 days;

    /// @custom:oz-upgrades-unsafe-allow constructor
    /// @dev Implementation only. The live model is the UUPS proxy.
    constructor() {
        _disableInitializers();
    }

    /// @inheritdoc IInterestRateModel
    function initialize(
        address _authority,
        address _stablecoin,
        uint256 _minimumMarketMultiplier,
        uint256 _maximumMarketMultiplier,
        uint256 _maximumUnderwriterRate,
        uint256 _averagingPeriod,
        uint256 _buffer,
        uint256 _targetHealth,
        Slopes memory _liquiditySlopes
    ) external initializer {
        __AccessManaged_init(_authority);
        // the multiplier band has no setter, and an unset market reads as one ray, so the band must
        // contain one ray. That also rules out an inverted band, which would leave every
        // {IBaseMarket-setMarketMultiplier} permanently unsatisfiable with no way to repair it
        if (
            _minimumMarketMultiplier > 1e27 || _maximumMarketMultiplier < 1e27
                || _maximumMarketMultiplier > MarketLimits.MAX_MULTIPLIER
        ) revert InvalidMultiplier();
        if (_maximumUnderwriterRate > MarketLimits.MAX_RATE) revert InvalidRate();
        stablecoin = _stablecoin;
        minimumMarketMultiplier = _minimumMarketMultiplier;
        maximumMarketMultiplier = _maximumMarketMultiplier;
        maximumUnderwriterRate = _maximumUnderwriterRate;
        liquidityData.index = 1e27;
        liquidityData.lastUpdate = block.timestamp;
        // the stablecoin is deployed after this and its address only precomputed, so there is
        // nothing to observe yet. Start the clock so the first accrual credits the interval from
        // deployment rather than from the epoch
        utilizationAverage.lastUpdate = block.timestamp;
        _setAveragingPeriod(_averagingPeriod);
        _setBuffer(_buffer);
        _setTargetHealth(_targetHealth);
        _setLiquiditySlopes(_liquiditySlopes);
    }

    /// @inheritdoc IInterestRateModel
    function updateLiquidityRate() external {
        _updateLiquidityRate();
    }

    /// @inheritdoc IInterestRateModel
    function setLiquiditySlopes(Slopes memory _slopes) external restricted {
        _setLiquiditySlopes(_slopes);
        _updateLiquidityRate();
    }

    /// @inheritdoc IInterestRateModel
    function liquidityRate() public view returns (uint256 rate) {
        rate = liquidityData.ratePerYear;
    }

    /// @inheritdoc IInterestRateModel
    function updateUnderwriterRate(uint256 rate) external restricted {
        if (rate > maximumUnderwriterRate) revert InvalidRate();
        address market = msg.sender;
        _checkpointUnderwriter(market);
        underwriterData[market].ratePerYear = rate;
        emit UpdateUnderwriterRate(market, rate);
    }

    /// @inheritdoc IInterestRateModel
    function updateUnderwriterIndex(address market) external {
        _checkpointUnderwriter(market);
    }

    /// @inheritdoc IInterestRateModel
    function underwriterIndex(address market) public view returns (uint256 index) {
        index = _index(underwriterData[market]);
    }

    /// @inheritdoc IInterestRateModel
    function underwriterRate(address market) public view returns (uint256 rate) {
        rate = underwriterData[market].ratePerYear;
    }

    /// @inheritdoc IInterestRateModel
    function liquidityIndex() public view returns (uint256 index) {
        index = _index(liquidityData);
    }

    /// @inheritdoc IInterestRateModel
    function setTermMultiplierSlope(uint256 _slope) external restricted {
        if (_slope > MarketLimits.MAX_MULTIPLIER - 1e27) revert InvalidMultiplier();
        _requireRateCeiling(liquiditySlopes, _slope);
        termMultiplierSlope = _slope;
        emit SetTermMultiplierSlope(_slope);
    }

    /// @inheritdoc IInterestRateModel
    function fixedRatesAfterMint(address market, uint256 termUtilization, uint256 mintAmount)
        public
        view
        returns (uint256 liquidity, uint256 underwriter)
    {
        liquidity = _nextLiquidityRate(averageUtilizationAfterMint(mintAmount)).rayMul(termMultiplier(termUtilization));
        underwriter = underwriterRate(market);
    }

    /// @inheritdoc IInterestRateModel
    function termMultiplier(uint256 termUtilization) public view returns (uint256 multiplier) {
        // at or beyond the maximum term, pay the plain liquidity rate
        if (termUtilization >= 1e27) return 1e27;
        multiplier = 1e27 + termMultiplierSlope.rayMul(1e27 - termUtilization);
    }

    /// @inheritdoc IInterestRateModel
    function setAssetRisk(address asset, uint256 _liquidationThreshold, uint256 _liquidationBonus) external restricted {
        if (_liquidationThreshold <= MarketLimits.MIN_BUFFER || _liquidationThreshold > MarketLimits.MAX_LT) {
            revert InvalidLiquidationThreshold();
        }
        if (_liquidationBonus > MarketLimits.MAX_LIQUIDATION_BONUS) revert InvalidLiquidationBonus();
        if (_liquidationThreshold.rayMul(1e27 + _liquidationBonus) >= 1e27) revert InvalidLiquidationThreshold();
        assetRisk[asset] =
            AssetRisk({ liquidationThreshold: _liquidationThreshold, liquidationBonus: _liquidationBonus });
        emit SetAssetRisk(asset, _liquidationThreshold, _liquidationBonus);
    }

    /// @inheritdoc IInterestRateModel
    function setBuffer(uint256 _buffer) external restricted {
        _setBuffer(_buffer);
    }

    /// @inheritdoc IInterestRateModel
    function setTargetHealth(uint256 _targetHealth) external restricted {
        _setTargetHealth(_targetHealth);
    }

    /// @dev Shared with {initialize}. Must be at least 10% and strictly below the maximum liquidation threshold.
    /// @param _buffer The default liquidation buffer in ray decimals
    function _setBuffer(uint256 _buffer) internal {
        if (_buffer < MarketLimits.MIN_BUFFER || _buffer >= MarketLimits.MAX_LT) revert InvalidBuffer();
        buffer = _buffer;
        emit SetBuffer(_buffer);
    }

    /// @dev Shared with {initialize}. Bounds match {IBaseMarket-setTargetHealth}.
    /// @param _targetHealth The default target health in ray decimals
    function _setTargetHealth(uint256 _targetHealth) internal {
        if (_targetHealth < MarketLimits.MIN_TARGET_HEALTH || _targetHealth > MarketLimits.MAX_TARGET_HEALTH) {
            revert InvalidTargetHealth();
        }
        targetHealth = _targetHealth;
        emit SetTargetHealth(_targetHealth);
    }

    /// @inheritdoc IInterestRateModel
    function setAveragingPeriod(uint256 _averagingPeriod) external restricted {
        // settle the running interval under the old window first
        _accrueAverage();
        _setAveragingPeriod(_averagingPeriod);
    }

    /// @dev Shared with {initialize}. Banded at both ends.
    /// @param _averagingPeriod The averaging period in seconds
    function _setAveragingPeriod(uint256 _averagingPeriod) internal {
        if (_averagingPeriod < MINIMUM_AVERAGING_PERIOD || _averagingPeriod > MAXIMUM_AVERAGING_PERIOD) {
            revert InvalidAveragingPeriod();
        }
        averagingPeriod = _averagingPeriod;
        // per-second retention; residual after one window is ~1/e
        retentionPerSecond = 1e27 - 1e27 / _averagingPeriod;
        emit SetAveragingPeriod(_averagingPeriod);
    }

    /// @dev {MarketLimits-MAX_RATE} bounds the rate a borrower actually pays: the top of the curve times the
    /// largest market and term multipliers, plus the largest underwriter rate. The term multiplier is at
    /// least one ray, so this also bounds floating loans, which pay no term multiplier.
    /// @param _slopes The rate curve in ray decimals
    /// @param _termSlope The term multiplier slope in ray decimals
    function _requireRateCeiling(Slopes memory _slopes, uint256 _termSlope) internal view {
        uint256 top = (_slopes.base + _slopes.slope0 + _slopes.slope1).rayMul(maximumMarketMultiplier);
        if (top.rayMul(1e27 + _termSlope) + maximumUnderwriterRate > MarketLimits.MAX_RATE) revert InvalidSlopes();
    }

    /// @dev Shared with {initialize}. The kink must not exceed one ray, and the effective rate must not
    /// exceed {MarketLimits-MAX_RATE}; see {_requireRateCeiling}.
    /// @param _slopes The rate curve in ray decimals
    function _setLiquiditySlopes(Slopes memory _slopes) internal {
        if (_slopes.kink > 1e27) revert InvalidSlopes();
        _requireRateCeiling(_slopes, termMultiplierSlope);
        liquiditySlopes = _slopes;
        emit SetLiquiditySlopes(_slopes);
    }

    /// @inheritdoc IInterestRateModel
    function averageSupplies() public view returns (uint256 credit, uint256 supply) {
        UtilizationAverage memory average = utilizationAverage;
        uint256 weight = _averagingWeight(block.timestamp - average.lastUpdate);
        credit = _carry(average.credit, average.observedCredit, weight);
        supply = _carry(average.supply, average.observedSupply, weight);
    }

    /// @inheritdoc IInterestRateModel
    function averageUtilization() public view returns (uint256 rate) {
        (uint256 credit, uint256 supply) = averageSupplies();
        rate = _ratio(credit, supply);
    }

    /// @inheritdoc IInterestRateModel
    function unsmoothedCredit() public view returns (uint256 amount) {
        (uint256 credit,) = averageSupplies();
        (uint256 liveCredit,) = IStablecoin(stablecoin).supplies();
        if (liveCredit > credit) amount = liveCredit - credit;
    }

    /// @inheritdoc IInterestRateModel
    function averageUtilizationAfterMint(uint256 mintAmount) public view returns (uint256 rate) {
        (uint256 credit, uint256 supply) = averageSupplies();
        // Borrowed cUSD can be redeemed for reserve straight away, so a draw is priced as if its
        // cash has left: it raises credit, not supply. Credit already minted but not yet absorbed
        // into the average (a same-block borrow, or the residual of a recent one) is treated the
        // same way. The stablecoin counts bad debt as credit, so a freshly recognized reserve loss
        // is priced in too. Reserve-only moves do not appear in the credit gap, so a flash deposit
        // still cannot suppress the price. Above one ray is capped in {_nextLiquidityRate}.
        (uint256 liveCredit,) = IStablecoin(stablecoin).supplies();
        if (liveCredit > credit) credit = liveCredit;
        credit += mintAmount;
        // with no supply at all, any draw is entirely credit
        rate = supply == 0 && credit > 0 ? 1e27 : _ratio(credit, supply);
    }

    /// @dev Fold elapsed time into the averages, then set the liquidity rate from
    /// live utilization. Permissionless via {updateLiquidityRate}.
    function _updateLiquidityRate() internal {
        _accrueAverage();
        liquidityData.index = _index(liquidityData);
        liquidityData.lastUpdate = block.timestamp;
        uint256 utilization = IStablecoin(stablecoin).utilizationRate();
        liquidityData.ratePerYear = _nextLiquidityRate(utilization);
        emit LiquidityRateUpdated(liquidityData.ratePerYear, liquidityData.index);
    }

    /// @dev Fold the prior observation into the averages when time has passed, then
    /// store the live supplies as the new observation.
    function _accrueAverage() internal {
        UtilizationAverage memory average = utilizationAverage;

        uint256 elapsed = block.timestamp - average.lastUpdate;
        if (elapsed > 0) {
            uint256 weight = _averagingWeight(elapsed);
            utilizationAverage.credit = _carry(average.credit, average.observedCredit, weight);
            utilizationAverage.supply = _carry(average.supply, average.observedSupply, weight);
            utilizationAverage.lastUpdate = block.timestamp;
        }

        (uint256 credit, uint256 supply) = IStablecoin(stablecoin).supplies();
        if (credit != average.observedCredit) utilizationAverage.observedCredit = credit;
        if (supply != average.observedSupply) utilizationAverage.observedSupply = supply;
    }

    /// @dev Share of the distance to the observation earned over `elapsed`. Compounds,
    /// subject to fixed-point rounding in {WadRayMath-rayPow}.
    /// @param elapsed Seconds since the last fold
    /// @return weight Share in ray decimals
    function _averagingWeight(uint256 elapsed) internal view returns (uint256 weight) {
        weight = 1e27 - retentionPerSecond.rayPow(elapsed);
    }

    /// @dev Move an average a `weight` share of the way towards an observation, in either direction
    /// @param average The stored average
    /// @param observed The observation being carried towards
    /// @param weight The share of the distance to travel, in ray decimals
    /// @return carried The average carried forward
    function _carry(uint256 average, uint256 observed, uint256 weight) internal pure returns (uint256 carried) {
        carried = observed > average
            ? average + (observed - average).rayMul(weight)
            : average - (average - observed).rayMul(weight);
    }

    /// @dev Credit over supply, zero when supply is zero.
    /// @param credit The credit-backed supply plus bad debt
    /// @param supply The total supply
    /// @return rate The utilization rate in ray decimals
    function _ratio(uint256 credit, uint256 supply) internal pure returns (uint256 rate) {
        if (supply == 0) return 0;
        rate = credit.rayDiv(supply);
    }

    /// @dev Calculate the liquidity rate based on the utilization
    /// @param utilization The utilization rate in ray decimals
    /// @return rate The liquidity rate per year in ray decimals
    function _nextLiquidityRate(uint256 utilization) internal view returns (uint256 rate) {
        Slopes memory slopes = liquiditySlopes;
        // Averages can briefly read above one ray when credit and supply converge
        // separately. Cap so a kink at full utilization cannot divide by zero, and
        // so the second slope cannot run past 100%.
        if (utilization > 1e27) utilization = 1e27;
        if (utilization <= slopes.kink) {
            uint256 ratio = slopes.kink == 0 ? 0 : utilization.rayDiv(slopes.kink);
            rate = slopes.base + slopes.slope0.rayMul(ratio);
        } else {
            rate = slopes.base + slopes.slope0
                + slopes.slope1.rayMul((utilization - slopes.kink).rayDiv(1e27 - slopes.kink));
        }
    }

    /// @dev Write the live underwriter index and clock. Rate is unchanged.
    /// @param market The market whose index to checkpoint
    function _checkpointUnderwriter(address market) internal {
        underwriterData[market].index = underwriterIndex(market);
        underwriterData[market].lastUpdate = block.timestamp;
        emit UnderwriterIndexUpdated(market, underwriterData[market].index);
    }

    /// @dev Calculate the cumulative index for a given index data
    /// @param data The index data to calculate the cumulative index for
    /// @return index The cumulative index
    function _index(RateData storage data) internal view returns (uint256 index) {
        index = data.index;
        if (index == 0) index = 1e27;
        if (data.lastUpdate != block.timestamp) {
            index = index.rayMul(MathUtils.calculateCompoundedInterest(data.ratePerYear, data.lastUpdate));
        }
    }

    /// @inheritdoc UUPSUpgradeable
    /// @dev Same {restricted} gate as the other setters.
    function _authorizeUpgrade(address) internal override restricted { }
}
