# Rate Limits

This document describes the rate limiting system used in PAU.

## Overview

The `RateLimits` contract enforces rate limits on the Controller. Rate limits are keyed by individual `bytes32` hashes derived from a `bytes32` identifier unique to the integration and function, and optionally some data unique to the recipient, assets, pool, etc to apply the rate limit to. This design allows flexibility in future function signatures while maintaining the same high-level functionality.

Depending on deployment topology, one `RateLimits` contract can be used by a single `Controller` or shared by multiple controllers that direct the same `ALMProxy`.

### Whitelisting via Rate Limit Keys

Rate limit keys are constructed by hashing together a **function identifier** and an **address or ID** (e.g., pool address, vault address, token address). This mechanism serves as an implicit **whitelist/onboarding system**:

- **Examples:**
    - Depositing liquidity to a specific Uniswap V4 pool requires the rate limit keys `keccak256(abi.encode(LIMIT_UNISWAP_V4_DEPOSIT, poolId))` and `keccak256(abi.encode(LIMIT_UNISWAP_V4_DEPOSIT, token, poolId))` to be set
    - Withdrawing an aToken from Aave requires the rate limit key `keccak256(abi.encode(LIMIT_AAVE_WITHDRAW, pool, aToken))` to be set
    - Swapping USDS for USDT with a counterparty PAU requires the rate limit key `keccak256(abi.encode(LIMIT_SWAP_ASSET_INITIATE, USDS, counterpartyProxy, counterpartyController, USDT))` on the initiating PAU and `keccak256(abi.encode(LIMIT_SWAP_ASSET_COMPLETE, USDT, initiatingProxy, USDS))` on the counterparty PAU to be set
- **Security benefit:** Prevents allocators from interacting with arbitrary/malicious contracts - only governance-approved integrations have valid rate limit keys
- **Operational benefit:** New integrations can be onboarded with lower rate limits to ease into use, and then increased to manage ongoing risk/exposure, and providing a clear audit trail

See `RateLimitHelpers.sol` for the key generation utilities (e.g., `makeAddressKey`).

## Rate Limit Data Structure

Rate limits are stored in a mapping with the `keccak256` hash as the key and a struct containing:

| Field         | Description                                         |
| ------------- | --------------------------------------------------- |
| `maxAmount`   | Maximum allowed amount at any time                  |
| `slope`       | Rate at which the limit increases [tokens / second] |
| `lastAmount`  | Amount left available at the last update            |
| `lastUpdated` | Timestamp when the rate limit was last updated      |

## Rate Limit Calculation

The current rate limit is calculated as:

```
currentRateLimit = min(slope * (block.timestamp - lastUpdated) + lastAmount, maxAmount)
```

This is a **linear rate limit** that increases over time with a maximum limit.

### Update Mechanism

Rate limit values can be:

- **Set by an admin** - Direct configuration
- **Updated by the `CONTROLLER` role** - Automatic adjustment based on operations

For example, after minting USDS:

- `lastAmount` is decremented by the minted amount
- `lastUpdated` is set to `block.timestamp`

Note that setting the rate limit data creates a boundary where the remaining rate limit can be consumed right before it is set, after which it will be reset, which is similar to the ERC20 approval race condition.

### Events

`RateLimits` emits the following events (declared in `IRateLimits`):

| Event                        | Emitted When                                                                               |
| ---------------------------- | ------------------------------------------------------------------------------------------ |
| `RateLimitDataSet`           | Admin sets the rate limit data for a key (max amount, slope, last amount, last updated).   |
| `RateLimitDecreaseTriggered` | The `CONTROLLER` triggers a decrease for a key after an operation consumes the rate limit. |
| `RateLimitIncreaseTriggered` | The `CONTROLLER` triggers an increase for a key (e.g., on cancellation paths or refunds).  |

---

## Rate Limit Design Decisions

### Precision Approach

**Implementation:** Rate limits are only normalized to 18 decimals in multi-asset scenarios.

