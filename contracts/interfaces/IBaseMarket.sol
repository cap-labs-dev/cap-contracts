// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.36;

/// @title IBaseMarket
/// @author kexley, Cap Labs
/// @notice Shared interface for fixed and floating market implementations
/// @dev Beacon instances. Upgrade via {UpgradeableBeacon-upgradeTo} on the market beacon.
interface IBaseMarket {
    /// @notice A struct representing a tranche
    /// @param tranche The tranche address
    /// @param weight The tranche weight in ray decimals
    struct Tranche {
        address tranche;
        uint256 weight;
    }

    /// @custom:storage-location erc7201:cap.storage.BaseMarket
    /// @param name The market name
    /// @param stablecoin The stablecoin address
    /// @param irm The interest rate model address
    /// @param targetHealth The target health in ray decimals
    /// @param loanToValue The loan-to-value ratio in ray decimals
    /// @param buffer The liquidation buffer in ray decimals
    /// @param tranches The tranches and their weights
    /// @param registry The registry that deployed and configures the market
    /// @param marketMultiplier The liquidity-rate multiplier in ray decimals. Zero reads as one ray.
    struct BaseMarketStorage {
        string name;
        address registry;
        address stablecoin;
        address irm;
        uint256 targetHealth;
        uint256 loanToValue;
        uint256 buffer;
        Tranche[] tranches;
        uint256 marketMultiplier;
        uint256 defaultedDebt;
    }

    /// @notice The loan-to-value ratio exceeds the liquidation threshold minus buffer
    error InvalidLoanToValue();

    /// @notice The buffer is below 10% or is not strictly below the liquidation threshold
    error InvalidBuffer();

    /// @notice The target health is below the minimum allowed value
    error InvalidTargetHealth();

    /// @notice The market or tranche configuration is invalid
    error InvalidMarket();

    /// @notice The address is the zero address
    error ZeroAddress();

    /// @notice The market is healthy and has no defaulted debt, so it cannot be liquidated
    error Healthy();

    /// @notice The market has defaulted debt outstanding
    error Defaulted();

    /// @notice The market has become unhealthy
    error Unhealthy();

    /// @notice The principal amount is zero
    error InvalidPrincipal();

    /// @notice The amount is invalid
    error InvalidAmount();

    /// @notice The market lacks credit for the requested draw or extension
    error InsufficientLiquidity();

    /// @notice The tranche weights do not sum to one ray
    error InvalidTrancheWeightsTotal();

    /// @notice The tranche is already set
    error TrancheAlreadySet();

    /// @notice The market would exceed the fixed limit of ten configured tranches
    error TooManyTranches();

    /// @notice The tranche is not listed on this market
    error TrancheNotSet();

    /// @notice The weights do not match the number of tranches
    error InvalidTrancheCount();

    /// @notice The remaining tranches cannot back the debt
    error Undercovered();

    /// @notice The write off exceeds the debt that liquidation could never recover
    error ExceedsUnrecoverableDebt();

    /// @notice Emitted when assets are borrowed from the market
    /// @param recipient The address receiving the borrowed assets
    /// @param principal The amount borrowed, in stablecoin units (18 decimals)
    event Borrow(address recipient, uint256 principal);

    /// @notice Emitted when debt is repaid to the market
    /// @param caller The address repaying the debt
    /// @param amount The amount repaid, in stablecoin units (18 decimals)
    event Repay(address caller, uint256 amount);

    /// @notice Emitted when debt is liquidated, because the market is unhealthy or has defaulted debt
    /// @param caller The address initiating the liquidation
    /// @param recipient The address receiving slashed collateral
    /// @param repaid The amount of debt repaid, in stablecoin units (18 decimals)
    /// @param valueSlashed The USD value of collateral delivered, 18 decimals, possibly across tokens
    event Liquidate(address caller, address recipient, uint256 repaid, uint256 valueSlashed);

    /// @notice Emitted when unrecoverable debt is written off the market
    /// @param caller The address initiating the write off
    /// @param amount The amount of debt written off, in stablecoin units (18 decimals)
    /// @param remainingDebt The market's debt after the write off, in stablecoin units (18 decimals)
    event WriteOff(address indexed caller, uint256 amount, uint256 remainingDebt);

    /// @notice Emitted when the loan-to-value ratio is updated
    /// @param loanToValue The new loan-to-value ratio in ray decimals
    event SetLoanToValue(uint256 loanToValue);

    /// @notice Emitted when the liquidation buffer is updated
    /// @param buffer The new buffer in ray decimals
    event SetBuffer(uint256 buffer);

