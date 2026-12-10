# Known issues and accepted behavior

Based on commit `5e857ffce7c2f342472a0c9d2565f3b4cd9578f9`, reviewed on 12 October 2026. Deployed settings may differ. “Accepted” describes the protocol's decision, not a claim that the behavior is harmless.

## Accepted risks

### cUSD reserves and bad debt

#### Discounted repayment and redemption of borrowed cUSD

- **Issue:** Borrowers can buy discounted cUSD to repay debt at par, or redeem borrowed cUSD against available reserves without repaying the loan.
- **Accepted:** cUSD remains fungible regardless of how it was minted. No repayment haircut or reserve allocation by holder is enforced.
- **Mitigation:** Shortfall pricing excludes performing credit, so credit issuance and repayment alone do not change another holder's redemption quote. Cash can still be exhausted through redemptions.

#### Holders can exit before a loss is recognized

- **Issue:** Reserve or credit losses may be observable before recognition changes redemption pricing. Earlier exits can leave more loss with remaining holders.
- **Accepted:** Holders can exit between loss visibility and guardian action, limited to reserves on hand at redemption and the applicable withdrawal limits.
- **Mitigation:** Prompt monitoring and private submission reduce some timing risk but cannot eliminate it. Credit-loss recognition must also respect liquidation ordering. When a borrower declares a default, the guardian marks the amount with `setDefaultedDebt`, which locks every tranche exit and new borrowing in that market, limits repayment to the rest of the debt, and lets that amount be liquidated while the market is healthy, until it has been liquidated or written off.

#### Reserve recovery needs explicit bad-debt coverage

- **Issue:** `invest` and `recall` do not mark investment gains or losses. Recovered reserves do not automatically reduce recognized bad debt.
- **Accepted:** Recovery accounting remains an operational responsibility.
- **Procedure:** The account holding the recovered reserve tokens deposits them into Stablecoin to mint cUSD, then calls `coverBadDebt` to burn that cUSD and reduce the recorded bad debt. Reconcile against remaining bad debt and avoid counting a direct recall as a separate new deposit.

#### Shortfall calculations can overflow at extreme supply

- **Issue:** Checked products such as `supply * recognized` can overflow during shortfall conversions.
- **Accepted:** No change is planned at this scale: approximately `2^128` share units, or `3.4e20` cUSD, when the factors are similarly sized. The exact boundary depends on state and execution path.

### Fixed borrowing and repayment

#### Fixed rates omit unminted floating premiums

- **Issue:** Floating debt accrues before matching premium enters credit-backed supply. A fixed borrower can receive a lower quote before that premium is realized.
- **Accepted:** Fixed quoting does not checkpoint all floating markets. Later realization does not reprice the fixed loan.
- **Mitigation:** Regular keeper realization reduces the gap but provides no atomic guarantee. Long inactivity and high rates increase exposure.

#### Averaged utilization can misprice fixed loans

- **Issue:** Reserve movements and temporary deposits can leave averaged utilization above or below live utilization, affecting premiums for the full quoted term.
- **Accepted:** Pricing retains its averaging lag. Temporary liquidity can influence a quote and exit if reserves remain available; influencing the average does not require waiting a full averaging period.
- **Rationale:** Pricing from spot utilization alone would let brief deposits or withdrawals manipulate the rate locked in for an entire fixed loan. Averaging reduces sensitivity to these short-lived liquidity changes, at the cost of responding more slowly to lasting changes.
- **Mitigation:** Fixed borrowers can cap the combined premium on `borrow`, `borrowMore` and `extend` with `maxPremium`, and keepers can cap `extendAdmin` the same way. Execution reverts above the cap. This bounds the accepted cost, including credit borrowed and repaid around the call, without removing averaging lag.

#### Splitting fixed borrows can reduce premiums

- **Issue:** Splitting a fixed borrow into smaller draws can cost less total premium than borrowing the same principal for the same term in one draw.
- **Accepted:** Each draw is priced separately; the contracts do not aggregate draws to enforce the single-borrow price.
- **Mitigation:** Borrowers are permissioned and expected not to split draws solely to reduce premiums. This conduct restriction is not enforced on-chain.

#### Early fixed repayment does not refund premium

