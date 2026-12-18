// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.36;

import { IERC7540AsyncRedeem } from "./IERC7540AsyncRedeem.sol";
import { IPremiumVesting } from "./IPremiumVesting.sol";

/// @title IUnderwriter
/// @author kexley, Cap Labs
/// @notice Interface for the curator vault that allocates its assets into tranches and distributes premium
/// @dev The curator role is expected to be held by a timelock or secure multisig, while the
/// allocator role is intended for an operational wallet with narrower permissions. Beacon instance:
/// upgrade via {UpgradeableBeacon-upgradeTo} on the underwriter beacon.
/// Deposits and mints must issue at least one share or revert with {ZeroShares}.
/// A default-tranche allocation that would issue zero tranche shares also reverts the entire deposit.
interface IUnderwriter is IPremiumVesting, IERC7540AsyncRedeem {
    /// @notice The tranche is not registered with the underwriter
    error NotRegisteredTranche();

    /// @notice The tranche was not deployed by this underwriter's registry
    error UnknownTranche();

    /// @notice The address cannot be a tranche of this underwriter
    error InvalidTranche();

    /// @notice The named shares exceed this vault's queue under that request id
    error UnknownQueuedRequest();

    /// @notice The deposit left the underwriter retired or below its kill threshold
    error UnderwriterKilled();

    /// @notice The first deposit is below the minimum
    /// @param assets The assets deposited
    /// @param minimum The smallest first deposit
    error FirstDepositTooSmall(uint256 assets, uint256 minimum);

    /// @notice The curator fee rate exceeds the maximum
    error InvalidCuratorFee();

    /// @notice A nonzero curator fee rate was set with no recipient
    /// @dev A zero recipient switches the fee off, so the rate must be zero alongside it.
    error CuratorFeeRecipientRequired();

    /// @notice Emitted once when a position update retires the underwriter
    event Killed();

    /// @notice Emitted when a tranche is registered with the underwriter
    /// @param tranche The tranche address
    event AddTranche(address indexed tranche);

    /// @notice Emitted when a tranche is removed from the underwriter
    /// @param tranche The tranche address
    event RemoveTranche(address indexed tranche);

    /// @notice Emitted when vault assets are deployed into a tranche
    /// @param tranche The tranche address
    /// @param assets The increase in recorded debt from the deposit
    event Allocated(address indexed tranche, uint256 assets);

    /// @notice Emitted when tranche assets return to the vault
    /// @dev Instant {deallocate} and {finalizeDeallocateAsync} only. A request stays in {debt}.
    /// @param tranche The tranche address
    /// @param assets The decrease in recorded debt from the redemption
    event Deallocated(address indexed tranche, uint256 assets);

    /// @notice Emitted when a remake finds the position worth more than the cached book
    /// @param tranche The tranche address
    /// @param amount The unmarked gain
    event Gain(address indexed tranche, uint256 amount);

    /// @notice Emitted when a remake finds the position worth less than the cached book
    /// @param tranche The tranche address
    /// @param amount The unmarked loss
    event Loss(address indexed tranche, uint256 amount);

    /// @notice Emitted when an async tranche redemption is requested
    /// @param tranche The tranche address
    /// @param shares The shares requested for redemption
    /// @param requestId The ERC-7540 request id
    event RequestedRedeem(address indexed tranche, uint256 shares, uint256 requestId);

    /// @notice Emitted when a tranche is reported
    /// @param tranche The tranche address
    /// @param reward The premium claimed from the tranche, in stablecoin units (18 decimals)
    /// @param gain The increase in recorded tranche debt
    /// @param loss The decrease in recorded tranche debt
    event Reported(address indexed tranche, uint256 reward, uint256 gain, uint256 loss);

    /// @notice Emitted when the default allocation tranche is updated
    /// @param tranche The new default tranche address
    event SetDefaultTranche(address tranche);

