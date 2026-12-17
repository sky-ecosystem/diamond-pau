# Operational Requirements

This document describes operational requirements for deploying and managing integrations with PAU.

---

## Protocol Seeding Requirements

Certain protocols require initialization before PAU can safely interact with them.

### ERC-4626 Vault Seeding

**Requirement:** All ERC-4626 vaults **MUST** have initial burned shares.

| Aspect             | Details                                                              |
| ------------------ | -------------------------------------------------------------------- |
| **Purpose**        | Prevents rounding-based frontrunning attacks                         |
| **Implementation** | Initial shares must be minted and burned (sent to zero/dead address) |
| **Permanence**     | Burned shares must be unrecoverable                                  |

**Additional Protection:** Donation attacks are protected against with the `maxExchangeRate` mechanism.

**Attack Prevented:** Without burned shares, an attacker could:

1. Deposit minimal amount to get shares
2. Donate assets directly to vault to inflate share price
3. Exploit rounding when victim deposits to steal funds

### Curve Pool Seeding

**Requirement:** Curve pools must be seeded with initial liquidity before use. Seeding must be done to an unrecoverable address (e.g, address(1)). This will prevent any unintended behaviours.

### Uniswap V4 Pool Seeding

**Requirement:** Uniswap V4 pools must be seeded with initial liquidity before use. Seeding must be done to an unrecoverable address (e.g, address(1)). This will prevent any unintended behaviours.

### Uniswap V4 Token Configuration

