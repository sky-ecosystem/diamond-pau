# Liquidity Operations

This document describes the stablecoin market making, swapping, and liquidity provision functionality in PAU.

## Overview

PAU performs liquidity operations across multiple venues:

| Venue          | Operations                                                 | Use Case                                       |
| -------------- | ---------------------------------------------------------- | ---------------------------------------------- |
| **Curve**      | Add/remove liquidity, swaps                                | Deep stablecoin liquidity pools                |
| **Uniswap V3** | Add/remove liquidity, swaps                                | Stablecoin LP positions and swaps via V3 pools |
| **Uniswap V4** | Swaps, positions                                           | On-chain stablecoin swaps                      |
| **OTC Desks**  | Offchain swaps                                             | High-volume institutional liquidity            |
| **Swap Asset** | 1:1 swaps with compatible counterparties (i.e. other PAUs) | Segregated balance sheets (e.g. SLL, Savings)  |

---

## Curve Integration

### Supported Operations

- **Add Liquidity:** Deposit stablecoins into Curve pools to receive LP tokens
- **Remove Liquidity:** Burn LP tokens to receive underlying stablecoins
- **Swaps:** Exchange between stablecoins in Curve pools

### Rate Limiting

Curve operations use several rate limit keys per pool:

- **Aggregate deposit rate limit:** Controls the value deposited into pools
- **Asset deposit rate limits:** Controls the value deposited into pools for a specific token
- **Asset Swap rate limits:** Controls the implicit swap value when deposits are imbalanced for a specific token
- **Aggregate withdraw rate limit:** Controls the value withdrawn from pools
- **Asset withdraw rate limits:** Controls the value withdrawn from pools for a specific token

Since adding liquidity in Curve handles input asset rebalancing with "virtual swaps" to keep the pool's ratio of assets constant, the asset swap rate limits for each token must also be set in order for the add liquidity operation to succeed, regardless if any assets were actually "swapped" in or out.

### Slippage Protection

All Curve operations require `maxSlippage` to be configured (cannot be zero). The slippage check uses the pool's virtual price to ensure minimum acceptable returns.

### Requirements

- Even though it relies on `stored_rates` for asset normalization, it is designed for 1:1 stablecoin or correlated asset pools of correlated assets (e.g. sUSDS/USDC or wstETH/WETH).

### Seeding Requirement

Curve pools must be seeded with initial liquidity before use. Seeding must be done to an unrecoverable address (e.g, address(1)). This will prevent any unintended behaviours.

---

## Uniswap V3 Integration

### Supported Operations

- **Swaps:** Exchange between assets via Uniswap V3 pools
- **Add Liquidity:** Mint a new position or increase an existing one
- **Remove Liquidity:** Decrease liquidity from an existing position and collect tokens

### Rate Limiting

Uniswap V3 operations use several rate limit keys per pool:

- **Aggregate deposit rate limit:** Controls the value deposited into pools
- **Asset deposit rate limits:** Controls the value deposited into pools for a specific token
- **Asset Swap rate limits:** Controls the swap value (amount spent) for a specific token
- **Aggregate withdraw rate limit:** Controls the value withdrawn from pools
- **Asset withdraw rate limits:** Controls the value withdrawn from pools for a specific token

### Slippage Protection

Uniswap V3 operations use different slippage models depending on the operation:

- **`addLiquidity` (mint and increase) and `removeLiquidity`:** Require the per-pool `maxSlippage` to be configured (cannot be zero). For add-liquidity, caller-supplied `min.amount0` / `min.amount1` are validated against TWAP-derived expected amounts before execution. For remove-liquidity, the same minimums are checked against the amounts actually received after execution.
- **`swap`:** Does not check `maxSlippage`. Requires a nonzero caller-supplied `minAmountOut` and uses a TWAP-derived `sqrtPriceLimitX96` bounded by the per-pool `swapMaxTickDelta` as the on-chain price boundary.

### Requirements

- Onboarded pools should be limited to those with 1:1 stablecoin pairs.
- Tick bounds and TWAP seconds must be configured before operations
- The ALMProxy must own the NFT position for increase/decrease operations
- Uses the pool's built-in TWAP oracle for price validation on swaps and liquidity additions, unlike V4 which does not rely on TWAP

See [UNIV3_UNIV4_COMPARISON.md](./UNIV3_UNIV4_COMPARISON.md) for a detailed comparison with Uniswap V4.

---

## Uniswap V4 Integration

### Supported Operations

- **Swaps:** Exchange between stablecoins via Uniswap V4 pools
- **Mint Positions:** Create liquidity positions (if applicable)
- **Increase Positions:** Deposit adfditional liquidity into an existing position
- **Decrease Positions:** Withdraw some or al the liquidity of an existing position

### Rate Limiting