    /// @notice Emitted when the curator fee is updated
    /// @param recipient The address that receives the fee in cUSD, or zero when the fee is off
    /// @param rate The share of harvested premium taken, in ray decimals
    event SetCuratorFee(address indexed recipient, uint256 rate);

    /// @notice Emitted when the curator fee is taken off harvested premium
    /// @param tranche The tranche the premium was claimed from
    /// @param recipient The fee recipient
    /// @param fee The cUSD sent to the recipient
    event ChargeCuratorFee(address indexed tranche, address indexed recipient, uint256 fee);

    /// @notice Initialize the underwriter
    /// @param authority The access manager address
    /// @param registryAddress The registry that configures access roles
    /// @param name The share token name
    /// @param symbol The share token symbol
    /// @param asset The collateral ERC20 deposited by curators and held by this contract
    /// @param stablecoinAddress The stablecoin used for premium payments
    /// @param vestingPeriod The initial premium vesting time constant in seconds
    function initialize(
        address authority,
        address registryAddress,
        string memory name,
        string memory symbol,
        address asset,
        address stablecoinAddress,
        uint256 vestingPeriod
    ) external;

    /// @notice Set the role permitted to deposit
    /// @dev Can be opened to PUBLIC.
    /// @param roleId The depositor role id
    function setDepositorRole(uint64 roleId) external;

    /// @notice Set the role permitted to allocate and deallocate
    /// @dev Must be a registry operator role, not PUBLIC.
    /// @param roleId The allocator role id
    function setAllocatorRole(uint64 roleId) external;

    /// @notice Register a tranche for allocation
    /// @dev Curator only. No standing approval is granted; each allocation approves exactly the
    /// amount it deposits. Reverts {InvalidTranche} unless the registry deployed the tranche and it
    /// holds this underwriter's asset.
    /// @param tranche The tranche address
    function addTranche(address tranche) external;

    /// @notice Remove a tranche and block new allocations
    /// @dev Curator only. Reports first if the book is open and clears {defaultTranche} if it
    /// pointed here. Existing shares can still be redeemed, and {report} can still claim later
    /// premium on that leftover position.
    /// @param tranche The tranche address
    function removeTranche(address tranche) external;

    /// @notice Allocate vault assets into a registered tranche
    /// @dev Allocator only. Remakes an existing book first, then records the deposit. The only
    /// path that may open a book.
    /// @param tranche The tranche address
    /// @param assets The amount of assets to allocate
    function allocate(address tranche, uint256 assets) external;

    /// @notice Instantly redeem unlocked tranche shares back to the vault
    /// @dev Allocator only. Tranches can be removed from registration and still deallocated.
    /// Reverts {InvalidTranche} unless the registry deployed the tranche.
    /// Remakes the mark only if {debt} is already nonzero — an airdrop cannot open a book.
    /// Clamped to the shares held and the tranche's instant-unlocked supply.
    /// @param tranche The tranche address
    /// @param shares The shares to redeem
    /// @return deallocated The shares actually redeemed
    function deallocate(address tranche, uint256 shares) external returns (uint256 deallocated);

    /// @notice Request async redemption of tranche shares back to the vault
    /// @dev Allocator only. Registration is not checked; see {deallocate}. Clamped to the shares held.
    /// Reverts {InvalidTranche} unless the registry deployed the tranche.
    /// @param tranche The tranche address
    /// @param shares The shares to redeem
    /// @return requestId The ERC-7540 request id
    function deallocateAsync(address tranche, uint256 shares) external returns (uint256 requestId);

    /// @notice Finalize an async tranche redemption
    /// @dev Allocator only. Registration is not checked; see {deallocate}.
    /// Reverts {InvalidTranche} unless the registry deployed the tranche.
    /// @param tranche The tranche address
    /// @param requestId The ERC-7540 request id
    /// @param shares The shares to redeem
    function finalizeDeallocateAsync(address tranche, uint256 requestId, uint256 shares) external;

