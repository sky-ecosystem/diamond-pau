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
- **`swap`:** Requires the per-pool `swapMaxSlippage` to be configured (cannot be zero), and does not use `maxSlippage`. Requires a nonzero caller-supplied `minAmountOut` and uses a TWAP-derived `sqrtPriceLimitX96` bounded by the per-pool `swapMaxTickDelta` as the on-chain price boundary. After execution, the output must be at least the input actually spent, converted 1:1 to the output token's decimals and scaled by `swapMaxSlippage`, or the swap reverts with `UniswapV3Facet/amount-out-below-bound`. This relies on the 1:1 equal-value assumption between the pool's tokens; in a depeg, buying the depegged token can still lose up to the size of the depeg.

### Requirements

- Onboarded pools should be limited to those with 1:1 stablecoin pairs.
- Tick bounds and TWAP seconds must be configured before operations, `maxSlippage` before adding or removing liquidity, and `swapMaxSlippage` before swaps
- The ALMProxy must own the NFT position for increase/decrease operations
- Uses the pool's built-in TWAP oracle for price validation on swaps and liquidity additions, unlike V4 which does not rely on TWAP

See [UNIV3_UNIV4_COMPARISON.md](./UNIV3_UNIV4_COMPARISON.md) for a detailed comparison with Uniswap V4.

---

## Uniswap V4 Integration

### Supported Operations

- **Swaps:** Exchange between USD-pegged tokens and/or ERC4626 vault shares over USD-pegged assets via Uniswap V4 pools (exact input)
- **Mint Positions:** Create liquidity positions (if applicable)
- **Increase Positions:** Deposit additional liquidity into an existing position
- **Decrease Positions:** Withdraw some or all the liquidity of an existing position

### Rate Limiting

Uniswap V4 operations use several rate limit keys per pool:

