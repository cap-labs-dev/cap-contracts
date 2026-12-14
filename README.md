# CAP Network Contracts

CAP is a stablecoin and credit protocol. It issues **cUSD** against reserve-token deposits and credit extended to permissioned borrowers. Collateral providers supply capital to market tranches that back this credit and earn borrower premiums. **stcUSD** wraps cUSD in a vault that incorporates vested premiums into its share value.

This repository contains the Solidity contracts, deployment tooling, and Foundry unit, integration, fuzz, and invariant tests.

See [Known issues and accepted behavior](KNOWN_ISSUES.md) for accepted risks, mitigation boundaries, and the current vesting defaults.

## How the protocol works

- **Stablecoin liquidity:** users deposit the configured reserve token to mint cUSD at par, adjusted for token decimals. Markets can also mint credit-backed cUSD when an authorized borrower draws credit. Repayments burn cUSD and reduce outstanding credit.
- **Collateral and tranches:** providers deposit collateral ERC20s directly into `Tranche` contracts, which hold them. A collateral asset cannot be cUSD, which tranches and underwriters receive as premium. Tranche capital, oracle prices, and market risk limits determine borrowing capacity. Liquidations consume junior collateral before senior collateral; providers can lose deposited capital.
- **Credit markets:** `FloatingMarket` accrues premiums through debt indexes. `FixedMarket` records individual loans with a term and premiums charged on borrowing or extension. Both use shared credit limits, health checks, liquidation, and bad-debt accounting.
- Each market supports at most **10 configured tranches**, including empty, killed and zero-weight tranches. This is a fixed code limit with no administrative setter, enforced before deployment or premium settlement during tranche configuration. The market owner can remove a tranche with `removeTranche` when the remaining tranches, each counted up to its cap, can back the debt; the removed tranche is retired and its holders can exit.
- **Empty floating markets:** With no scaled debt, debt is zero without evaluating indexes. Index views use a liquidity index of one ray and the current IRM underwriter index. An empty-market premium checkpoint resets the local liquidity index and refreshes both IRM baselines before new borrowing; no premium is minted for the empty interval. The combined index can decrease between debt lifecycles.
- **Underwriter pools:** an `Underwriter` pools provider capital, allocates it across registered tranches, and distributes their premiums. Position values are cached and refreshed through allocation, deallocation, and reporting operations; keepers should report non-default positions after slashes or other value changes, though reporting does not prevent a deposit from arriving first. A position update permanently retires the pool if its recorded assets fall below 1% of share supply (1% of par at one asset per share), and a deposit that would leave the pool below that threshold reverts. Retired pools reject new deposits and mints while keeping exits and premium claims open; new capital uses a fresh pool. A killed default tranche also makes `maxDeposit` and `maxMint` return zero until that default is removed or replaced with a live tranche, without retiring an otherwise healthy pool. Deposit and mint quotes value the default-tranche position live, including queued shares and holdings whose recorded debt is zero; other positions keep their cached values. Use `previewDeposit` and `previewMint` for issuance quotes: they can differ from the cached `convertToShares` / `convertToAssets` quotes and, with an existing share supply, propagate failures from the default tranche's valuation. Harvested tranche premiums vest again in the pool's own pot, on a period the curator sets through `PremiumVesting.setVestingPeriod`, so later depositors can earn premiums generated before they joined; already-credited rewards stay with their holders, and reporting cadence sets when vesting starts. See [Underwriter pricing can use stale tranche values](KNOWN_ISSUES.md#underwriter-pricing-can-use-stale-tranche-values) and [Underwriter pools vest harvested premiums again](KNOWN_ISSUES.md#underwriter-pools-vest-harvested-premiums-again).
- **Deposit rounding:** Stablecoin, Tranche, Underwriter, and Wrapper deposits and mints must issue nonzero shares. Zero-share executions revert before assets are transferred; previews can still quote zero. This also prevents an Underwriter allocation from donating assets for zero tranche shares. Positive share outputs remain subject to normal rounding.
- **Protocol fee:** the governor can set a fee receiver and a rate for each premium leg on the `Registry` (`setProtocolFee`, each rate at most `MAX_FEE_RATE`, 50%). Every market reads it at charge time: `BaseMarket._chargePremium` takes the liquidity share and the underwriter share off the top and mints them to the receiver as plain cUSD, then splits the rest as below. The borrower's charge and the credit-backed supply are unchanged; only the split is. A zero receiver switches the fee off. The fee is taken once at origination: premium that falls back from ineligible tranches is not taxed again, and premium an Underwriter harvests from tranches is not taxed on the way through. `fund` on cUSD (deposit-backed donations) is not taxed.
- **Curator fee:** an Underwriter's curator can set a fee recipient and rate (`setCuratorFee`, at most `MAX_CURATOR_FEE`, 50%) behind the curator role's execution delay. Each `report` pays that share of the premium it just claimed from the tranche to the recipient as plain cUSD, and only the remainder enters the pool's vesting pot. The rate in force at the claim applies. `setCuratorFee` first reports every registered tranche with an open position, so premium vested before a change pays the previous rate; positions left in removed tranches are not reported and pay the new rate on their next `report`. It stacks on the protocol fee: the tranche only ever receives the post-protocol-fee premium. Direct tranche depositors pay no curator fee.
- **Premiums:** borrower premiums fund cUSD holders and eligible tranches. Holders of cUSD, tranche shares, and underwriter shares opt in to earn vested premiums and claim them in cUSD. The `Wrapper` opts in on behalf of stcUSD holders and includes claimable premiums in its assets. Each contract has a configurable exponential vesting time constant, validated and stored during initialization alongside its access authority. At market creation, fixed-market tranches start at half the maximum term, rounded down to seconds; floating-market tranches, cUSD, and Underwriters start with `Registry.DEFAULT_VESTING_PERIOD` (12 hours), passed through their initializers. When adding a tranche later, the market owner calls the market's `createTranche`, which forwards to the Registry and is subject to any AccessManager execution delay on the owner's role (none by default), and passes the initial vesting period explicitly. Changing term limits does not change existing vesting periods. The governor can change the period for cUSD and tranches; the curator can change it for an Underwriter. Changes checkpoint elapsed vesting under the old period before applying the new period to the remaining pot. With continuous opted-in participation and no additional funding, approximately 86.47% of a premium pot vests over two periods.
- **Exits:** cUSD, tranches, and underwriter pools support queued redemptions and instant exits when liquidity and credit constraints permit. Recognized losses can affect exit value. Redeeming stcUSD returns cUSD; redeeming cUSD returns the reserve token.
- **cUSD shortfalls:** exit pricing uses supply excluding performing credit (`totalSupply - creditBackedSupply`), so credit issuance and repayment do not change the haircut for an identical exit. Managed backing (`backing` / `totalAssets`) still includes performing credit. Borrowed and deposited cUSD are fungible: borrowers can redeem against available reserves, absorbing bad debt through the haircut without repaying their loans. Repeated exits can exhaust cash and leave remaining holders backed entirely by credit; the pricing rule does not guarantee a minimum liquid reserve.
- **Configuration and access:** `Registry` creates markets and underwriter pools and wires their roles through OpenZeppelin `AccessManager`. `Oracle` prices collateral, and `InterestRateModel` supplies rate calculations. Markets, tranches, and underwriter pools use beacon proxies; core infrastructure contracts use UUPS proxies.

Floating debt grows by the product of the liquidity and underwriter indexes, so the borrow cost is both rates compounded together on total debt: each rate also accrues on the interest the other has added. Floating markets allocate underwriting premium using the liquidity index at the previous realization, then allocate the remaining debt growth to liquidity, so the cross term from the two rates compounding within each realization interval goes to liquidity. For the same index and debt path, more frequent realization can increase underwriting's share, up to rounding. This intentionally incentivizes eligible underwriters to realize premiums and fund both pools for vesting sooner; the benefit is shared through the existing tranche allocation, with no separate caller reward. Total minted premium always equals reported debt growth, and realization does not change borrower debt.

Core implementations are in [contracts/cap](contracts/cap), public interfaces in [contracts/interfaces](contracts/interfaces), and premium accounting in [PremiumVesting.sol](contracts/utils/PremiumVesting.sol).

### Collateral risk

Liquidation threshold (LT) and liquidation bonus are set per collateral asset by the governor with `IInterestRateModel.setAssetRisk`, and a tranche can only be created for a configured asset. Markets read them live. Health is `Σ capitalᵢ × LTᵢ / debt`, each tranche's credit is `capitalLimitᵢ × min(LTV, LTᵢ - buffer)`, and liquidation slashes junior first at each tranche's own bonus. The market's `liquidationThreshold()` is the capital-weighted LT of its tranches; `loanToValue + buffer` must not exceed it when either is set.

### Write-offs and market health

A guardian can write off derived unrecoverable debt while a market is unhealthy. A write-off reduces market debt and credit-backed cUSD supply and increases recognized cUSD bad debt, without slashing collateral or adding reserves. The remaining debt may be healthy: the health requirement applies before the write-off, and continued liquidatability is not guaranteed. Liquidation is blocked while the remaining market debt is healthy.

Ignoring integer rounding, a full floating-market write-off with nonzero remaining debt leaves debt at `capital / (1 + liquidationBonus)` and health at `LT × (1 + liquidationBonus)`, with ratios expressed as fractions. With a 2% liquidation bonus, the remaining debt can be healthy at an LT of approximately 98.0392% or higher. The buffer affects collateral locking and LTV validation, but does not enter the health or recoverable-debt calculation.

The buffer must be at least 10% (`0.1e27`) and strictly below the market's LT, both at initialization and when changed. Each tranche's credit uses `min(LTV, LT - buffer)` at its asset's LT, so increasing the buffer or lowering an asset's LT tightens the effective borrowing limit even if the stored LTV is higher. With LT capped at 100%, credit capacity is at most 90% of eligible collateral. Even at the maximum 10% liquidation bonus, a full write-off leaves approximately 90.91% of total collateral value as debt, preventing the write-off from immediately reopening borrowing capacity against the same collateral.

Write-offs do not permanently pause borrowing; later repayments or collateral changes may create available credit. A healthy state after a write-off does not mean the recognized loss has been covered or new reserves have arrived.

Guardian procedure: when `LT × (1 + liquidationBonus) >= 1` (using fractional ratios), prioritize liquidation while the market is unhealthy, before writing off the remaining unrecoverable debt. Writing off first can make the residual healthy and block collateral recovery through liquidation. If liquidation is unavailable and the guardian proceeds with a write-off, it accepts that residual and the possibility of further write-offs as premiums accrue. The minimum buffer prevents immediate new borrowing against unchanged collateral; it does not enforce liquidation ordering or guarantee recovery of the remaining collateral.

## Development setup

Required: Git, Node.js **24.12.x**, Yarn **1.22.22**, and Foundry **v1.5.1**. Install Foundry with [foundryup](https://getfoundry.sh/). The checked-in configuration uses Solidity **0.8.36** and the **Osaka** EVM target.

Run from the repository root:

```sh
foundryup --install v1.5.1
npm install --global yarn@1.22.22
git submodule update --init --recursive
yarn install --frozen-lockfile
forge --version
```

`yarn install` also installs Git hooks and writes `remappings.txt`. CI uses `--ignore-scripts` to skip those local setup steps.

### Build and test

```sh
yarn compile                        # Build with the default Foundry configuration
yarn build                          # Build with the package's --skip Test filter
yarn test                           # Unit, integration, and fuzz — skips test/invariant
yarn test:invariants                # Invariant campaigns only
forge test --match-contract DebtLifecycleTest -vvv
forge fmt --check                   # Check Solidity formatting

# Full suite with explicit fuzz/invariant budgets and saved metrics
bash script/run-fuzz-tests.sh local  # 256 fuzz runs; 32 invariant sequences, depth 64
bash script/run-fuzz-tests.sh pr     # 1,000 fuzz runs; 256 sequences, depth 128
bash script/run-fuzz-tests.sh deep   # 10,000 fuzz runs; 2,048 sequences, depth 256

# Reproduce a seed, or run only the new fuzz/invariant tests
FOUNDRY_FUZZ_SEED=0xcafef00d bash script/run-fuzz-tests.sh pr
bash script/run-fuzz-tests.sh local --match-path 'test/invariant/*'
```

Invariant budgets apply per campaign. Logs, seeds, source hashes, and metrics are written to `artifacts/fuzz-and-invariant-tests/`. See the [fuzz and invariant guide](test/invariant/README.md) for properties, assumptions, profiles, and reproduction instructions.

Local protocol tests deploy their own fixtures. Migration tests require `ETH_RPC_URL` and skip when it is unset:

```sh
ETH_RPC_URL='<Ethereum RPC URL>' forge test --match-path 'test/migration/*' -vvv
```

### Coverage and analysis

```sh
yarn test:build             # Compile contracts, tests, and scripts with --via-ir
yarn coverage:forge         # Coverage summary
yarn coverage:forge:report  # LCOV and HTML report in coverage/
yarn test:slither           # Slither analysis
```

The HTML report requires `lcov`/`genhtml`; static analysis requires [Slither](https://github.com/crytic/slither).

## Interact with a deployed protocol

Addresses for a chain are in [config/cap-v2.json](config/cap-v2.json). See [config/README.md](config/README.md) for the layout. Zero addresses are undeployed. Market, tranche, and underwriter instances come from Registry creation events, not that file.

```sh
cast wallet import cap-operator --interactive

export RPC_URL='<target-chain RPC URL>'
export ACCOUNT='cap-operator'
export USER_ADDRESS='<address of that account>'
export CUSD='<infra.stablecoin>'
export RESERVE_TOKEN='<stablecoinUnderlying>'
```

Amounts are integers in smallest units. cUSD and debt use **18 decimals**; reserve and collateral use the token's decimals. Health and rate ratios use **27 decimals** (`1e27` is 1).

`cast call` reads state; `cast send` submits a transaction with a Foundry keystore account. Signatures are in [contracts/interfaces](contracts/interfaces); role IDs are in [CapRoles.sol](contracts/utils/CapRoles.sol).

```sh
cast call "$CUSD" 'balanceOf(address)(uint256)' "$USER_ADDRESS" --rpc-url "$RPC_URL"
cast send "$RESERVE_TOKEN" 'approve(address,uint256)' "$CUSD" "$ASSETS" --rpc-url "$RPC_URL" --account "$ACCOUNT"
cast send "$CUSD" 'deposit(uint256,address)' "$ASSETS" "$USER_ADDRESS" --rpc-url "$RPC_URL" --account "$ACCOUNT"
yarn check-roles --rpc-url "$RPC_URL"
```

A few protocol-specific notes:

- Tranches and underwriters are ERC-4626 vaults over their collateral ERC20: approve the ERC20 to the tranche or underwriter, then deposit. Withdrawals and redemptions pay the ERC20. An underwriter approves a tranche only for the exact amount of each allocation.
- Market repayment burns the caller's cUSD and does not need an ERC20 approval. Pass `cast max-uint` to clear remaining premium debt.
- Fixed-market `borrow`, `borrowMore`, `extend` and `extendAdmin` take a `maxPremium` argument in 18-decimal cUSD units, covering the combined liquidity and underwriting premium for that draw or extension. Execution reverts above the cap; `type(uint256).max` disables it. Quote extensions with `premiumForExtension`. Quote a `borrowMore` top-up with `premiumForBorrow(principal, expiry(id) - block.timestamp)`; that remaining term can exceed a since-lowered `maximumTermLimit` and is priced as given.
- `availableCredit()` is headroom for total debt. On a fixed market the full-term premium is charged as debt at borrow, so size a draw with `maxPrincipal(term)`, or pass `type(uint256).max` as the principal to borrow the maximum.
- Fixed-market `liquidate` takes a strictly ascending list of loan ids and checks health once, so one call can bring a market whose debt is spread over several loans back to its target health. Pass a single-element list for one loan.
- Queue an exit with `requestRedeem`, then `redeem` the claimable amount. Instant exits stay within `maxInstantRedeem`. Async `previewRedeem` and `previewWithdraw` are unsupported.
- Call `optIn` and `claim` on cUSD, tranche, or underwriter shares. The wrapper opts in for stcUSD holders.

### Views and event checkpoints

Registry `markets(start, end)`, `tranches(start, end)` and `underwriters(start, end)` use an exclusive end and clamp both bounds to the collection length. An oversized final page returns the remaining entries; a start at or beyond the length returns an empty array. Inverted requested ranges still revert. `(0, type(uint256).max)` returns the full collection. Market `tranches()` returns its full list, bounded to ten entries. Underwriter `registeredTranches()` also returns the full list; curators should keep it small because no count limit is enforced.

`PremiumAccrued(perShare, remainder, staked)` records the vesting state whenever its checkpoint timestamp advances, including idle and rounded-to-zero accruals. Use the event's block timestamp as the new vesting baseline. The event precedes the calling operation's funding or balance changes: replay subsequent `Fund`, `Transfer`, `OptIn`, `OptOut`, `Claimed` and `SetVestingPeriod` events in order. Project accrual between checkpoints using the configured period and contract rounding. Tranche and underwriter NAV exclude separately claimable cUSD premiums; the wrapper includes its claimable cUSD premium in `totalAssets()`. `claimable()` is capped at the payer's spendable premium (for cUSD, its own balance less `redemptionQueue()`), matching what `claim()` pays, so off-chain replicas must apply the same cap.

Market premium views are gross of fees. `FloatingMarket.premium()` and the fixed-market `premiumForBorrow` / `premiumForExtension` quotes are what the borrower is charged; with a protocol fee set, the pools receive those amounts less `registry.protocolFee()`, so pool-side yield projections must apply the rates themselves. `ChargeProtocolFee(receiver, liquidityFee, underwriterFee)` gives the split at each charge and `ChargeLiquidityPremium` / `ChargeUnderwriterPremium` carry the net amounts actually funded. Likewise `Reported(tranche, reward, gain, loss)` on an Underwriter carries the premium net of the curator fee, with `ChargeCuratorFee(tranche, recipient, fee)` emitted just before it for the gross. Every `PremiumVesting` pot only ever holds net premium, so `vested`, `remaining`, `pendingPremium`, `claimable` and `Fund` need no fee adjustment.

`PremiumIndexUpdated(liquidityIndex, underwriterIndex)` records floating-market index baselines at initialization and premium checkpoints, including empty-market resets. Funded same-timestamp calls that keep the cached indices emit no additional checkpoint. The liquidity index is market-local, not the global IRM index. Debt reconstruction must also replay debt movements, IRM updates and market multiplier changes with the contract's rounding; the checkpoint alone is not a debt balance.

### Zap authorization for queued redemptions

Queued claims follow [ERC-7540](https://eips.ethereum.org/EIPS/eip-7540): the caller must be the request controller or its approved operator. ERC20 share allowance can authorize `requestRedeem`, but does not authorize claiming an existing request.

For a user-controlled request, approve a trusted zap with `setOperator(zap, true)` on the cUSD, tranche or underwriter contract. The zap can then call `requestRedeem(shares, user, user)` and, once claimable, `redeem(requestId, shares, receiver, user)` or the corresponding `withdraw`. Revoke approval with `setOperator(zap, false)`. This approval is separate from the ERC20 approval used for collateral deposits.

Operator approval gives the zap authority to direct payouts and transfer requests. The zap must authenticate the user for every operation: direct calls should derive the owner/controller from the caller, and relayed calls must verify a user-signed instruction binding the vault, request, amount, recipient and any swap parameters, with a nonce and deadline. Apply these checks throughout any batching or callback paths. A public bundler that forwards arbitrary calls using its own operator approval is unsafe: another caller could use that approval to redirect a user's redemption. Signing an operator approval alone does not authenticate the subsequent zap operation. No zap implementation or signed operator extension is included here.

## Deploy infrastructure

[Deploy.s.sol](script/Deploy.s.sol) deploys fresh shared infrastructure through CreateX, initializes access control, seeds the wrapper, and writes the result to `config/cap-v2.json`. It does not create or configure individual credit markets. The target chain needs the canonical CreateX factory and support for the configured EVM bytecode.

Before running it:

- Add the target chain's entry to `config/cap-v2.json`, using the existing schema. Keep its deployer and token fields aligned with the environment; the serializer preserves those fields.
- Set `STABLECOIN_UNDERLYING`. Optionally set `RESERVE_VAULT` and a bytes32 `SALT_NAMESPACE` for a distinct deterministic deployment.
- Set `ADMIN`, `GOVERNOR`, `KEEPER`, `GUARDIAN`, and `LIQUIDATOR` as needed. Unset role addresses default to the broadcast sender. The role checker expects the deployer's admin role to be removed, so use a separate `ADMIN` for that handoff.
- Fund the sender with gas and enough reserve tokens to seed one cUSD of permanent wrapper shares.

```sh
export STABLECOIN_UNDERLYING="$RESERVE_TOKEN"
export ADMIN='<admin address distinct from the deployer>'

# Simulate with an explicit sender; this also writes the local address config
forge script script/Deploy.s.sol:Deploy --rpc-url "$RPC_URL" --sender "$USER_ADDRESS"

# Broadcast the deployment with the same sender and configuration
yarn deploy --rpc-url "$RPC_URL" --sender "$USER_ADDRESS" --account "$ACCOUNT"

yarn check-roles --rpc-url "$RPC_URL"
```

After deployment, configure oracle sources, market creation permissions, market rates/risk parameters, and participant roles through `Registry`, `Oracle`, and `AccessManager` before opening credit. Existing cUSD/stcUSD proxies move to v2 through [contracts/migration/Migrator.sol](contracts/migration/Migrator.sol), which carries the runbook and upgrades both proxies in one checked transaction; [script/deploy/service/MigrateInfra.sol](script/deploy/service/MigrateInfra.sol) deploys it. The fresh deployment command is not an upgrade procedure.

## Repository layout

- [contracts/cap](contracts/cap): stablecoin, collateral custody, markets, tranches, underwriters, registry, rates, and oracle.
- [contracts/ERC7540](contracts/ERC7540): queued redemption and operator accounting.
- [contracts/utils](contracts/utils): premium vesting, role IDs, asset IDs, and arithmetic.
- [script](script): deployment, role inspection, and fuzz/invariant runners.
- [config](config): chain-specific infrastructure addresses; older configuration is under `archive/`.
- [test](test): unit, integration, migration, and numerical/stateful property tests.

Generated build output, coverage reports, campaign artifacts, and Foundry failure caches are ignored by Git. Preserve minimized counterexamples and turn confirmed failures into regression tests.