    /// @notice Set the registered tranche that receives deposits by default
    /// @dev Allocator only; must be registered. Every deposit is allocated here automatically, so a
    /// deposit followed by an instant redemption can use up idle liquidity and leave remaining holders
    /// with default-tranche exposure. Queued redemptions keep priority.
    /// @param tranche The default tranche address
    function setDefaultTranche(address tranche) external;

    /// @notice Set the curator fee taken off premium as it is harvested
    /// @dev Curator only, behind the role's AccessManager execution delay. A zero `recipient`
    /// switches the fee off and requires a zero rate ({CuratorFeeRecipientRequired}). The rate
    /// must not exceed `MAX_CURATOR_FEE` ({InvalidCuratorFee}). Reports every registered tranche with
    /// an open book first, so premium vested before the change pays the previous rate. Positions left
    /// in removed tranches are not reported and pay the new rate on their next {report}.
    /// @param recipient The address that receives the fee in cUSD
    /// @param rate The share of harvested premium taken, in ray decimals
    function setCuratorFee(address recipient, uint256 rate) external;

    /// @notice Get the address that receives the curator fee
    /// @return recipient The fee recipient, or zero when the fee is off
    function curatorFeeRecipient() external view returns (address recipient);

    /// @notice Get the share of harvested premium taken as curator fee
    /// @return rate The curator fee rate in ray decimals
    function curatorFeeRate() external view returns (uint256 rate);

    /// @notice Re-value a tranche position and claim its premium
    /// @dev Requires Registry membership, but not allocation-list membership, so removed tranches
    /// remain reportable. Remakes the mark only if {allocate} already opened one. Valuations stay
    /// cached between marks. Deposit and mint quotes separately value the default position live.
    /// The curator fee is paid out of the claimed premium first, in cUSD, to the fee recipient.
    /// The rest enters the pool's own vesting pot, whose period the curator controls.
    /// It rewards opted-in balances as it vests, including holders who joined after the tranche
    /// generated it. Previously credited pool rewards remain with their original holders.
    /// @param tranche The tranche address
    function report(address tranche) external;

    /// @notice Recover unvested premium stranded in a retired underwriter
    /// @dev Governor only. Requires {killed} and no staked supply. Holders who have not opted in by
    /// then give up the frozen remainder. Credited premium is untouched.
    /// @param recipient The address receiving the remainder
    /// @return amount The premium recovered, in stablecoin units (18 decimals)
    function recoverRemainder(address recipient) external returns (uint256 amount);

    /// @notice Get the registry that configures access roles
    /// @return The registry address
    function registry() external view returns (address);

    /// @notice Get when {report} last folded premium into the remainder
    /// @return The last report timestamp
    function lastReported() external view returns (uint256);

    /// @notice Get whether a position update has retired the underwriter
    /// @dev Latched when idle assets plus recorded tranche values fall below 1% of share supply
    /// (1% of par at one asset per share). Deposits and mints close permanently; deallocations,
    /// redemptions, reports, and premium claims stay open.
    /// @return Whether the underwriter has been retired
    function killed() external view returns (bool);

    /// @notice Get the maximum deposit for a receiver
    /// @dev Zero if the pool is killed, assets are below its kill threshold, or the default tranche
    /// is killed or no longer admits this pool as a depositor; otherwise unlimited. Such a default
    /// blocks entry until removed or replaced, or the pool is re-admitted, without retiring the pool. The value check uses the same live
    /// default-position value as deposit pricing, so it protects impaired pools before their next
    /// position update.
    /// Admission remains on the caller of {deposit}, not on the receiver.
    /// @param receiver The account that would receive shares
    /// @return maxAssets The maximum deposit amount
    function maxDeposit(address receiver) external view returns (uint256 maxAssets);