    /// @notice The defaulted debt was increased
    /// @param amount The defaulted debt added, in stablecoin units (18 decimals)
    event IncreaseDefaulted(uint256 amount);

    /// @notice The defaulted debt was reduced
    /// @param amount The debt cleared, in stablecoin units (18 decimals)
    event ReduceDefaulted(uint256 amount);

    /// @notice Emitted when the target health is updated
    /// @param targetHealth The new target health in ray decimals
    event SetTargetHealth(uint256 targetHealth);

    /// @notice Emitted when the tranches and their weights are updated
    /// @param tranche The tranche address
    /// @param weight The tranche weight in ray decimals
    /// @param index The index of the tranche in the tranches array
    event SetTranche(address indexed tranche, uint256 weight, uint256 index);

    /// @notice Emitted when the underwriter rate is updated
    /// @param rate The new underwriter rate per year in ray decimals
    event SetUnderwriterRate(uint256 rate);

    /// @notice Emitted when a tranche is removed from the market and retired
    /// @param tranche The removed tranche
    event RemoveTranche(address indexed tranche);

    /// @notice Emitted when the market multiplier is updated
    /// @param multiplier The new market multiplier in ray decimals
    event SetMarketMultiplier(uint256 multiplier);

    /// @notice Emitted when premium is funded onto the stablecoin
    /// @dev The IRM liquidity slice, and leftover underwriter premium that no tranche earned.
    /// @param premium The amount funded, in stablecoin units (18 decimals)
    event ChargeLiquidityPremium(uint256 premium);

    /// @notice Emitted when underwriter premium is paid to a tranche
    /// @param recipient The tranche that received the premium
    /// @param premium The amount minted, in stablecoin units (18 decimals)
    event ChargeUnderwriterPremium(address indexed recipient, uint256 premium);

    /// @notice Emitted when the protocol fee is taken off a premium charge
    /// @dev Minted in cUSD to the registry's fee receiver before the legs are split.
    /// @param receiver The fee receiver
    /// @param liquidityFee The fee taken from the liquidity premium
    /// @param underwriterFee The fee taken from the underwriter premium
    event ChargeProtocolFee(address indexed receiver, uint256 liquidityFee, uint256 underwriterFee);

    /// @notice Set the loan-to-value ratio
    /// @dev `loanToValue + buffer` must not exceed {liquidationThreshold}.
    /// @param loanToValue The new loan-to-value ratio in ray decimals
    function setLoanToValue(uint256 loanToValue) external;

    /// @notice Set the liquidation buffer
    /// @dev Must be at least 0.1e27 and strictly below {liquidationThreshold}. Each tranche's credit uses
    /// `min(loanToValue, assetThreshold - buffer)`, so raising the buffer can tighten an existing LTV setting.
    /// @param buffer The new buffer in ray decimals
    function setBuffer(uint256 buffer) external;

    /// @notice Add debt the borrower has declared it cannot repay to the defaulted debt
    /// @dev Guardian only; the total is capped at {totalDebt}. While non-zero, up to the defaulted debt can
    /// be liquidated whatever the market's health, every listed tranche's exits are locked, borrowing and
    /// extensions revert {Defaulted}, and repayments are limited to the debt above it. Liquidations and
    /// write-offs reduce it by the debt they clear, and everything unlocks once it reaches zero. The change
    /// is relative, so a liquidation that executes first is never restored. The defaulted debt does not
    /// grow: premium keeps accruing on the market's debt and stays repayable above it.
    /// @param amount The newly defaulted debt, in stablecoin units (18 decimals)
    function increaseDefaultedDebt(uint256 amount) external;

    /// @notice Remove debt from the defaulted debt without liquidating it
    /// @dev Guardian only; an amount above the defaulted debt clears it rather than underflowing, so
    /// `type(uint256).max` clears it. Relative for the same reason as {increaseDefaultedDebt}.
    /// @param amount The defaulted debt to remove, in stablecoin units (18 decimals)
    function decreaseDefaultedDebt(uint256 amount) external;

    /// @notice Get the defaulted debt
    /// @return amount The defaulted debt not yet liquidated or written off, in stablecoin units (18 decimals)
    function defaultedDebt() external view returns (uint256 amount);

    /// @notice Set the target health
    /// @dev Bounded to [1.25e27, 2e27].
    /// @param targetHealth The new target health in ray decimals
    function setTargetHealth(uint256 targetHealth) external;