- **Issue:** Repaying a fixed loan early does not reduce the premium charged for its full term.
- **Accepted:** The full premium becomes debt when charged. Early repayment does not cancel its unearned portion or recover premiums already funded into vesting.

#### Overdue fixed interest depends on an extension

- **Issue:** Repayment after expiry does not add overdue interest. A borrower can repay before an extension and avoid charges for the overdue interval.
- **Accepted:** Overdue premiums are charged when the loan is extended, not automatically at expiry or repayment.
- **Mitigation:** Keepers should extend overdue loans once the grace period permits. Grace is capped at 7 days and cannot exceed the minimum term, so a borrower can avoid at most that much overdue interest and never more than the term they paid for. The contracts do not guarantee that extension happens before repayment.

#### Overdue rolls price arrears into the term multiplier

- **Issue:** Rolling an expired loan prices the arrears and the new term as one term. The term multiplier falls as that combined term approaches the maximum, so a long-overdue roll pays a lower multiplier on its new term than an on-time extension. Arrears are also charged at the rate when the roll happens, not the rates over the overdue interval.
- **Accepted:** Arrears stay short in operation. Keepers call `extendAdmin` once the grace period ends, so a roll carries roughly the grace period of arrears.
- **Mitigation:** Prompt keeper extensions bound both effects. The contracts do not enforce when an overdue loan is rolled; see Operational availability.

### Floating interest and indexes

#### Floating premium allocation depends on checkpoint frequency

- **Issue:** More frequent realization can increase underwriting's share of the same debt growth at liquidity providers' expense. Debt grows by the product of the two indexes, and within each realization interval the cross term from the rates compounding on each other is allocated to liquidity; shorter intervals shrink that term.
- **Accepted:** Premium allocation depends on realization frequency. Underwriting rewards are distributed to eligible tranche holders by weight; the caller receives no separate reward.
- **Mitigation:** A keeper is intended to realize premiums regularly. That cadence is not enforced. Total premium still reconciles to reported debt growth.

#### Checkpoint timing can affect total floating interest

- **Issue:** Changing IRM checkpoint frequency can change total calculated debt, separately from how premiums are split between recipients.
- **Accepted:** Compounding uses a cubic approximation, so different checkpoint schedules need not produce exactly the same interest.
- **Mitigation:** Long elapsed periods are split into intervals of at most one year to limit approximation error per interval. This does not eliminate checkpoint dependence.

#### Index arithmetic still has finite bounds

- **Issue:** At very large index values, arithmetic can revert and block operations that depend on those indexes.
- **Accepted:** Indexes are not automatically rebased. Results must fit in `uint256`, and `rayDiv` still has a stricter intermediate-multiplication limit.
- **Mitigation:** Full-precision, half-up `rayMul` prevents intermediate multiplication overflow when the final result fits, covering index growth and supply averaging.

### Premium distribution and vesting

#### Late depositors earn premiums generated before entry

- **Issue:** Entering near premium funding can capture rewards without having provided capital throughout the earning interval or loan term.
- **Accepted:** Premiums reward current eligible balances as they vest. Old and new tranche shares have the same withdrawal and locking rules; neither group is guaranteed an exit.
- **Mitigation:** Configurable vesting spreads rewards over time. It does not require a minimum holding period or reserve rewards for historical holders.

#### Underwriter pools vest harvested premiums again

- **Issue:** Already-vested tranche premiums enter the Underwriter's vesting pot, where later pool depositors can earn them.
- **Accepted:** Underwriters claim tranche rewards only through keeper `report` calls, or when the curator removes a tranche. Immediate distribution would let someone enter just before a report, collect a share of accumulated rewards, and leave if liquidity permits. We vest again so earning those rewards requires continued participation.
- **Mitigation:** The curator controls the pool's vesting period. Later entrants can still earn, but the harvest is distributed over time rather than paid out immediately.

#### Borrowers earn part of their own fixed premium

- **Issue:** Newly borrowed cUSD can earn a share of the loan's upfront liquidity premium.
- **Accepted:** Borrowed tokens remain eligible for rewards. Holding them has an opportunity cost, but the resulting rebate can still be substantial.
- **Mitigation:** Premiums are shared across all opted-in cUSD holders, limiting the borrower's rebate to its proportional share. Other holders dilute that share, although it can remain large if the borrower dominates opted-in supply. Longer vesting spreads the rebate over time; the cUSD deployment default is 7 days.