- **Aggregate deposit rate limit:** Controls the USD value (1e18 precision, see [Token Valuation](#token-valuation)) deposited into the pool
- **Asset deposit rate limits:** Controls the amount of a specific token (in its native decimals) deposited into the pool
- **Asset swap rate limits:** Controls the amount of a specific token (in its native decimals) that can be swapped in via `swap`. Decreased by the nominal `amountIn` before the swap, not by the amount actually taken
- **Aggregate withdraw rate limit:** Controls the USD value (1e18 precision) withdrawn from the pool, including collected fees
- **Asset withdraw rate limits:** Controls the amount of a specific token (in its native decimals) withdrawn from the pool, including collected fees

Fees accrued by a position are collected to the `ALMProxy` at the start of `increasePosition`, before the balances used for the deposit rate limits are read. They are therefore not netted against the increase, which always consumes the deposit rate limits in full, and fees collected this way do not consume the withdraw rate limits.

### Slippage Protection

Uniswap V4 operations use different slippage models depending on the operation:

- **`swap`:** Requires the per-pool `swapMaxSlippage` to be configured (cannot be zero), and does not use `maxSlippage`. Validates that the USD value of the caller-supplied `amountOutMin` is no less than the USD value of `amountIn` scaled by `swapMaxSlippage` (see [Token Valuation](#token-valuation)), or the swap reverts with `UniswapV4Facet/amountOutMin-too-low`. After execution, the amount received must be at least `amountOutMin`, or the swap reverts with `UniswapV4Facet/amountOutMin-not-met`. This relies on the 1:1 equal-value assumption between the pool's tokens (or their underlying assets); in a depeg, buying the depegged token can still lose up to the size of the depeg.
- **`mintPosition`, `increasePosition`:** Require the per-pool `maxSlippage` to be configured (cannot be zero). The current price of the pool (`sqrtPriceX96`, read from the pool manager) is converted into USD terms the same way as the tick limits (see [Tick Limits](#tick-limits)), and is required to be within `[maxSlippage, 1e36 / maxSlippage]` (e.g. `0.99e18` to `~1.0101e18` for a max slippage of `0.99e18`). The lower bound is checked against the price rounded down and the upper bound against the price rounded up. This bounds the value that can be lost by adding liquidity to a pool whose price was pushed away from the peg (e.g. a sandwich), which caller-supplied `amount0Max` / `amount1Max` and the per-pool tick limits (`tickLowerMinUsdPrice`, `tickUpperMaxUsdPrice`, `maxTickSpacing`) do not protect against on their own.
- **`decreasePosition`:** Does not check `maxSlippage` or the pool price, so that withdrawals are never blocked by the state of the pool. It relies on caller-supplied `amount0Min` / `amount1Min` as boundaries enforced by the position manager. Valued at the peg, a position is worth the least when the pool price is at the peg, so removing liquidity while the pool price is pushed away does not lose value in USD terms; the min amounts protect the composition of what is received.

### Token Valuation

Every token of a pool must be configured via `setTokenConfig` before it can be used to mint, increase, swap or decrease, so that no token is ever implicitly valued at par:

- **`PEGGED`:** USD-pegged token (e.g. USDC, USDT, USDS), where one whole token is valued at 1 USD. Configuring a token that implements `convertToAssets` (i.e. a vault) as `PEGGED` reverts, but this can not detect yield-bearing tokens that do not expose their exchange rate that way (e.g. bridged vault shares), which must never be configured as `PEGGED`.
- **`VAULT`:** ERC4626 vault with a USD-pegged underlying asset (e.g. sUSDS, skyUSDT), where one whole share is valued at its exchange rate (`convertToAssets`), with the asset valued at par.
- **`NONE`:** Not configured (default). Minting, increasing, decreasing and swapping revert.

USD values are used for the aggregate deposit and withdraw rate limits, the swap `swapMaxSlippage` check, the tick limits and the pool price check of `mintPosition` and `increasePosition`. They are derived from the USD price of one whole token (`unit`), with 1e18 precision.

For `VAULT` tokens, the current USD price is recorded as a reference when the token is configured, and the USD price is then required to be within:

```
[refUsdPrice, refUsdPrice * (1 + maxGrowthPerYear * elapsed / 365 days)]
```

where `elapsed` is the time since the reference was recorded. Every mint, increase or swap moves the reference up to the current USD price, so the allowed range stays narrow (bounded by the time since the token was last used), while the cumulative growth is bounded no matter how often the reference is moved. As the growth allowance applies on top of the moved reference, it compounds, so the cumulative growth is bounded by `exp(maxGrowthPerYear)` per year rather than `1 + maxGrowthPerYear` (e.g. ~10.52% instead of 10%, or ~22.14% instead of 20%). The reference never moves down: a USD price below it (e.g. a vault loss) blocks minting, increasing and swapping until the token is reconfigured. The current range can be read with `getUsdPriceLimits`.

Decreasing positions also requires both tokens to be configured, but is not blocked by the USD price of a vault: for the aggregate withdraw rate limit, vault USD prices are clamped to the allowed range (or valued at the reference if `convertToAssets` reverts).

### Tick Limits

Tick limits are configured per pool via `setTickLimits(poolId, tickLowerMinUsdPrice, tickUpperMaxUsdPrice, maxTickSpacing)`:

- **`tickLowerMinUsdPrice` / `tickUpperMaxUsdPrice`:** Min USD price at the lower tick and max USD price at the upper tick of a position (1e18 precision), i.e. the USD value of token1 per 1 USD of token0, where `1e18` is the peg (e.g. `0.99e18` and `1.01e18` for 1% around the peg).
- **`maxTickSpacing`:** Max width of a position (`tickUpper - tickLower`) in raw pool ticks.

The raw price at each tick of a position (token1 base units per token0 base unit) is converted into USD terms by the ratio of the USD values of one base unit of each token, using the USD price of one whole token of each side (see [Token Valuation](#token-valuation)):

```
tickUsdPrice = rawPrice * (usdPrice1 / unit1) / (usdPrice0 / unit0)
```

The converted price is rounded down at the lower tick and up at the upper tick, i.e. in the most restrictive direction. This makes the limits independent of token decimals, and they do not need to be updated as vault yield accrues. The ticks of an existing position are fixed in raw terms though, so their USD price drifts with vault yield and eventually leaves the limits, which must be sized with that drift in mind (see [Uniswap V4 Token Configuration](./OPERATIONAL_REQUIREMENTS.md#uniswap-v4-token-configuration)). As the conversion scales all prices of a pool by the same factor, `maxTickSpacing` bounds the width of a position equally in USD terms.

Passing all zeros clears the limits, which disables `mintPosition` and `increasePosition`. Position ticks are re-checked against the current limits on every `increasePosition`.

### Requirements

- Onboarded pools should be limited to pairs of USD-pegged tokens and/or ERC4626 vaults over USD-pegged assets.
- Every token of a pool must be configured via `setTokenConfig` for `mintPosition`, `increasePosition`, `decreasePosition` and `swap`
- Tick limits must be configured for `mintPosition` and `increasePosition`
- `maxSlippage` must be configured per pool for `mintPosition` and `increasePosition`, and `swapMaxSlippage` for `swap`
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