    /// @notice Hand the market's ownership to another role
    /// @dev Market owner only, so AccessManager enforces the owner's execution delay. Forwards to
    /// {IRegistry-setMarketOwnerRole}. Single step: a role the owner does not control locks them out
    /// until Admin remaps it.
    /// @param roleId The new market owner role id
    function setOwnerRole(uint64 roleId) external;

    /// @notice Set the role permitted to borrow from the market
    /// @dev Must be a registry operator role, not PUBLIC.
    /// @param roleId The borrower role id
    function setBorrowerRole(uint64 roleId) external;

    /// @notice Add a junior tranche to this market and reweight the waterfall
    /// @dev Market owner only, so AccessManager enforces the owner's execution delay. Forwards to
    /// {IRegistry-createTranche}. `weights` covers the whole waterfall, including the new junior.
    /// Reverts {TooManyTranches} at ten, {Unhealthy} if unhealthy after reweighting,
    /// {IOracle-PriceError} if the asset has no price, and {IRegistry-UnconfiguredAsset} if it has no
    /// {IInterestRateModel-assetRisk}.
    /// @param asset The asset for the new tranche
    /// @param weights The resulting waterfall weights in ray decimals, last entry is the new tranche
    /// @param vestingPeriod The initial premium vesting time constant in seconds, from 1 through 1e27
    /// @return tranche The deployed tranche
    function createTranche(address asset, uint256[] calldata weights, uint256 vestingPeriod)
        external
        returns (address tranche);

    /// @notice Remove a tranche from this market, reweight the rest, and retire it
    /// @dev Market owner only. Reverts {Defaulted} while {defaultedDebt} is non-zero,
    /// {InvalidTrancheCount} unless `weights` has one entry fewer than the market has tranches,
    /// {TrancheNotSet} if `tranche` is not listed, {Unhealthy} if unhealthy afterwards, and
    /// {Undercovered} if the remaining tranches, each counted up to its {ITranche-maxCapital}, cannot
    /// back the debt at their own `assetThreshold - buffer`. The removed tranche is retired, so it
    /// takes no further deposits, and its {lockedValue} is zero, so its holders can exit.
    /// @param tranche The tranche to remove
    /// @param weights The remaining tranches' weights in ray decimals, in their current order
    function removeTranche(address tranche, uint256[] calldata weights) external;

    /// @notice Set the tranches and their weights
    /// @dev Restricted to the registry. Owners reweight via {setTrancheWeights}, add a junior via
    /// {createTranche}, or remove a tranche via {removeTranche}. Reverts {Unhealthy} if the market
    /// is unhealthy afterwards.
    /// At most ten tranches may be configured, including empty, killed and zero-weight tranches.
    /// The count is checked before settling premium.
    /// Floating settles outstanding premium under the current list first, so an
    /// already-elapsed period is not reallocated.
    /// @param tranches The new tranche addresses and weights, with weights in ray decimals
    function setTranches(Tranche[] calldata tranches) external;

    /// @notice Set the tranche weights
    /// @dev Floating settles outstanding premium under the current weights first. Reverts
    /// {InvalidTrancheCount} unless there is one weight per tranche, and {Unhealthy} if the market
    /// is unhealthy afterwards.
    /// @param weights The new tranche weights in ray decimals
    function setTrancheWeights(uint256[] calldata weights) external;

    /// @notice Set the underwriter rate
    /// @param rate The new underwriter rate per year in ray decimals
    function setUnderwriterRate(uint256 rate) external;

    /// @notice Set the market multiplier
    /// @dev Governor only. Bounded by the IRM min/max. Floating accrues first so the new factor applies only
    /// going forward; fixed applies it to the next term's liquidity rate. Outstanding principal
    /// does not jump.
    /// @param multiplier The new market multiplier in ray decimals
    function setMarketMultiplier(uint256 multiplier) external;

    /// @notice Get the market name
    /// @return The market name
    function name() external view returns (string memory);

    /// @notice Get the stablecoin address
    /// @return The stablecoin address
    function stablecoin() external view returns (address);

    /// @notice Get the interest rate model address
    /// @return The interest rate model address
    function irm() external view returns (address);

    /// @notice Get the registry that deployed the market
    /// @return The registry address
    function registry() external view returns (address);

    /// @notice Get the liquidation threshold in ray decimals
    /// @dev Derived from the tranches' assets: each {IInterestRateModel-assetRisk} threshold weighted by the
    /// tranche's {ITranche-totalCapital}. With no capital, the lowest threshold. Zero with no tranches.
    /// @return The liquidation threshold in ray decimals
    function liquidationThreshold() external view returns (uint256);