| Scenario                    | Behavior                                                                 |
| --------------------------- | ------------------------------------------------------------------------ |
| **Single-asset operations** | Rate limits tracked in native token decimals (e.g., 6 decimals for USDC) |
| **Multi-asset operations**  | Values normalized to 18 decimals for consistent comparison               |

**Rationale:** This approach minimizes unnecessary decimal conversions and potential precision loss in single-asset scenarios while maintaining accuracy when cross-asset comparisons are needed.

### Cancellation Policy

#### Mainnet PSM (With Cancellation)

**Decision:** Rate limits **are** cancelled in the Mainnet PSM integration.

| Operation        | Rate Limit Behavior                                                                       |
| ---------------- | ----------------------------------------------------------------------------------------- |
| `swapUSDSToUSDC` | Decreases `usdsToUSDCSwapRateLimit`                                                       |
| `swapUSDCToUSDS` | **Cancels** (increases) `usdsToUSDCSwapRateLimit` and decreases `usdcToUSDSSwapRateLimit` |

**Rationale:** Swapping USDC back to USDS effectively returns value to the system, so the `usdsToUSDCSwapRateLimit` is restored.

#### PSM3 Integration (No Cancellation, No minShares)

**Decision:** Rate limits are **not** cancelled in the PSM3 integration (PSM3Facet).

| Operation  | Rate Limit Behavior                    |
| ---------- | -------------------------------------- |
| `deposit`  | Decreases rate limit                   |
| `withdraw` | Decreases rate limit (no cancellation) |

**Additional Decision:** `minShares` parameter is not added to PSM3 operations.

**Rationale:**

- The PSM3 integration will be deprecated soon, making additional safety mechanisms a poor investment of development resources
- The PSM3 contract is immutable, limiting the attack surface
- Prices cannot be manipulated in PSM3 due to its design (1:1 swap mechanism)
- Risk window is time-limited due to planned deprecation

#### Maple Integration (No Cancellation)

**Decision:** Maple cancel redemption requests and deposits are **not** rate-limit cancelled.

**Rationale:**

- Maple pools are permissioned environments
- Pool dynamics are slower-moving compared to DEX liquidity
- Lower risk of rapid value extraction

#### Midnight Integration (No Restoration)

**Decision:** No Midnight operation restores (increases) a Midnight rate limit.

| Operation              | Rate Limit Behavior                                                                                   |
| ---------------------- | ----------------------------------------------------------------------------------------------------- |
| `buy`                  | Decreases `LIMIT_MIDNIGHT_BUY` by assets spent                                                        |
| `sell`                 | Decreases `LIMIT_MIDNIGHT_SELL` by assets received                                                    |
| `redeem`               | Decreases `LIMIT_MIDNIGHT_REDEEM` by assets withdrawn                                                 |
| `fundFill`, buying     | Decreases `LIMIT_MIDNIGHT_STRATEGY_BUY`, then `LIMIT_MIDNIGHT_BUY`, by assets paid to the strategy    |
| `fundFill`, not buying | Decreases `LIMIT_MIDNIGHT_STRATEGY_SELL`, then `LIMIT_MIDNIGHT_SELL`, by assets the fill reports      |

**Rationale:**

- Each leg spends only its own key, so exiting a position never reopens room to enter a new one
- Credit is a fixed-term claim, and selling or redeeming it returns assets the buy limit already accounted for; restoring that room would let a single approved budget be recycled repeatedly within one refill period
- Entry room returns only from the buy key's refill slope, which bounds exposure per period however often positions are cycled
- Keys are per-market (`keccak256(abi.encode(LIMIT_MIDNIGHT_BUY, marketId))`), so each market is budgeted separately and a drained market cannot borrow room from another
- Maker fills share the taker keys and additionally spend a per-strategy key for their direction (`keccak256(abi.encode(LIMIT_MIDNIGHT_STRATEGY_BUY, strategy, marketId))`, likewise for sells). The strategy keys are the size limits of a strategy the admin has enabled with `setStrategy`: a non-zero `maxAmount` onboards an enabled strategy for one market and one direction, and zeroing it offboards it. One per-market budget per direction bounds taker and maker flow together, and each strategy is bounded on its own within it
- A maker exit settles in a third party's transaction, so an exit key sized too tightly reverts the taker's fill rather than a call of ours; `cancelOfferGroup` retires the book instead of leaving it failing
- A strategy key at `type(uint256).max` is unlimited by design: it is never debited and still counts as set, so the strategy stays onboarded and only `maxMakeOfferSize` per fill and the market key bound it
- The market buy key is kept finite, the intended configuration: unlimited keys stay technically possible, but unlimited buy keys plus a faulty strategy expose the proxy's whole loan-token balance
- A strategy holding `ALLOCATOR_ROLE` spends the keys of every venue its sourcing touches, the same keys human allocators spend, at a time the taker chooses

