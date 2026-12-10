// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.36;

import { IBaseMarket } from "../../interfaces/IBaseMarket.sol";
import { IFixedMarket } from "../../interfaces/IFixedMarket.sol";
import { IInterestRateModel } from "../../interfaces/IInterestRateModel.sol";
import { MarketLimits } from "../../utils/MarketLimits.sol";
import { MathUtils } from "../../utils/MathUtils.sol";
import { WadRayMath } from "../../utils/WadRayMath.sol";
import { BaseMarket } from "./BaseMarket.sol";
import { Math } from "@openzeppelin/contracts/utils/math/Math.sol";

/// @title FixedMarket
/// @author kexley, Cap Labs
/// @notice Fixed interest rate market
contract FixedMarket layout at erc7201("cap.storage.FixedMarket") is IFixedMarket, BaseMarket {
    using WadRayMath for uint256;

    /// @inheritdoc IFixedMarket
    uint256 public maximumTermLimit;

    /// @inheritdoc IFixedMarket
    uint256 public minimumTermLimit;

    /// @inheritdoc IFixedMarket
    uint256 public grace;

    /// @inheritdoc IFixedMarket
    uint256 public loanCount;

    /// @inheritdoc IFixedMarket
    mapping(uint256 => uint256) public debt;

    /// @inheritdoc IFixedMarket
    mapping(uint256 => uint256) public expiry;

    /// @dev Aggregate outstanding debt across all loans
    uint256 private _totalDebt;

    /// @custom:oz-upgrades-unsafe-allow constructor
    /// @dev Implementation only. Instances are initialized behind the market beacon.
    constructor() {
        _disableInitializers();
    }

    /// @inheritdoc IFixedMarket
    function initialize(
        address _authority,
        address _registry,
        string memory _name,
        uint256 _maximumTermLimit,
        uint256 _minimumTermLimit,
        uint256 _grace
    ) external initializer {
        __BaseMarket_init(_authority, _registry, _name);
        if (_grace > MarketLimits.MAX_GRACE) revert InvalidGrace();
        grace = _grace;
        _setTermLimits(_maximumTermLimit, _minimumTermLimit);
    }

    /// @inheritdoc IFixedMarket
    function setTermLimits(uint256 _maximumTermLimit, uint256 _minimumTermLimit) external restricted nonReentrant {
        _setTermLimits(_maximumTermLimit, _minimumTermLimit);
    }

    /// @inheritdoc IFixedMarket
    function borrow(address recipient, uint256 principal, uint256 term, uint256 maxPremium)
        external
        restricted
        nonReentrant
        returns (uint256 id, uint256 actualPrincipal)
    {
        if (term == type(uint256).max) term = maximumTermLimit;
        else if (term > maximumTermLimit || term < minimumTermLimit) revert InvalidTerm();
        id = loanCount++;
        expiry[id] = block.timestamp + term;
        uint256 premium;
        (actualPrincipal, premium) = _borrow(id, recipient, principal, term, maxPremium);
        emit BorrowFixed(id, recipient, term, actualPrincipal, premium);
    }

    /// @inheritdoc IFixedMarket
    function borrowMore(uint256 id, address recipient, uint256 principal, uint256 maxPremium)
        external
        restricted
        nonReentrant
        returns (uint256 actualPrincipal)
    {
        _requireOpenLoan(id);
        if (block.timestamp >= expiry[id]) revert LoanExpired();
        uint256 term = expiry[id] - block.timestamp;
        if (term < minimumTermLimit) revert InvalidTerm();
        uint256 premium;
        (actualPrincipal, premium) = _borrow(id, recipient, principal, term, maxPremium);
        emit BorrowMoreFixed(id, recipient, term, actualPrincipal, premium);
    }

    /// @inheritdoc IFixedMarket
    function extend(uint256 id, uint256 extension, uint256 maxPremium)
        external
        restricted
        nonReentrant
        returns (uint256 actualExtension)
    {
        _requireOpenLoan(id);
        uint256 previousExpiry = expiry[id];
        if (block.timestamp >= previousExpiry) {
            actualExtension = _rollFromNow(previousExpiry, extension);
        } else {
            uint256 remainingTerm = previousExpiry - block.timestamp;
            // a lowered maximum can sit below a grandfathered remaining term; that loan keeps
            // its expiry, it just has no room to grow
            if (remainingTerm >= maximumTermLimit) revert InvalidTerm();
            uint256 remaining = maximumTermLimit - remainingTerm;
            if (extension == type(uint256).max) actualExtension = remaining;
            else if (extension > remaining) revert InvalidTerm();
            else actualExtension = extension;
        }

        _extend(id, actualExtension, maxPremium);
        if (healthiness() < 1e27) revert Unhealthy();
        // an extension adds debt like a borrow does, so it must fit the same buffered credit limit
        if (totalDebt() > creditLimit()) revert InsufficientLiquidity();
    }

    /// @inheritdoc IFixedMarket
    function extendAdmin(uint256 id, uint256 extension, uint256 maxPremium)
        external
        restricted
        nonReentrant
        returns (uint256 actualExtension)
    {
        _requireOpenLoan(id);
        uint256 previousExpiry = expiry[id];
        if (block.timestamp < previousExpiry + grace) revert StillInGracePeriod();
        actualExtension = _rollFromNow(previousExpiry, extension);
        _extend(id, actualExtension, maxPremium);
    }

    /// @inheritdoc IFixedMarket
    function repay(uint256 id, uint256 amount) external nonReentrant returns (uint256 repaid) {
        _requireLoan(id);
        repaid = _debtCheck(Math.min(debt[id], _repayable(_totalDebt)), amount);
        debt[id] -= repaid;
        _totalDebt -= repaid;
        _repay(repaid);
        emit RepayFixed(id, repaid);
    }

    /// @inheritdoc IFixedMarket
    function liquidate(uint256[] calldata ids, address recipient, uint256 amount)
        external
        restricted
        nonReentrant
        returns (uint256 repaid, uint256 valueSlashed)
    {
        uint256 owed;
        for (uint256 i; i < ids.length; ++i) {
            // ascending, so no loan's debt can be counted twice
            if (i > 0 && ids[i] <= ids[i - 1]) revert InvalidLoanIds();
            _requireLoan(ids[i]);
            owed += debt[ids[i]];
        }
        uint256 requested = _debtCheck(owed, amount);
        // one health check for the whole call, so it can reach target health across loans
        (uint256 liquidatable, uint256[] memory perDebts) = _checkLiquidation(totalDebt());
        (repaid, valueSlashed) = _liquidate(recipient, requested, liquidatable, perDebts);
        _totalDebt -= repaid;
        _spreadLiquidation(ids, recipient, repaid, valueSlashed);
    }

    /// @inheritdoc IFixedMarket
    function writeOff(uint256 id) external restricted nonReentrant returns (uint256 amount) {
        _requireLoan(id);
        uint256 loanDebt = debt[id];
        uint256 unrecoverable = unrecoverableDebt();
        amount = loanDebt < unrecoverable ? loanDebt : unrecoverable;
        // record against the pre-write-off debt, since that is what bounds the write off
        _writeOff(amount);
        uint256 remainingDebt = loanDebt - amount;
        debt[id] = remainingDebt;
        _totalDebt -= amount;
        emit WriteOffFixed(id, amount, remainingDebt);
    }

    /// @inheritdoc IBaseMarket
    function totalDebt() public view override(BaseMarket, IBaseMarket) returns (uint256 marketDebt) {
        marketDebt = _totalDebt;
    }

    /// @inheritdoc IFixedMarket
    function premiumForExtension(uint256 chargeableDebt, uint256 term)
        external
        view
        returns (uint256 liquidityPremium, uint256 underwriterPremium)
    {
        (liquidityPremium, underwriterPremium) = _premiumStillToMint(chargeableDebt, term, 0);
    }

    /// @inheritdoc IFixedMarket
    function premiumForBorrow(uint256 principal, uint256 term)
        external
        view
        returns (uint256 liquidityPremium, uint256 underwriterPremium)
    {
        (liquidityPremium, underwriterPremium) = _premiumStillToMint(principal, _quoteTerm(term), principal);
    }

    /// @inheritdoc IFixedMarket
    function maxPrincipal(uint256 term) public view returns (uint256 principal) {
        (principal,,) = _principalFor(availableCredit(), _quoteTerm(term));
    }

    /// @dev Apply a liquidation's repayment to the listed loans in order. Each loan's event carries
    /// a proportional share of the slashed value; the last share takes the rounding remainder.
    /// @param ids The loans, strictly ascending
    /// @param recipient The recipient of the liquidated assets
    /// @param repaid The debt repaid across the loans, at most their combined debt
    /// @param valueSlashed The collateral value delivered for that repayment
    function _spreadLiquidation(uint256[] calldata ids, address recipient, uint256 repaid, uint256 valueSlashed)
        private
    {
        uint256 slashLeft = valueSlashed;
        for (uint256 i; i < ids.length && repaid > 0; ++i) {
            uint256 id = ids[i];
            uint256 take = Math.min(repaid, debt[id]);
            if (take == 0) continue;
            uint256 slashed = take == repaid ? slashLeft : Math.mulDiv(slashLeft, take, repaid);
            debt[id] -= take;
            repaid -= take;
            slashLeft -= slashed;
            emit LiquidateFixed(id, msg.sender, recipient, take, slashed);
        }
    }

    /// @dev A loan created by {borrow}, including fully repaid ones.
    /// @param id The loan id
    function _requireLoan(uint256 id) internal view {
        if (id >= loanCount) revert LoanNotFound(id);
    }

    /// @dev An existing loan that still carries debt. Fully repaid loans stay in
    /// `[0, loanCount)` for enumeration but cannot reopen.
    /// @param id The loan id
    function _requireOpenLoan(uint256 id) internal view {
        _requireLoan(id);
        if (debt[id] == 0) revert LoanClosed(id);
    }

    /// @dev Draw `principal` and charge {premiumForBorrow}. `type(uint256).max` fills
    /// {_principalFor}. Reverts {InsufficientLiquidity} unless principal plus premium fits
    /// {availableCredit}; the {Unhealthy} check is a backstop.
    /// @param id The id of the loan
    /// @param recipient The address to borrow to
    /// @param principal The principal of the loan, or `type(uint256).max` for the sized max
    /// @param term The term of the loan in seconds, already inside the band
    /// @param maxPremium The maximum combined premium accepted for this draw
    /// @return actualPrincipal The principal actually drawn
    /// @return chargedPremium The premium minted onto the loan
    function _borrow(uint256 id, address recipient, uint256 principal, uint256 term, uint256 maxPremium)
        internal
        returns (uint256 actualPrincipal, uint256 chargedPremium)
    {
        if (principal == 0) revert InvalidPrincipal();
        uint256 limit = availableCredit();
        uint256 liquidityPremium;
        uint256 underwriterPremium;
        if (principal == type(uint256).max) {
            // sizing already priced the principal it settled on
            (actualPrincipal, liquidityPremium, underwriterPremium) = _principalFor(limit, term);
            // no credit, or too little to cover even the smallest draw's premium
            if (actualPrincipal == 0) revert InsufficientLiquidity();
        } else {
            actualPrincipal = principal;
            (liquidityPremium, underwriterPremium) = _premiumStillToMint(actualPrincipal, term, actualPrincipal);
        }
        chargedPremium = liquidityPremium + underwriterPremium;
        if (chargedPremium > maxPremium) revert PremiumExceedsLimit(chargedPremium, maxPremium);
        if (actualPrincipal + chargedPremium > limit) revert InsufficientLiquidity();

        debt[id] += actualPrincipal;
        _totalDebt += actualPrincipal;
        _borrow(recipient, actualPrincipal);
        _applyPremium(id, liquidityPremium, underwriterPremium);
        // backstop: credit is min(ltv, lt - buffer) of capped active capital and already covers the
        // premium, so a draw stays below the threshold. {extend} asserts the same after its charge
        if (healthiness() < 1e27) revert Unhealthy();
    }

    /// @dev Rates after `mintAmount` of credit-backed supply is minted.
    /// @param term The term of the loan in seconds. Can exceed the maximum; the term multiplier
    /// treats anything at or above it as the maximum
    /// @param mintAmount The credit-backed supply still to be minted before the charge, in stablecoin units (18 decimals)
    /// @return liquidityRate The liquidity rate per year in ray decimals
    /// @return underwriterRate The underwriter rate per year in ray decimals
    function _ratesStillToMint(uint256 term, uint256 mintAmount)
        internal
        view
        returns (uint256 liquidityRate, uint256 underwriterRate)
    {
        (liquidityRate, underwriterRate) =
            IInterestRateModel(irm()).fixedRatesAfterMint(address(this), term.rayDiv(maximumTermLimit), mintAmount);
        liquidityRate = liquidityRate.rayMul(marketMultiplier());
    }

    /// @dev The premium on `chargeableDebt` over `term`, priced per {_ratesStillToMint}
    /// @param chargeableDebt The amount of debt that a premium is being charged on, in stablecoin units (18 decimals)
    /// @param term The term of the loan in seconds
    /// @param mintAmount The credit-backed supply still to be minted before the charge, in stablecoin units (18 decimals)
    /// @return liquidityPremium The liquidity premium, in stablecoin units (18 decimals)
    /// @return underwriterPremium The underwriter premium, in stablecoin units (18 decimals)
    function _premiumStillToMint(uint256 chargeableDebt, uint256 term, uint256 mintAmount)
        internal
        view
        returns (uint256 liquidityPremium, uint256 underwriterPremium)
    {
        (uint256 liquidityRate, uint256 underwriterRate) = _ratesStillToMint(term, mintAmount);
        (liquidityPremium, underwriterPremium) = _premium(chargeableDebt, term, liquidityRate, underwriterRate);
    }

    /// @dev Combined liquidity and underwriter rate after `mintAmount` is minted.
    /// @param term The term of the loan in seconds. Can exceed the maximum; the term multiplier
    /// treats anything at or above it as the maximum
    /// @param mintAmount The credit-backed supply still to be minted before the charge, in stablecoin units (18 decimals)
    /// @return rate The combined rate per year in ray decimals
    function _termRate(uint256 term, uint256 mintAmount) internal view returns (uint256 rate) {
        (uint256 liquidityRate, uint256 underwriterRate) = _ratesStillToMint(term, mintAmount);
        rate = liquidityRate + underwriterRate;
    }

    /// @dev A principal that, with its borrow premium, fits in `limit`. Invert at today's
    /// rate, then scale by `limit/cost` if the real quote is heavier. Each shrink is
    /// strictly smaller, so this ends. May sit below the exact maximum.
    /// @param limit The raw {IBaseMarket-availableCredit} the draw must fit, in USD (18 decimals)
    /// @param term The term of the loan in seconds
    /// @return principal A principal whose {_borrowCost} is at most `limit`, or zero, in stablecoin units (18 decimals)
    /// @return liquidityPremium The liquidity premium on `principal`, or zero, in stablecoin units (18 decimals)
    /// @return underwriterPremium The underwriter premium on `principal`, or zero, in stablecoin units (18 decimals)
    function _principalFor(uint256 limit, uint256 term)
        internal
        view
        returns (uint256 principal, uint256 liquidityPremium, uint256 underwriterPremium)
    {
        if (limit == 0) return (0, 0, 0);

        principal = _principalWithin(limit, term, _termRate(term, 0));
        if (principal > limit) principal = limit;

        uint256 cost;
        (cost, liquidityPremium, underwriterPremium) = _borrowCost(principal, term);
        while (cost > limit) {
            uint256 next = Math.mulDiv(principal, limit, cost);
            if (next == 0 || next >= principal) return (0, 0, 0);
            principal = next;
            (cost, liquidityPremium, underwriterPremium) = _borrowCost(principal, term);
        }
    }

    /// @dev Principal plus the premium that draw would be charged.
    /// @param principal The principal of the loan, in stablecoin units (18 decimals)
    /// @param term The term of the loan in seconds
    /// @return cost Principal plus {premiumForBorrow} for that pair, in stablecoin units (18 decimals)
    /// @return liquidityPremium The liquidity premium, in stablecoin units (18 decimals)
    /// @return underwriterPremium The underwriter premium, in stablecoin units (18 decimals)
    function _borrowCost(uint256 principal, uint256 term)
        internal
        view
        returns (uint256 cost, uint256 liquidityPremium, uint256 underwriterPremium)
    {
        (liquidityPremium, underwriterPremium) = _premiumStillToMint(principal, term, principal);
        cost = principal + liquidityPremium + underwriterPremium;
    }

    /// @dev Invert `principal + principal * term * rate / year = limit` at a constant rate.
    /// @param limit The credit the sized principal plus premium must not exceed, in USD (18 decimals)
    /// @param term The term of the loan in seconds
    /// @param rate The combined annual rate in ray decimals
    /// @return principal The principal that saturates `limit` at `rate`, in stablecoin units (18 decimals)
    function _principalWithin(uint256 limit, uint256 term, uint256 rate) internal pure returns (uint256 principal) {
        principal = Math.mulDiv(limit, 1e27, 1e27 + Math.mulDiv(term, rate, MathUtils.SECONDS_PER_YEAR));
    }

    /// @dev `type(uint256).max` quotes at the maximum, as {borrow} reads it. A finite term is used
    /// as given, so a {borrowMore} remainder above a since-lowered maximum quotes what it is charged.
    /// @param term The requested term in seconds
    /// @return quoted The term used for a view quote
    function _quoteTerm(uint256 term) internal view returns (uint256 quoted) {
        quoted = term == type(uint256).max ? maximumTermLimit : term;
    }

    /// @dev Store term limits. The maximum must be non-zero because rates divide by it;
    /// the minimum must not exceed it or every term is invalid, and must cover {grace}.
    /// @param _maximumTermLimit The maximum term of a loan
    /// @param _minimumTermLimit The minimum term of a loan
    function _setTermLimits(uint256 _maximumTermLimit, uint256 _minimumTermLimit) internal {
        if (
            _maximumTermLimit == 0 || _maximumTermLimit > MarketLimits.MAX_TERM || _minimumTermLimit > _maximumTermLimit
        ) revert InvalidTermLimits();
        if (_minimumTermLimit < grace) revert InvalidTermLimits();
        maximumTermLimit = _maximumTermLimit;
        minimumTermLimit = _minimumTermLimit;
        emit SetTermLimits(_maximumTermLimit, _minimumTermLimit);
    }

    /// @dev Size an expired-loan extension. Limits bound the requested term; arrears are added on top.
    /// @param previousExpiry The expiry the loan is being rolled from
    /// @param extension The requested new term, or `type(uint256).max` for the maximum
    /// @return actualExtension The arrears plus the requested term
    function _rollFromNow(uint256 previousExpiry, uint256 extension) internal view returns (uint256 actualExtension) {
        if (extension == type(uint256).max) actualExtension = maximumTermLimit;
        else if (extension > maximumTermLimit || extension < minimumTermLimit) revert InvalidTerm();
        else actualExtension = extension;
        actualExtension += block.timestamp - previousExpiry;
    }

    /// @dev Grow expiry by `extension` and charge premium on outstanding debt over that term.
    /// Mints nothing; {averageUtilizationAfterMint} still folds in unsmoothed credit, so a
    /// same-block borrow is in the rate the extension pays. `maxPremium` bounds what such a
    /// borrow can add, as it does for {borrow}.
    /// @param id The id of the loan
    /// @param extension The seconds added to expiry, including any arrears
    /// @param maxPremium The maximum combined premium accepted for this extension
    function _extend(uint256 id, uint256 extension, uint256 maxPremium) internal {
        _requireNotDefaulted();
        expiry[id] += extension;
        (uint256 liquidityPremium, uint256 underwriterPremium) = _premiumStillToMint(debt[id], extension, 0);
        uint256 premium = liquidityPremium + underwriterPremium;
        if (premium > maxPremium) revert PremiumExceedsLimit(premium, maxPremium);
        uint256 chargedPremium = _applyPremium(id, liquidityPremium, underwriterPremium);
        emit ExtendFixed(id, extension, chargedPremium);
    }

    /// @dev Record a computed premium on the loan and mint it
    /// @param id The id of the loan
    /// @param liquidityPremium The liquidity premium
    /// @param underwriterPremium The underwriter premium
    /// @return chargedPremium The amount of premium that was charged
    function _applyPremium(uint256 id, uint256 liquidityPremium, uint256 underwriterPremium)
        internal
        returns (uint256 chargedPremium)
    {
        chargedPremium = liquidityPremium + underwriterPremium;
        debt[id] += chargedPremium;
        _totalDebt += chargedPremium;
        _chargePremium(liquidityPremium, underwriterPremium);
    }

    /// @dev Premium on `chargeableDebt` over `term`. Rates are annualized.
    /// @param chargeableDebt The amount of debt that a premium is being charged on, in stablecoin units (18 decimals)
    /// @param term The term of the loan in seconds
    /// @param liquidityRate The liquidity rate per year in ray decimals
    /// @param underwriterRate The underwriter rate per year in ray decimals
    /// @return liquidityPremium The liquidity premium, in stablecoin units (18 decimals)
    /// @return underwriterPremium The underwriter premium, in stablecoin units (18 decimals)
    function _premium(uint256 chargeableDebt, uint256 term, uint256 liquidityRate, uint256 underwriterRate)
        internal
        pure
        returns (uint256 liquidityPremium, uint256 underwriterPremium)
    {
        liquidityPremium = Math.mulDiv(chargeableDebt.rayMul(liquidityRate), term, MathUtils.SECONDS_PER_YEAR);
        underwriterPremium = Math.mulDiv(chargeableDebt.rayMul(underwriterRate), term, MathUtils.SECONDS_PER_YEAR);
    }
}