#### Premium rounding and capped claims can leave rewards unpaid

- **Issue:** Per-share rounding can leave funded rewards unclaimable. Separately, if a claim exceeds spendable premium, payment is capped and the unpaid entitlement is cleared.
- **Accepted:** Rounding dust can remain unclaimable, and capped claim shortfalls are not carried forward. Later funding does not restore a cleared entitlement.
- **Mitigation:** Underwriters below 1% of par reject new capital, preventing recapitalization from inflating share supply and magnifying rounding loss. The claim cap limits payouts to spendable premium and protects cUSD redemption escrow; it does not preserve unpaid claims. `claimable()` previews the capped payout, so the Wrapper prices shares only against premium it can collect.

### Underwriter and tranche accounting

#### Underwriter pricing can use stale tranche values

- **Issue:** After an unreported loss, a holder can redeem idle cash at an inflated price, leaving more loss for remaining holders. Stale marks can also overcharge entrants or dilute existing holders.
- **Accepted:** Redemptions use cached tranche values, including the default position. Only deposit and mint quotes value the default position live; other positions remain cached.
- **Mitigation:** Keepers should report changes promptly, but an exit can arrive first. Issuance previews can differ from cached conversion views and can revert if default-tranche valuation fails.

#### Donations affect tranche and Underwriter valuations

- **Issue:** Donated collateral affects tranche share prices and the Underwriter marks derived from them. Positive-share deposits remain subject to rounding. The tranche kill threshold is 1% of `totalSupply()` in assets, which is 1% of par only at one asset per share, so a donation that raises the share price lowers the effective threshold. A heavily slashed tranche can then stay live and keep taking its full premium weight, which would otherwise pass to other tranches.
- **Accepted:** No additional donation-specific protection is adopted. Both layers retain 1,000 dead shares, and zero-share deposits revert. These defenses do not establish that every donation strategy is unprofitable.
- **Rationale:** Keeping a tranche alive this way requires donating assets that remain fully exposed to slashing; it does not avoid losses. A live tranche's premium weight does not depend on its remaining capital in any case.

#### Default allocation can reduce Underwriter exit liquidity

- **Issue:** Withdrawing idle funds and depositing again allocates them to the default tranche, reducing immediate liquidity for remaining holders. New deposits are likewise allocated rather than held to fill queued exits.
- **Accepted:** Deposits auto-allocate; exits pay only from idle balances. Managing the pool's liquidity is the allocator's responsibility.
- **Mitigation:** Curators can remove the default tranche, which holds new deposits idle to fill queued exits, or deallocate capital. Allocated or locked funds may delay exits.

#### Tranche exits can raise market LTV above the configured loan-to-value

- **Issue:** `lockedValue()` sizes the capital tranches must keep at each asset's `LT - buffer`, not by `loanToValue`. When `loanToValue` is below `LT - buffer`, senior exits can raise the market's debt-to-capital ratio up to `LT - buffer` and leave `totalDebt` above `creditLimit()`.
- **Accepted:** `loanToValue` limits new borrowing only. The exit lock follows the governor's asset LT and the guardian's buffer, which keeps debt at least the buffer below the liquidation threshold.
- **Rationale:** Locking against the market owner's `loanToValue` would let the owner lock tranche capital, including queued redemptions, by lowering it. A `loanToValue` of zero, used to stop new borrowing, would also make the lock divide by zero and block every tranche exit.
- **Mitigation:** Debt above `creditLimit()` stops further borrowing until capital returns or debt is repaid. The guardian can raise the buffer, or the governor lower an asset's LT, to hold more capital behind the debt.

#### Seeding an empty tranche costs the Underwriter pool

- **Issue:** An allocation into an empty tranche creates 1,000 permanent dead shares after pool issuance has been quoted, reducing pool NAV.
- **Accepted:** This one-time cost per newly funded tranche is borne through pool NAV. It is measured in smallest share units and is not necessarily charged solely to the new depositor. The pool's first deposit must be at least 100,000 wei, so one seed costs a new pool at most 1% of par.

### Liquidation and collateral pricing

#### Raising an asset's liquidation bonus can make existing debt unrecoverable