    /// @notice Get the liquidation buffer in ray decimals
    /// @return The liquidation buffer in ray decimals
    function buffer() external view returns (uint256);

    /// @notice Get the target health in ray decimals
    /// @return The target health in ray decimals
    function targetHealth() external view returns (uint256);

    /// @notice Get the loan-to-value ratio in ray decimals
    /// @return The loan-to-value ratio in ray decimals
    function loanToValue() external view returns (uint256);

    /// @notice Get the liquidity-rate multiplier in ray decimals
    /// @dev Unset reads as one ray.
    /// @return The market multiplier in ray decimals
    function marketMultiplier() external view returns (uint256);

    /// @notice Get the tranche addresses and weights
    /// @dev Returns the full list, bounded to ten tranches by {MarketLimits-MAX_TRANCHES}.
    /// @return tranches The tranches and their weights, with weights in ray decimals
    function tranches() external view returns (Tranche[] memory tranches);

    /// @notice Get the total debt of the market
    /// @return debt The total outstanding debt, in stablecoin units (18 decimals)
    function totalDebt() external view returns (uint256 debt);

    /// @notice Get the debt level at which the market hits its liquidation threshold
    /// @return threshold The liquidation threshold expressed as debt capacity, in USD (18 decimals)
    function debtLiquidationThreshold() external view returns (uint256 threshold);

    /// @notice Get the healthiness of the market
    /// @dev Rounded down so debt above {debtLiquidationThreshold} is always unhealthy. Returns
    /// one ray when no debt is outstanding.
    /// @return health The healthiness in ray decimals
    function healthiness() external view returns (uint256 health);

    /// @notice Get the utilization of the market
    /// @return utilization The utilization in ray decimals
    function utilization() external view returns (uint256 utilization);

    /// @notice Get the maximum liquidatable debt
    /// @dev Uses one capital valuation to target {targetHealth}, capped at {recoverableDebt}. Walks the tranches
    /// junior first, each at its asset's threshold and bonus, as liquidation slashes them. At least
    /// {defaultedDebt}, also capped at {recoverableDebt}, whatever the market's health.
    /// @return liquidatable The maximum liquidatable debt, in stablecoin units (18 decimals)
    function maxLiquidatable() external view returns (uint256 liquidatable);

    /// @notice Get the debt that fully liquidating every tranche could still repay
    /// @dev Each tranche's collateral clears at `1 + liquidationBonus` of its asset per unit of debt.
    /// @return recoverable The recoverable debt, in stablecoin units (18 decimals)
    function recoverableDebt() external view returns (uint256 recoverable);

    /// @notice Get the debt no liquidation can repay
    /// @dev `totalDebt - recoverableDebt`. Tranches need not be empty.
    /// @return unrecoverable The unrecoverable debt, in stablecoin units (18 decimals)
    function unrecoverableDebt() external view returns (uint256 unrecoverable);

    /// @notice Get the capital a tranche must keep locked to back the market's debt
    /// @dev USD, 18 decimals, rounded up. Juniors lock first, each counted up to its
    /// {ITranche-maxCapital} and backing debt at its asset's `threshold - buffer`. A tranche whose asset
    /// threshold is at or below the buffer locks all of its capital, as does every listed tranche while
    /// {defaultedDebt} is non-zero. Zero when the market has no debt or the tranche is not listed, without
    /// consulting the oracle.
    /// @param tranche The tranche address
    /// @return value The locked capital value in USD (18 decimals)
    function lockedValue(address tranche) external view returns (uint256 value);

    /// @notice Get the total capital of the market
    /// @return capital The total capital in USD (18 decimals)
    function totalCapital() external view returns (uint256 capital);

    /// @notice Get the available credit
    /// @dev Headroom for total debt: the credit limit less outstanding debt. On a fixed market the
    /// full-term premium is charged as debt at borrow, so a draw must leave room for it; size fixed
    /// borrows with {IFixedMarket-maxPrincipal}, or pass `type(uint256).max` to {IFixedMarket-borrow}.
    /// @return credit The available credit in USD (18 decimals)
    function availableCredit() external view returns (uint256 credit);

    /// @notice Get the credit limit
    /// @dev Sum of each attached tranche's {ITranche-capitalLimit} at `min(loanToValue, assetThreshold - buffer)`.
    /// Lowering an asset's threshold or raising `buffer` caps new credit even when the stored `loanToValue` is higher.
    /// @return limit The credit limit in USD (18 decimals)
    function creditLimit() external view returns (uint256 limit);
}
