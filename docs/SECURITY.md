# Security

This document describes protocol-specific security considerations for PAU.

## Trust Assumptions

### Role Trust Levels

| Role                 | Trust Level               | Description                                                                                                                                                                                    |
| -------------------- | ------------------------- | ---------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------- |
| `DEFAULT_ADMIN_ROLE` | **Fully trusted**         | Run by governance                                                                                                                                                                              |
| `ALLOCATOR_ROLE`     | **Assumed compromisable** | Logic must prevent unauthorized value movement. This should be a major consideration during auditing engagements.                                                                              |
| Allocator role admin | Trusted                   | The role (or module holding the role) that governance sets as the admin of `ALLOCATOR_ROLE`. Can grant and revoke `ALLOCATOR_ROLE`, including emergency revocation of a compromised allocator. |
| `FACET_REMOVER_ROLE` | Trusted                   | Optional. Only meaningful on a controller that has `FacetRemoverFacet` installed. Can remove integrations from that controller, but cannot add or change any.                                  |

### Allocator Compromise Mitigations

When assuming a compromised `ALLOCATOR`:

1. **Value movement restrictions:** Smart contract logic must prevent movement of value outside the PAU system of contracts
    - Exception: Asynchronous integrations (e.g., BUIDL) where `transferAsset` sends funds to whitelisted addresses, with LP tokens minted asynchronously, or OTC trades.

2. **Loss limitations:** Any action must be limited to "reasonable" slippage/losses/opportunity cost by rate limits

3. **Emergency response:** The allocator role admin must be able to stop harmful actions within max rate limits by revoking `ALLOCATOR_ROLE` from the compromised account

4. **DOS attacks:** A compromised allocator can perform DOS attacks. Recovery procedures are outlined in `Attacks.t.sol` test files.

For comprehensive threat modeling, attack vectors, and trust assumptions, see [Threat Model](./THREAT_MODEL.md).

---

## Protocol-Specific Considerations

### Ethena Integration

**Trust Assumption:** Ethena is a trusted counterparty in this system.

**Scenario:** An operation initiated by an allocator can continue after the allocator is revoked.

**Implication:** If the allocator role admin revokes `ALLOCATOR_ROLE` from an allocator while an Ethena mint/burn operation is pending, that operation will still complete.

**Rationale:**

- Ethena operations are asynchronous by design
- The delegated signer role provides sufficient safeguards (trusted to not honor requests with >50bps slippage)
- Ethena's API [Order Validity Checks](https://docs.ethena.fi/solution-design/minting-usde/order-validity-checks) provide protection against malicious delegated signers
- Worst-case loss is bounded by slippage limits and rate limits on the operation

**Security Note:** The delegated signer role can technically be set by a compromised allocator. Ethena's off-chain validation is trusted to prevent abuse in this scenario.

### EtherFi/weETH Integration

**Trust Assumption:** EtherFi is trusted to eventually process withdrawal requests.

**Risk:** Withdrawal requests can be invalidated by EtherFi admin without returning funds, but can also be revalidated.

**Architecture Note:** The weETH integration requires a dedicated `WEETHModule` contract to handle withdrawal NFTs and ETH conversion. See [weETH Integration](./WEETH_INTEGRATION.md) for details.

### OTC Desk Integration

**Trust Assumption:** All whitelisted exchanges/OTC desks will complete trades (no counterparty risk beyond slippage).

**Maximum Loss:** Bounded by single outstanding OTC swap amount per exchange.

See [Liquidity Operations](./LIQUIDITY_OPERATIONS.md) for OTC mechanics.

### Centrifuge Integration

**Architecture Note:** Each Centrifuge cancel and claim-cancel path is gated by its own dedicated rate-limit key, each presence-checked via `_requireRateLimitExists`. Every key must be configured by governance before the corresponding path can be used.

**Security Node:** If a cancel key is set but its matching claim-cancel key is not, `cancel*Request` will succeed and `claimCancel*Request` will then revert. Because Centrifuge requests use `REQUEST_ID = 0`, no new deposit or redeem request can be submitted while a cancellation is pending, so the integration stays stuck until governance configures the missing claim-cancel key.

### Swap Asset Integration

**Trust Assumption:** Counterparties are whitelisted by governance per asset pair and counterparty tuple (i.e. `proxy` and `controller`) and direction via rate limit keys. Since the controller directly trusts the ERC20 tokens to `transferFrom` and `transfer`, there is no additional security to be gained from pre and post balance checks in the `completeSwap` function. Conversely, initiating a swap is trusting the counterparty controller with the ERC20 operations, so `initiateSwap` uses pre and post balance checks to mitigate the risk of a malicious counterparty controller. The counterparty is treated as any other integration/protocol that is called into (i.e. pool, router, vault, etc), so consideration should be used when whitelisting a counterparty with a controller with mutable logic, and rate limit keys should be zeroed if and when counterparty logic is adversely mutated.

**Architecture Note:** `completeSwap` has no role check. It is permissioned through the rate limit key, as `msg.sender` must be a counterparty `proxy` with a configured `(LIMIT_SWAP_ASSET_COMPLETE, assetOut, counterpartyProxy, assetIn)` key.