- **Issue:** Every market reads each asset's liquidation bonus live, and recoverable debt is the sum of each tranche's `capital / (1 + liquidationBonus)`. Raising an asset's bonus lowers recoverable debt in every market holding it at once. Where debt has grown past the credit limit through accrual, arrears, or a fall in collateral value, part of it can become unrecoverable. Because every asset keeps `LT × (1 + liquidationBonus) < 1` (using fractional ratios), that part always leaves the market unhealthy and liquidatable.
- **Accepted:** Governance can change the bonus up to `MAX_LIQUIDATION_BONUS` at any time. The setter does not check market state.
- **Rationale:** Debt within the credit limit stays recoverable at any allowed bonus: credit is at most `LT - buffer`, at most 90% of collateral, while at a 10% bonus recoverable debt is about 90.91% of collateral. Blocking increases while a market is distressed would also prevent raising liquidator incentives when they are most needed.
- **Mitigation:** Before raising the bonus, governance should review markets whose debt exceeds their credit limit. An execution delay can be applied to `setAssetRisk` through AccessManager role configuration. A higher bonus does not write off debt; write-offs remain a separate guardian action.

#### Liquidation rounding can reduce collateral payouts

- **Issue:** Collateral payouts round down to token units, so a liquidator can receive less than the intended repayment-plus-bonus value.
- **Accepted:** Any residual value left after the liquidation waterfall is not refunded or deducted from the liquidator's cUSD repayment. A rounding remainder is not passed to the next tranche, so the liquidator rather than a senior tranche absorbs it, at less than one token unit per liquidation.
- **Mitigation:** Liquidators must account for collateral token precision when sizing repayments, especially small ones.

#### Liquidation has no minimum output

- **Issue:** `liquidate` bounds only the cUSD spent. The liquidation waterfall chooses which collateral tokens are delivered, a liquidation landing first can shrink `repaid` without reverting, and delivered value is measured at the oracle, which may lag the market.
- **Accepted:** Liquidation is restricted to the LIQUIDATOR role, and the call returns `repaid` and `valueSlashed`. A minimum measured at the oracle would not protect against an oracle that lags the market.
- **Mitigation:** Liquidators must check the returned `repaid` and `valueSlashed`, and the tokens received, in their own contract, reverting when the outcome is not acceptable.

#### Unavailable collateral prices can block market operations

- **Issue:** If a funded tranche's price is unavailable, market borrowing, liquidation, and exits that require that price can revert. This includes a tranche with zero `maxCapital`: its collateral still counts towards health and sits in the liquidation waterfall, so it is still priced. Once the market is liquidatable, `removeTranche` cannot clear it either.
- **Accepted:** These operations require valid prices and may stop until pricing is restored. Valuing such a tranche at zero would let liquidations pass it and slash more senior tranches first.
- **Mitigation:** The oracle tries a secondary source when the primary fails, and governance can restore a price with `setSource`. Tranches without live shares do not need price valuation, a market owner can remove a tranche whose feed has failed if the rest can back the debt, and debt-free tranche exits remain available.

### Redemption queues

#### Queued redemptions remain exposed to losses and changing liquidity

- **Issue:** Queued shares earn no new premiums and remain exposed to losses. Previously claimable shares can become pending again if unlocked liquidity falls, including when new borrowing raises a junior tranche's lock: queued shares are excluded from `creditLimit` but still back the debt. After a request settles out of order, a fall in liquidity can leave earlier and later requests claimable against the same unlocked shares; whichever claims first is paid, so a later request can exit ahead of an earlier one, which stays exposed to losses for longer.
- **Accepted:** Requests record shares, not a fixed payout or permanently reserved assets. Value and availability are determined at claim time; requests cannot be cancelled. Junior tranches are first-loss capital, and being locked again by new borrowing is part of that risk.
- **Mitigation:** Rewards earned before queueing remain claimable. Instant exits avoid waiting where liquidity permits. Integrators must handle changing availability and claim reverts.

#### Redemption claims have no slippage bound