Uniswap V4 operations use several rate limit keys per pool:

- **Aggregate deposit rate limit:** Controls the value deposited into pools
- **Asset deposit rate limits:** Controls the value deposited into pools for a specific token
- **Asset Swap rate limits:** Controls the implicit swap value when deposits are imbalanced for a specific token
- **Aggregate withdraw rate limit:** Controls the value withdrawn from pools
- **Asset withdraw rate limits:** Controls the value withdrawn from pools for a specific token

### Slippage Protection

Uniswap V4 operations use different slippage models depending on the operation:

- **`swap`:** Requires the per-pool `maxSlippage` to be configured (cannot be zero). Validates that the value of the caller-supplied `amountOutMin` is no less than the value of `amountIn` scaled by `maxSlippage`, where values are derived from the prices of the pricing modules of the two tokens (see [Token Pricing](#token-pricing)).
- **`mintPosition`, `increasePosition`, `decreasePosition`:** Do not check `maxSlippage`. They rely on caller-supplied `amount0Max` / `amount1Max` (mint and increase) or `amount0Min` / `amount1Min` (decrease) as boundaries enforced by the position manager, together with the per-pool tick limits (`tickLowerMinPrice`, `tickUpperMaxPrice`, `maxTickSpacing`) on `mintPosition` and `increasePosition`.

### Token Pricing

The facet has no knowledge of what a token is worth. Every token of a pool must have a pricing module set by the admin via `setPricingModule(token, module)` (and read with `getPricingModule(token)`), and there is no fallback: a token without a module makes `mintPosition`, `increasePosition`, `decreasePosition` and `swap` revert. Passing the zero address as the module unsets the token.

Pricing modules (`IPricingModule`) are separately deployed contracts, each with an admin (`owner`) that has 1-step ownership transfer:

- **`currentPrice()`:** Not a view function, so that the module can validate and checkpoint the price. Called by `mintPosition`, `increasePosition` and `swap`, and reverts if the price is not acceptable.
- **`lastPrice()`:** View function returning the price as of the last checkpoint, which never queries the token. Called by `decreasePosition`, so that withdrawals can not be blocked by a module that can not provide a valid current price.
- **`scale()`:** Precision of the prices.

Prices are for **one base unit** of the token, in a denomination shared by all tokens of a pool, with precision `scale()`. The value of `amount` base units is `amount * price`, which makes token decimals irrelevant to the facet. The facet requires the two modules of a pool to have the same `scale()`, and assumes (but can not check) that they share the same denomination. `scale` must be large enough for the price of a base unit of the most granular token to be precise (e.g. with a `scale` of `1e18`, an 18 decimals token worth 1.05 units is priced at `1`, so `1e36` should be used for pools with 18 decimals tokens).

Values are used for the aggregate deposit and withdraw rate limits (which are therefore in units of `scale()`), and the swap `maxSlippage` check. Prices are also used to convert tick limits (see [Tick Limits](#tick-limits)).

The modules (in `src/facets/uniswap-v4/pricing-modules`) are:

- **`StablePricingModule(owner, scale, tokenDecimals)`:** A fixed price for pegged tokens, where one whole token is worth `1.0` of the denomination (`scale / 10**tokenDecimals` per base unit, so `scale` must be a multiple of `10**tokenDecimals`).
- **`VaultPricingModule(owner, scale, vault, assetPricingModule)`:** Prices the shares of an ERC4626 vault as their exchange rate (`convertToAssets`, sampled at `1e36` shares for precision) times the price of the vault's underlying asset, which comes from another pricing module (e.g. a `StablePricingModule`, or another vault module for nested vaults). Every `currentPrice()` checkpoints the exchange rate, which is what `lastPrice()` uses. It applies no bounds.
- **`BoundedVaultPricingModule(owner, scale, vault, assetPricingModule, maxGrowthPerYear)`:** A `VaultPricingModule` that requires the exchange rate to be within:

```
[lastRate, lastRate * (1 + maxGrowthPerYear * elapsed / 365 days)]
```

where `lastRate` is the reference exchange rate and `elapsed` is the time since it was recorded. Every `currentPrice()` that sees a higher rate moves the reference up to it, so the allowed range stays narrow (bounded by the time since the module was last used), while the cumulative growth is bounded no matter how often the reference is moved. As the growth allowance applies on top of the moved reference, it compounds, so the cumulative growth is bounded by `exp(maxGrowthPerYear)` per year rather than `1 + maxGrowthPerYear` (e.g. ~10.52% instead of 10%, or ~22.14% instead of 20%). The reference never moves down: a lower rate (e.g. a vault loss) blocks `currentPrice()` until the admin calls `resetCheckpoint()`. The bounds apply to the exchange rate only, as the price of the underlying asset is validated by its own module. The current range can be read with `getRateLimits()`, and `maxGrowthPerYear` (which also re-anchors the reference to the current rate) is set with `setMaxGrowthPerYear`.

`currentPrice()` is permissionless, so the bounds are what limit the effect of a manipulated exchange rate being checkpointed.

### Tick Limits

Tick limits are configured per pool via `setTickLimits(poolId, tickLowerMinPrice, tickUpperMaxPrice, maxTickSpacing)`:

- **`tickLowerMinPrice` / `tickUpperMaxPrice`:** Min price at the lower tick and max price at the upper tick of a position (1e18 precision), relative to the fair price of the pool, i.e. the price of token1 per unit of token0 implied by the two pricing modules, where `1e18` is parity (e.g. `0.99e18` and `1.01e18` for 1% around the fair price).
- **`maxTickSpacing`:** Max width of a position (`tickUpper - tickLower`) in raw pool ticks.

The raw price at each tick of a position (token1 base units per token0 base unit) is converted to be relative to the fair price (`price0 / price1`, the prices of one base unit of each token):

```
relativePrice = rawPrice * price1 / price0
```

The converted price is rounded down at the lower tick and up at the upper tick, i.e. in the most restrictive direction. This makes the limits independent of token decimals, and they do not need to be updated as, for example, a vault accrues yield. As the conversion scales all prices of a pool by the same factor, `maxTickSpacing` bounds the width of a position equally in relative terms.

Passing all zeros clears the limits, which disables `mintPosition` and `increasePosition`. Position ticks are re-checked against the current limits on every `increasePosition`.

### Requirements

- Both tokens of a pool must be priced in the same denomination and with the same `scale()`.
- Every token of a pool must have a pricing module set via `setPricingModule` for `mintPosition`, `increasePosition`, `decreasePosition` and `swap`
- Tick limits must be configured for `mintPosition` and `increasePosition`
- `maxSlippage` must be configured per pool for `swap`
- Only hookless pools can be onboarded. Rate limit decreases are calculated from token balance differences before and after pool interactions, and empty `hookData` is passed. Pool hooks (if present) could manipulate token balances during the call to bypass the rate limit decrease.

### Seeding Requirement

Uniswap V4 pools must be seeded with initial liquidity before use. Seeding must be done to an unrecoverable address (e.g, address(1)). This will prevent any unintended behaviours.

---

## OTC Swaps (Offchain Swap Support)

The OTC swap module allows offchain swaps with OTC desks and exchanges while constraining capital outside the system.

### How It Works

1. Funds are sent from the ALM Proxy to the offchain destination
2. The contract prevents sending more funds until the required balance is returned
3. Acts as a gating mechanism: maximum `X` funds outside the system per approved exchange

This provides guarantees that at most `X` can be at risk per whitelisted (rate limited) OTC route, while allowing rapid throughput into high-liquidity offchain markets.

### System Diagram

![Offchain Swap Module](https://github.com/user-attachments/assets/9aed5b7f-0b6e-45e3-8ad8-10bc5016470d)

### OTC Swap Conditions

For an OTC swap to be performed, `isOtcSwapReady(exchange)` must return `true`. This function has two main components:

#### Slippage

`maxSlippages` mapped on `exchange`, used consistently with other parts of the controller. This value calculates a minimum viable amount to be returned from a swap for it to be considered complete.

#### Recharge Rate

The OTC struct contains a `rechargeRate` value expressed in 18 decimals of token per second. This value increases over time after the initial swap is sent.

**Purpose:** Prevents the configuration from bricking swapping functionality if an exchange returns an amount of funds that is materially below the configured `maxSlippage`. The mechanism allows the amount that can be sent as part of an OTC swap to virtually "recharge" over time, to respond to deviations in recent expected claims.

#### Ready Condition

An OTC swap is ready when:

$$claimedAmount + (blockTimestamp - sentTimestamp) \times rechargeRate \ge sentAmount \times maxSlippage$$

### OTC Buffer Configuration

OTC buffers require infinite allowance (`type(uint256).max`) to the ALMProxy. This allows atomic fund pulling during swap completion. `otcClaim` always attempts to transfer the entire buffer balance for a whitelisted (via rate limit) asset; with finite allowances, an attacker can donate a small amount to push balance above allowance, causing claim reverts and blocking OTC readiness when recharge is zero/low. See [Operational Requirements](./OPERATIONAL_REQUIREMENTS.md#otc-buffer-deployment) for deployment checklist.

---

## PSM Integration

There are two PSM integrations with different rate limit behaviors:

### Mainnet PSM (PSMFacet)

**Operations:** USDS ↔ USDC swaps (via DAI conversion)

| Operation        | Rate Limit                   |
| ---------------- | ---------------------------- |
| `swapUSDSToUSDC` | Decreases limit              |
| `swapUSDCToUSDS` | **Cancels** (restores) limit |

**Rationale:** Swapping USDC back to USDS returns value to the system, so rate limit is restored.

### PSM3 (PSM3Facet)

**Operations:** Deposit/withdraw assets to/from L2 PSM

| Operation  | Rate Limit                        |
| ---------- | --------------------------------- |
| `deposit`  | Decreases limit                   |
| `withdraw` | Decreases limit (no cancellation) |

**Design Decision:** No cancellation, no `minShares`.

**Rationale:**

- PSM3 will be deprecated soon
- The contract is immutable, limiting attack surface
- Prices cannot be manipulated due to 1:1 swap design

---

## Swap Asset Integration

The swap asset module (`SwapAssetFacet`) swaps two assets 1:1 with another compatible counterparty (i.e. another PAU) in a single transaction. The counterparty controller must have a `proxy` on which it has the `CONTROLLER` role (queryable via `hasRole`), and a `swapAsset_completeSwap` function.

### How It Works

1. If the initiating counterparty is a PAU:
    1. An allocator on the initiating PAU calls `initiateSwap(counterpartyController, assetOut, assetIn, amountOut)`.
    2. The initiating `Controller` reads the `counterpartyProxy` from `counterpartyController.proxy()`, decreases its rate limit by `amountOut`, tries to increase the rate limit of the opposite direction of the swap by `amountIn` (which is derived from a conversion), and requires that `counterpartyController` holds the `CONTROLLER` role on that `counterpartyProxy`.
    3. The initiating `ALMProxy` is instructed by `Controller` to approve the `counterpartyProxy` for `amountOut` of `assetOut` and calls `swapAsset_completeSwap({ assetOut: assetIn, assetIn: assetOut, amountOut: amountIn})` on the counterparty controller.
2. If the completing counterparty is a PAU:
    1. The completing counterparty `Controller` decreases its rate limit by `amountOut`, tries to increase the rate limit of the opposite direction of the swap by `amountIn` (which is derived from a conversion).
    2. The completing `ALMProxy` is instructed to pull the incoming asset from the initiating `counterpartyProxy` and send the `amountOut` back to the initiating `counterpartyProxy`.
    3. The completing counterparty `Controller` emits `SwapAssetCompleteSwap` with the arguments from its own perspective.
3. If the initiating counterparty is a PAU:
    1. The initiating `Controller` resets the approval to zero and requires that exactly `amountOut` was sent and exactly `amountIn` was received.
    2. The initiating `Controller` emits `SwapAssetInitiateSwap` with the arguments from its own perspective.

### Decimal Conversion

Amounts are converted 1:1 using each token's on-chain `decimals()`. Scaling up is always exact. Scaling down reverts with `SwapAssetFacet/precision-loss` unless the amount is a multiple of `10 ** (decimalsFrom - decimalsTo)`.

| Swap        | Accepted amount sent           |
| ----------- | ------------------------------ |
| USDT → USDS | Any amount                     |
| USDS → USDT | Multiples of `1e12` (USDS wei) |

### Rate Limiting

| Operation      | Rate Limit Key                                                                              | Change                             |
| -------------- | ------------------------------------------------------------------------------------------- | ---------------------------------- |
| `initiateSwap` | `(LIMIT_SWAP_ASSET_INITIATE, assetOut, counterpartyProxy, counterpartyController, assetIn)` | `-amountOut` (`assetOut` decimals) |
| `initiateSwap` | `(LIMIT_SWAP_ASSET_INITIATE, assetIn, counterpartyProxy, counterpartyController, assetOut)` | `+amountIn` (`assetIn` decimals)   |
| `completeSwap` | `(LIMIT_SWAP_ASSET_COMPLETE, assetOut, msg.sender, assetIn)`                                | `-amountOut` (`assetOut` decimals) |
| `completeSwap` | `(LIMIT_SWAP_ASSET_COMPLETE, assetIn, msg.sender, assetOut)`                                | `+amountIn` (`assetIn` decimals)   |

Each operation, direction, and counterparty has its own rate limit key on each PAU, so a swap consumes a rate limit on both PAUs, and optionally can increase the rate limit of the other direction. If a PAU will only ever initiate swaps, it does not need to set any `LIMIT_SWAP_ASSET_COMPLETE` keys, and conversely if a PAU will only ever complete swaps, it does not need to set any `LIMIT_SWAP_ASSET_INITIATE` keys.

`completeSwap` has no role check: it is permissioned through the rate limit key, as `msg.sender` must be a counterparty `ALMProxy` with a configured key.

---

## Operational Requirements

For deployment checklists and configuration requirements, see [Operational Requirements](./OPERATIONAL_REQUIREMENTS.md).
