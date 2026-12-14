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

### Uniswap V4 Token Pricing

**Requirement:** Every token of an onboarded Uniswap V4 pool **MUST** have a pricing module set via `setPricingModule` (see [Token Pricing](./LIQUIDITY_OPERATIONS.md#token-pricing)).

| Aspect                     | Details                                                                                                                                                                                                                                                                                                                                                                                       |
| -------------------------- | --------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------- |
| **Upgrades**               | Pricing modules of the tokens of already onboarded pools must be set in the same spell that upgrades the facet, otherwise all operations with those tokens revert                                                                                                                                                                                                                             |
| **Denomination and scale** | Both tokens of a pool **MUST** have modules with the same denomination (not checked) and `scale()` (checked). The `scale` **MUST** be large enough for the price of one base unit to be precise (e.g. `1e36` for pools with 18 decimals tokens)                                                                                                                                               |
| **`StablePricingModule`**  | Only for tokens that are pegged to the denomination. Yield-bearing tokens (including vault shares) **MUST NOT** use it                                                                                                                                                                                                                                                                        |
| **Vault modules**          | Only for ERC4626 vaults whose exchange rate can not be manipulated within a transaction (e.g. sUSDS, SparkVault V2). The underlying asset needs its own pricing module                                                                                                                                                                                                                        |
| **`maxGrowthPerYear`**     | Should be set above the max expected yield of the vault (otherwise `currentPrice()` reverts until the admin re-anchors the module), but as low as possible, as it bounds how far `convertToAssets` can deviate from the last observed rate                                                                                                                                                    |
| **Tick limits**            | The vault price is accepted anywhere within its allowed range, whose width grows with the time since the module was last used (e.g. ~0.03% after one day at 10% per year), which shifts the relative price at the ticks of a position accordingly. The tick limits (`tickLowerMinPrice`, `tickUpperMaxPrice`) should be sized with that slack in mind, or the module should be used regularly |
| **Exchange rate decrease** | A vault rate below the reference blocks minting, increasing and swapping, and requires an investigation and a `resetCheckpoint()` by the module admin. Withdrawals are not blocked                                                                                                                                                                                                            |
| **Module admin**           | The owner of a pricing module can change its parameters and has 1-step ownership transfer, so it **MUST** be a trusted, secured address (e.g. the same governance as the facet admin)                                                                                                                                                                                                         |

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

Only pools with 1:1 assets should be onboarded:

- USDC/USDT ✓
- USDC/DAI ✓
- USDC/USDS ✓
- USDC/ETH ✗ (different underlying)
- USDC/WBTC ✗ (different underlying)

### Onboarding Process

1. Verify pool contains only whitelisted 1:1 stablecoins
2. Verify pool does not have dangerous hooks
3. Configure rate limits for the specific pool
4. Configure pool parameters (e.g. tick limits, TWAP seconds, etc.) for the specific pool
5. Set appropriate slippage parameters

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