    /// @notice Get the maximum mint for a receiver
    /// @dev Same gate as {maxDeposit}.
    /// @param receiver The account that would receive shares
    /// @return maxShares The maximum mint amount
    function maxMint(address receiver) external view returns (uint256 maxShares);

    /// @notice Deposit assets for shares
    /// @dev Caller must hold the depositor role; the receiver is unrestricted. Bounded by {maxDeposit},
    /// and reverts {ZeroShares} if the deposit would mint no shares. The first deposit must be at
    /// least 100,000 wei, so seeding an empty tranche costs the pool at most 1% of par.
    /// @param assets The assets to deposit
    /// @param receiver The account receiving the shares
    /// @return shares The shares minted
    function deposit(uint256 assets, address receiver) external returns (uint256 shares);

    /// @notice Mint an exact amount of shares
    /// @dev Same depositor-role gate as {deposit}. Bounded by {maxMint}.
    /// @param shares The shares to mint
    /// @param receiver The account receiving the shares
    /// @return assets The assets deposited
    function mint(uint256 shares, address receiver) external returns (uint256 assets);

    /// @notice Preview the shares a deposit of `assets` would mint
    /// @dev Values the default-tranche position live, before the deposit's allocation marks it (see
    /// {totalAssets}), so it can differ from {convertToShares}. An empty vault quotes at par less the
    /// 1,000 dead shares, reverting {DeadShares-DepositBelowSeed} at or below that amount.
    /// @param assets The assets to deposit
    /// @return shares The shares minted
    function previewDeposit(uint256 assets) external view returns (uint256 shares);

    /// @notice Preview the assets needed to mint `shares`
    /// @dev Same valuation as {previewDeposit}, rounding assets up; 1,000 shares more than the assets
    /// while empty.
    /// @param shares The shares to mint
    /// @return assets The assets required
    function previewMint(uint256 shares) external view returns (uint256 assets);

    /// @notice Get the default allocation tranche
    /// @return The default tranche address
    function defaultTranche() external view returns (address);

    /// @notice Get the tranches registered for allocation
    /// @dev Returns the full list. Curators are expected to keep it small; no on-chain count limit is enforced.
    /// @return The registered tranche addresses
    function registeredTranches() external view returns (address[] memory);

    /// @notice Get the shares queued for redemption but not yet settled
    /// @dev Still counted in {debt}.
    /// @param tranche The tranche address
    /// @return The queued share count
    function queuedShares(address tranche) external view returns (uint256);

    /// @notice Get the shares queued under one {deallocateAsync} request
    /// @param tranche The tranche address
    /// @param requestId The ERC-7540 request id
    /// @return The shares queued under that request
    function queuedRequest(address tranche, uint256 requestId) external view returns (uint256);

    /// @notice Get the recorded value of this vault's position in a tranche
    /// @param tranche The tranche address
    /// @return The recorded position value
    function debt(address tranche) external view returns (uint256);

    /// @notice Get the sum of every {debt} entry
    /// @return The sum of every recorded position
    function totalDebt() external view returns (uint256);

    /// @notice Get the total assets including idle balance and recorded tranche debt
    /// @dev This contract's balance of {asset} plus {totalDebt}. A slash is folded in only when a position update
    /// remakes the book: {allocate} (including default-allocated deposits), {deallocate},
    /// {deallocateAsync}, {finalizeDeallocateAsync}, {report} or {removeTranche}; only an allocation
    /// can open a book. Deposit and mint quotes separately adjust for the default position, including
    /// queued shares and positions whose recorded debt is zero, without writing the book.
    /// Non-default positions remain cached, so unreported gains and losses also affect issuance pricing.
    /// @return assets The total assets
    function totalAssets() external view returns (uint256 assets);

    /// @notice Get the shares available for instant redemption based on vault liquidity
    /// @dev Rounds down so redeeming the unlocked shares cannot exceed idle assets.
    /// @return unlocked The shares redeemable against vault-held assets
    function unlockedSupply() external view returns (uint256 unlocked);
}