**Security Note:** `initiateSwap` calls the allocator-supplied `counterpartyController`. If the counterparty is another PAU, it should have a configured rate limit key, and `counterpartyController` must hold the `CONTROLLER` role on that `proxy`, so the initiating `proxy` only calls a controller of a whitelisted counterparty. The initiating `Controller` also requires that exactly `amountOut` was sent and exactly the converted amount was received, so a malicious counterparty controller cannot extract value. Swaps are 1:1 with no oracle, so loss is bounded to depeg risk (see [Threat Model](./THREAT_MODEL.md#core-assumption-11-asset-parity)).

---

## Governance and Emergency Controls

### ETH Recovery Mechanism

**Guarantee:** Any ETH left in the `ALMProxy` can always be removed.

| Method                              | Access       | Description                                                              |
| ----------------------------------- | ------------ | ------------------------------------------------------------------------ |
| `ALMProxy.doCallWithValue`          | `CONTROLLER` | Allows arbitrary calls with ETH value attached from `ALMProxy`.          |
| `ALMProxyFreezable.doCallWithValue` | `ALLOCATOR`  | Allows arbitrary calls with ETH value attached from `ALMProxyFreezable`. |
| `WrapProxyETHFacet.wrapAll`         | `ALLOCATOR`  | Wraps all ETH in `ALMProxy` to WETH.                                     |

**Use Cases:**

- Recover accidentally sent ETH
- Withdraw ETH received from protocol operations
- Convert ETH to WETH for standard token handling
- Emergency fund extraction

**Security:**

- `ALMProxy.doCallWithValue` is gated by the `CONTROLLER` role, which is held only by the `Controller` contract. A compromised allocator can therefore only reach this function indirectly through facets wired into the `Controller`, where rate limits and per-facet logic apply.
- `ALMProxyFreezable.doCallWithValue` is gated by the `RELAYER` role directly and is callable by a compromised relayer. `ALMProxyFreezable` is not intended to hold funds, and the `FREEZER` role can revoke a compromised relayer via `removeRelayer` to halt further calls.
- Facet functionality gated by the `ALLOCATOR_ROLE` is protected by rate limits and other safeguards.
- `wrapAll` is accessible to allocators but only converts ETH to WETH within the `ALMProxy`, keeping funds in the system.

### Facet Remover Integration Removal

**Guarantee:** On a controller that has `FacetRemoverFacet` installed, an account holding `FACET_REMOVER_ROLE` on that controller's `AccessControls` can remove any other integration without a governance action.

| Method                                 | Access               | Description                                                  |
| -------------------------------------- | -------------------- | ------------------------------------------------------------ |
| `Controller.removeIntegrations`        | `DEFAULT_ADMIN_ROLE` | Removes any integration, including the facet remover itself. |
| `FacetRemoverFacet.removeIntegrations` | `FACET_REMOVER_ROLE` | Removes any integration except the ones served by itself.    |

**Use Cases:**

- Disable a facet in which a vulnerability was found, faster than a governance action allows
- Disable a facet whose external protocol is compromised or misbehaving

**Caveat:** Removal is not an appropriate response for every facet or every incident. It removes all functions of an integration at once and only stops calls that go through the Controller, so whether it helps must be assessed per facet and per scenario:

- A facet that is also the exit path from its external protocol loses that exit with it, so removing it can leave the position stuck in the protocol that prompted the removal.
- Anything a facet has already set up outside the Controller stays in place. For example, a delegated signer set through `EthenaFacet` can still act on Ethena after the facet is removed, and `removeDelegatedSigner`, the function that revokes it, is removed with the facet.

**Security:**

- The facet is opt-in per controller: it has no effect until the admin syncs it with `updateIntegrations` and grants `FACET_REMOVER_ROLE`.
- The role holder can only remove. Integrations are added and updated exclusively by `DEFAULT_ADMIN_ROLE` through `Controller.updateIntegrations`, so a compromised role holder can halt operations (including withdrawals from external protocols) but cannot move funds or wire new logic. The admin restores removed integrations by syncing them again. Until then positions in external protocols cannot be exited, so the halt can turn into a loss if one of those protocols deteriorates in the meantime.
- Removing an integration also removes its admin functions, so a Prime spell that calls one of them (for example `aave_setMaxSlippage` or `usds_setVault`) reverts until the integration is installed again.
- The facet refuses to remove an integration served by itself, so the role holder cannot uninstall it.
- Unlike every other facet, `FacetRemoverFacet` writes to the Controller's own storage domain (`sky.pau.storage.Controller`). Its copy of the storage layout and of the removal logic must stay identical to the Controller's.
- Removing an integration does not touch rate limits, facet storage or positions held by the `ALMProxy`.

---

## Audit Considerations

### Gas Fee Losses

**Stated Assumption:** Gas fee losses are ignored for security audit purposes.

**Rationale:**

- Gas fees are operational costs, not security vulnerabilities
- Gas fee griefing by a compromised allocator is bounded by block production and MEV considerations
- Economic impact is minimal compared to rate-limited capital protection

**Implication:** Audits should focus on capital preservation and rate limit effectiveness.

---

## Operational Requirements

For detailed operational requirements including seeding, configuration, and onboarding checklists, see [Operational Requirements](./OPERATIONAL_REQUIREMENTS.md).

### Beacon Governance Surface

The Beacon manages all integration configurations (facet addresses and selector wiring) for every Controller that references it. Only the `DEFAULT_ADMIN_ROLE` on the Beacon can call `setIntegration` or `removeIntegration`. This is a critical security boundary: if a malicious integration were configured, the facet would gain arbitrary access to Controller storage and ALMProxy funds via `delegatecall`. The Beacon validates that facet addresses are non-zero and have deployed code, and protects hardcoded selectors from being overwritten. Auditors should verify that no path exists to bypass these validations, and that the admin-only gate on integration management cannot be circumvented.

---

## Audits

Audit reports are available in the [`audits/`](../audits/) directory. The system has been audited by:

- Cantina
- ChainSecurity
- Certora
- Unvariant

Each version release includes corresponding audit reports from these security firms.