#### Swap Asset Integration

**Decision:** Rate limits for the opposite swap direction are cancelled/increased in the swap asset integration (`SwapAssetFacet`).

| Operation      | Rate Limit Behavior                                                                                                                                                                                                                                                                                     |
| -------------- | ------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------- |
| `initiateSwap` | Decreases the initiating PAU's `(LIMIT_SWAP_ASSET_INITIATE, assetOut, counterpartyProxy, counterpartyController, assetIn)` key by `amountOut` and tries to increase the initiating PAU's `(LIMIT_SWAP_ASSET_INITIATE, assetIn, counterpartyProxy, counterpartyController, assetOut)` key by `amountIn`. |
| `completeSwap` | Decreases the counterparty PAU's `(LIMIT_SWAP_ASSET_COMPLETE, assetOut, counterpartyProxy, assetIn)` key by `amountOut` and tries to increase the counterparty PAU's `(LIMIT_SWAP_ASSET_COMPLETE, assetIn, counterpartyProxy, assetOut)` key by `amountIn`.                                             |

**Rationale:**

- Each direction is a separate key on each PAU, so each PAU bounds how much of each asset it gives up to a given counterparty
- Each key is tracked in the native decimals of the asset that PAU sends (e.g., 18 decimals for USDS, 6 decimals for USDT)

## Gate-Check Pattern

Some operations verify a rate limit is configured (`maxAmount > 0`) without decreasing it. This serves as an implicit whitelist: if the rate limit key was never set by governance, the operation reverts. Examples:

- `WSTETHFacet.claimWithdrawal`: checks `LIMIT_WSTETH_CLAIM_WITHDRAW.maxAmount > 0`
- `WEETHFacet.claimWithdrawal`: checks `makeAddressKey(LIMIT_WEETH_CLAIM_WITHDRAW, weethModule).maxAmount > 0`

The claim path is gated by a dedicated claim-side key. Configuring only `LIMIT_WSTETH_REQUEST_WITHDRAW` / `LIMIT_WEETH_REQUEST_WITHDRAW` is not sufficient. The `requestWithdraw` will succeed and queue shares with Lido/EtherFi, but `claimWithdrawal` will later revert with `WSTETHFacet/invalid-action` or `WEETHFacet/invalid-action` until the claim key is added.

### Try-Increase (Not Gate-Check)

`AaveFacet.withdraw`, `AaveV4Facet.withdraw`, `ERC4626Facet.withdraw`, `ERC4626Facet.redeem`, `PSMFacet.swapUSDCToUSDS`, and `USDSFacet.burn` use `_tryIncreaseRateLimit` on the deposit key, which silently no-ops when the deposit key's `maxAmount == 0`. These withdraw paths are gated only by their respective withdraw key (via `_decreaseRateLimit`, which reverts when unset). The deposit key is opportunistically restored when configured and is not a precondition for withdrawal. Setting the deposit key's `maxAmount` to zero does not pause the corresponding withdraw path.

---

## Rate Limit Configuration Guidelines

Rate limits must take into account:

1. **Risk tolerance** for a given protocol
2. **Griefing attacks** (e.g., repetitive transactions with high slippage by malicious allocator)