**Requirement:** Every token of an onboarded Uniswap V4 pool **MUST** be configured via `setTokenConfig` (see [Token Valuation](./LIQUIDITY_OPERATIONS.md#token-valuation)).

| Aspect                     | Details                                                                                                                                                                                                                                                                                       |
| -------------------------- | --------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------- |
| **Upgrades**               | Tokens of already onboarded pools must be configured in the same spell that upgrades the facet, otherwise all operations (minting, increasing, swapping and decreasing) revert                                                                                                                                             |
| **`PEGGED` tokens**        | Only USD-pegged tokens. Yield-bearing tokens that do not expose their exchange rate via `convertToAssets` (e.g. bridged sUSDS on L2s) **MUST NOT** be configured as `PEGGED`; this is only detected for tokens that implement `convertToAssets`                                              |
| **`VAULT` tokens**         | Only single-level ERC4626 vaults over a USD-pegged asset, with a non-decreasing exchange rate that can not be manipulated within a transaction: L1 sUSDS, SparkVault V2. Other vault types are currently not supported                                                                |
| **`maxGrowthPerYear`**     | Should be set above the max expected yield of the vault (otherwise actions revert until the token is reconfigured), but as low as possible, as it bounds how far `convertToAssets` can deviate from the last observed rate                                                                     |
| **Tick limits**            | The vault USD price is accepted anywhere within its allowed range, whose width grows with the time since the token was last used (e.g. ~0.03% after one day at 10% per year), which shifts the USD price at the ticks of a position accordingly. The USD price tick limits (`tickLowerMinUsdPrice`, `tickUpperMaxUsdPrice`) should be sized with that slack in mind, or the token should be used (or reconfigured) regularly |
| **Tick limit drift**       | The USD price at the ticks of an existing position drifts as vault yield accrues: it rises when token1 is the vault, falls when token0 is the vault, and moves with the yield differential when both are vaults (the direction can then flip). The drift is roughly `abs(ln(1 + apy1) - ln(1 + apy0)) / 365 / ln(1.0001)` ticks per day, i.e. ~1 tick per day per 4% of yield differential. Once a tick drifts past its limit, `increasePosition` reverts for that position (`decreasePosition` is not affected) and liquidity can only be added by minting a new position. The limits **MUST** therefore be sized for the intended lifespan of the position: band width in ticks (`ln(tickUpperMaxUsdPrice / tickLowerMinUsdPrice) / ln(1.0001)`) should be roughly >= position width + drift per day × days, with the slack on the side the position drifts toward (double it if the position is minted in the middle of the band). E.g. with a `0.9999e18` to `1.0001e18` band, `increasePosition` started reverting after ~2 hours for sUSDS/USDT and after ~34 hours for sUSDS/skyUSDT in a fork test (December 2026 rates) |
| **Exchange rate decrease** | A vault USD price below the reference blocks minting, increasing and swapping, and requires an investigation and the token to be reconfigured                           |
| **Pool price drift**       | The pool price only moves when someone trades, while its USD price drifts with vault yield at the same rate as the ticks of a position. If no liquidity is in range at the pool price (e.g. the fair price moved past the last position), nobody trades and the pool price goes stale. Once it has drifted further than `maxSlippage` allows (`ln(1e18 / maxSlippage) / ln(1.0001)` ticks, e.g. ~10 ticks for 0.999e18), mint and increase revert. The allocator can not move a stale pool price via swap, but any account can, with a price-limited swap directly on the pool manager. `maxSlippage` should therefore be sized for the longest expected time without trades, or a new position should be minted before the fair price leaves the current one                                                                      |

---

## Token Requirements

All ERC-20 tokens used with PAU must be:

| Requirement         | Rationale                                                  |
| ------------------- | ---------------------------------------------------------- |
| **Non-rebasing**    | Rebasing tokens cause accounting inconsistencies           |
| **≥6 decimals**     | Prevents precision loss in rate limit calculations         |
| **Standard ERC-20** | Non-standard implementations may cause unexpected behavior |

---

## Rate Limit Configuration

- Rate limits **must** be configured for each specific integration
- Unconfigured integrations will revert on interaction
- Rate limit keys act as a whitelist (see [Rate Limits](./RATE_LIMITS.md))

# Maple Deposits

Maple Finance pools have an impairment lifecycle where `unrealizedLosses` can rise while `totalAssets` remains unchanged. Deposits price shares using `convertToShares`, which uses gross `totalAssets`, while redemptions price shares using `convertToExitAssets`, which is decreased during impairment. Therefore, deposits and immediate redemptions will be subject to immediate losses on an impaired pool.

The `ERC4626Facet` does not check that `unrealizedLosses()` is zero on a Maple pool during the deposit flow, which can result in socializing pre-existing losses onto PAU through fresh deposits.

Governance (via a spell to set rate limits for deposits to such Maple Pools) should mitigate this risk as soon as unrealized losses are posted to a Maple pool.

---

## OTC Buffer Deployment

When deploying a new OTC buffer:

1. Deploy the `OTCBuffer` contract
2. **Critical:** `initialize` the contract to set up the access controls and set infinite allowance (`type(uint256).max`) to the `ALMProxy`
3. Configure the OTC buffer address in the controller
4. Set appropriate rate limits and slippage parameters

**Failure to set infinite allowance will cause OTC swap completions to fail.**

---

## Uniswap V3/V4 Pool Onboarding

### Asset Restrictions

Only pools with 1:1 assets should be onboarded. For Uniswap V4, ERC4626 vaults over a USD-pegged asset (e.g. sUSDS/USDT) are also supported, valued at their exchange rate (see [Uniswap V4 Token Configuration](#uniswap-v4-token-configuration)):

- USDC/USDT ✓
- USDC/DAI ✓
- USDC/USDS ✓
- USDC/ETH ✗ (different underlying)
- USDC/WBTC ✗ (different underlying)

### Onboarding Process

1. Verify pool contains only whitelisted 1:1 stablecoins (or, for Uniswap V4, supported ERC4626 vaults over them)
2. Verify pool does not have dangerous hooks (Uniswap V4 pools must be hookless)
3. Configure rate limits for the specific pool
4. Configure pool parameters (e.g. tick limits, TWAP seconds, etc.) for the specific pool
5. Set appropriate slippage parameters (`maxSlippage` and `swapMaxSlippage`)
6. For Uniswap V4, configure every token of the pool via `setTokenConfig`

---

## Swap Asset Onboarding

### Asset Restrictions

Only 1:1 assets should be onboarded (e.g. USDS/USDT). Both assets must implement `decimals()`.

### Onboarding Process (where the counterpart is another PAU)

1. Wire `SwapAssetFacet` on both PAUs.
2. On each PAU from which swaps are intended to be initiated, configure a `LIMIT_SWAP_ASSET_INITIATE` key for each swap asset pair and counterparty tuple, and on each PAU from which swaps are intended to be atomically completed, configure a `LIMIT_SWAP_ASSET_COMPLETE` key for each swap asset pair and the initiating PAU tuple.
3. Set each key's `maxAmount` and `slope` in the native decimals of the asset that PAU sends (e.g. 18 decimals for USDS, 6 decimals for USDT).

Amounts sent in the higher-decimals asset must be a multiple of `10 ** (decimalsFrom - decimalsTo)` (e.g.`1e12`for USDS → USDT), otherwise the swap reverts with `SwapAssetFacet/precision-loss`.

---

## General Onboarding Process

1. **Verify protocol compatibility** with PAU requirements
2. **Configure rate limit keys** via governance
3. **Set safety parameters** if applicable
4. **Test on fork** before mainnet deployment
5. **Monitor initial operations** closely after deployment

---

## Monitoring Recommendations

| Integration        | Monitor                                               |
| ------------------ | ----------------------------------------------------- |
| **All**            | Rate limit utilization, transaction failures          |
| **Centrifuge**     | Pending async requests, cross-chain transfer status   |
| **CCTP/LayerZero** | Bridge confirmation times, stuck transfers            |
| **Curve**          | Pool price, virtual price                             |
| **ERC-4626**       | Exchange rate changes, share price manipulation       |
| **ERC-7540**       | Pending async deposit/redeem requests                 |
| **Ethena**         | Pending mint/burn operations, delegated signer status |
| **Maple**          | Pending redemption requests                           |
| **OTC**            | Outstanding swap amounts, recharge progress           |
| **SwapAsset**      | Rate limit utilization on both PAUs, asset pegs       |
| **UniswapV3**      | Pool price, position value                            |
| **UniswapV4**      | Pool price, position value                            |
| **weETH**          | Pending withdrawal NFTs, finalization delays          |
| **wstETH**         | Pending withdrawal requests, finalization delays      |