- **Issue:** `redeem` and `withdraw` take no minimum assets out or maximum shares in. Payouts are priced when the request is claimed, so bad debt recognized between a request becoming claimable and its claim lowers the assets paid per share.
- **Accepted:** ERC-7540 claims, like ERC-4626, carry no minimum or maximum and expect external callers to manage lower returns.
- **Mitigation:** Callers that need a bound check the returned `assets` or `shares` in their own contract, or through an ERC-7540 operator contract, and revert when the outcome is not acceptable.

#### Many redemption requests can make aggregate claims expensive

- **Issue:** Aggregate claims collect and sort a controller's requests. Large request counts can make those calls too expensive to execute.
- **Accepted:** Request counts are uncapped, and others can transfer requests to a controller without its approval, including dust requests.
- **Mitigation:** Controllers can claim individual request IDs without sorting their full request list. This avoids the aggregate call but may require multiple transactions.

## Operating assumptions

- **Supported collateral:** Tranches and Underwriters hold collateral directly and assume a transfer moves exactly the stated amount. Fee-on-transfer, rebasing and transfer-hook (for example ERC-777) assets are unsupported and must be excluded during asset selection; deposits do not check for these token behaviors. cUSD is rejected as collateral because it is also the premium token.
- **Curator trust:** Registering a tranche lets the Underwriter allocate to it; each allocation approves the tranche for exactly the amount deposited, and no standing approval remains. Registration only admits tranches the Registry deployed that hold the Underwriter's asset; curators remain trusted to choose markets whose risk suits the pool.
- **Shared borrower authority:** Borrowing operators within a market must be mutually trusted. Borrower permission allows `borrowMore` or `extend` on any eligible fixed loan ID, without a per-loan owner check. Credit capacity and collateral are shared across the market.
- **Deposit admission:** Tranche and Underwriter deposit permissions apply to the caller. Admitted callers can deposit for any receiver, and shares remain transferable. Admission does not restrict who can hold shares.
- **Role configuration:** Choosing role ids is the responsibility of the controlling party. Borrower and allocator roles must be registry operator roles, because those entry points must never be public; a depositor role may be any role, including PUBLIC. Setting it to a protocol role such as GUARDIAN or KEEPER affects only that instance and is undone by setting it again. `createChildRoles` accepts any parent except PUBLIC, so a group may be administered by a protocol role such as the keeper or guardian. A parent held only by contracts that never grant roles leaves the group's membership frozen; choosing the parent correctly is the caller's responsibility.
- **Retired premium:** Once a Tranche or Underwriter is retired and nothing is staked, the governor may recover its unvested premium. Holders who have not opted in by then cannot claim it later; credited premium and principal are unaffected.
- **Tranche capital caps:** `maxCapital` limits a tranche's contribution to borrowing capacity and to the backing that frees the tranches above it, not deposits or loss exposure. Lowering a junior's cap while the market has debt can lock the tranches above it. Collateral above the cap remains available to the liquidation waterfall.
- **Governance and upgrades:** Privileged roles are trusted to configure permissions, economic parameters and implementations correctly. Upgrades must preserve existing storage and accounting.
- **Operational availability:** Keepers, guardians and authorized liquidators must perform reporting, premium realization, overdue extensions and liquidation promptly. The contracts do not guarantee a response time.
- **Temporary pause:** The cUSD pause is intended as a temporary emergency measure. Guardians must lift it when safe; it does not expire automatically. Pausing blocks minting and burning, including borrowing, repayment, liquidation, cUSD deposits and redemption, and `coverBadDebt`. Any market premium charge that mints also waits: fixed extensions that charge premium and, once a floating market has accrued premium, its premium realization, write-offs, tranche changes and multiplier changes. Fixed write-offs remain available. Transfers remain enabled, while interest accrual and loan expiry continue.
- **Oracle accuracy:** Configured feeds must report accurate prices in the expected units. A fresh, positive but incorrect primary price is accepted; the secondary source is a fallback, not a cross-check.
- **Reserve asset peg:** Minting treats one whole reserve token as one cUSD. A reserve token's dollar depeg does not automatically change that conversion.
- **Reserve liquidity and custody:** Invested reserves depend on the external vault and keeper recalls. Redemptions do not automatically recall investments, and changing the reserve-vault address does not migrate existing funds.
- **Approved operators:** Users must trust approved redemption operators, which can direct claim payouts. Any zap acting as an operator must independently authenticate the user's instructions and intended recipient.
