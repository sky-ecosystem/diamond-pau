// FacetRemover.spec
//
// FacetRemoverFacet: the one facet that is not confined to its own storage. It has no namespace
// and removes integrations from the Controller's namespace (integration set, configs and dispatch
// table), for holders of a role of its own. Three generic facet rules therefore do not hold for it
// and are replaced here by rules stating what does hold:
//
//   - roleGated: the facet is gated by FACET_REMOVER_ROLE, neither by DEFAULT_ADMIN_ROLE nor by
//     ALLOCATOR_ROLE (facetRemoverGated).
//   - allocatorRequiresRateLimit: the facet consumes no rate limit, because it makes no state
//     changing external call at all (noExternalCalls).
//   - sharedStorageUntouched: the facet writes the Controller's namespace, and only that one
//     (onlyControllerNamespaceWritten).
//
// A fourth generic rule, externalCallsOnlyToProxyAndRateLimits, holds but cannot be compiled for
// this facet: it reads the proxy and rate limits addresses from storage, which the facet's code
// never touches, and the prover only compiles direct access to storage the contract uses. It is
// implied by noExternalCalls, which counts the same calls and proves there are none.
//
// Controller.spec models the fallback's delegatecall as leaving the Controller's storage
// unchanged, which this facet does not satisfy. The rules below close that gap: removeIntegrations
// is proven to preserve every Controller invariant on the integration storage, and to have the
// effect of Controller.removeIntegrations except on the integrations served by this facet, which
// it cannot remove.

import "FacetBase.spec";

// --- Methods block ---

methods {
    // FacetRemoverFacet constant and immutable getters
    function FACET_REMOVER_ROLE() external returns (bytes32) envfree;
    function self()               external returns (address) envfree;
}

// --- Generic rules ---

use rule adminIsConfigurationOnly;
use rule rateLimitCallsAreFacetCalls;
use rule noForbiddenCalls;
use rule noProxyDelegateCalls;
use rule reentrancyGuarded;

// --- Definitions ---

definition isFacetRemover(address account) returns bool = hasRoleGhost(accessControlsSlot(), FACET_REMOVER_ROLE(), account);

// --- Storage accessors (same as Controller.spec) ---

// sky.pau.storage.Controller: integrationIds._inner._values / ._positions
definition integrationCount()         returns uint256 = currentContract.ext_sky_pau_storage_Controller.integrationIds._inner._values.length;
definition integrationAt(uint256 i)   returns bytes32 = currentContract.ext_sky_pau_storage_Controller.integrationIds._inner._values[i];
definition integrationPos(bytes32 id) returns uint256 = currentContract.ext_sky_pau_storage_Controller.integrationIds._inner._positions[id];

// sky.pau.storage.Controller: configs[id].facet / .wires
definition configFacet(bytes32 id)                     returns address = currentContract.ext_sky_pau_storage_Controller.configs[id].facet;
definition wireCount(bytes32 id)                       returns uint256 = currentContract.ext_sky_pau_storage_Controller.configs[id].wires.length;
definition wireCallSelector(bytes32 id, uint256 i)     returns bytes4  = currentContract.ext_sky_pau_storage_Controller.configs[id].wires[i].callSelector;
definition wireDelegateSelector(bytes32 id, uint256 i) returns bytes4  = currentContract.ext_sky_pau_storage_Controller.configs[id].wires[i].delegateSelector;

// sky.pau.storage.Controller: dispatches[sel].facet / .delegateSelector
definition dispatchFacet(bytes4 sel)            returns address = currentContract.ext_sky_pau_storage_Controller.dispatches[sel].facet;
definition dispatchDelegateSelector(bytes4 sel) returns bytes4  = currentContract.ext_sky_pau_storage_Controller.dispatches[sel].delegateSelector;

// --- Quantified helpers (same as Controller.spec) ---

// True if `sel` is the call selector of one of the wires currently stored for `id`
definition storedWireIn(bytes32 id, bytes4 sel) returns bool =
    exists uint256 j. j < wireCount(id) && wireCallSelector(id, j) == sel;

// True if `id` is one of `ids`
definition idIn(bytes32[] ids, bytes32 id) returns bool =
    exists uint256 k. k < ids.length && ids[k] == id;

// True if `sel` is a stored wire of one of `ids`
definition batchStoredWireIn(bytes32[] ids, bytes4 sel) returns bool =
    exists uint256 k. k < ids.length && storedWireIn(ids[k], sel);

// Inductive hypothesis: the set invariants quantified over all their arguments
definition allSetConsistent() returns bool =
    (forall uint256 i. i < integrationCount() => integrationPos(integrationAt(i)) == i + 1) &&
    (forall bytes32 id. forall uint256 p.
        integrationPos(id) == p + 1 => p < integrationCount() && integrationAt(p) == id);

// --- Controller invariants (the bodies of the invariants of the same name in Controller.spec) ---

// integrationIds set: values[i] has position i + 1
definition integrationAtIsMember(uint256 i) returns bool =
    i < integrationCount() => integrationPos(integrationAt(i)) == i + 1;

// integrationIds set: a member with position p + 1 is stored at values[p]
definition integrationPosIndexed(bytes32 id, uint256 p) returns bool =
    integrationPos(id) == p + 1 => p < integrationCount() && integrationAt(p) == id;

// An integration is registered iff it has a facet iff it has wires
definition integrationConfigConsistency(bytes32 id) returns bool =
    (integrationPos(id) != 0 <=> configFacet(id) != 0) &&
    (configFacet(id) != 0 <=> wireCount(id) != 0);

// Every stored wire is reflected in the dispatch table with the integration's facet
definition wireDispatchConsistency(bytes32 id, uint256 i) returns bool =
    i < wireCount(id) =>
        dispatchFacet(wireCallSelector(id, i))            == configFacet(id) &&
        dispatchDelegateSelector(wireCallSelector(id, i)) == wireDelegateSelector(id, i);

// No call selector is wired twice, neither across integrations nor within one
definition wireSelectorUniqueness(bytes32 id1, uint256 i, bytes32 id2, uint256 j) returns bool =
    (i < wireCount(id1) && j < wireCount(id2) && (id1 != id2 || i != j)) =>
        wireCallSelector(id1, i) != wireCallSelector(id2, j);

// --- Invariants ---

// The immutable `self` is the facet's own address. It is what the facet compares config facets
// against while it runs as a delegatecall, where address(this) is the Controller.
invariant selfIsFacetAddress()
    self() == currentContract;

// --- Access control ---

// Replaces roleGated. Every non-view function requires FACET_REMOVER_ROLE: holding
// DEFAULT_ADMIN_ROLE or ALLOCATOR_ROLE is neither needed nor enough.
rule facetRemoverGated(method f) filtered { f -> !f.isView } {
    env e;
    calldataarg args;

    require !isFacetRemover(e.msg.sender);

    f@withrevert(e, args);

    assert lastReverted;
}

// The role of the facet is a role of its own
rule roles_distinct() {
    assert FACET_REMOVER_ROLE() != DEFAULT_ADMIN_ROLE();
    assert FACET_REMOVER_ROLE() != ALLOCATOR_ROLE();
}

// --- External interactions ---

// Replaces allocatorRequiresRateLimit and externalCallsOnlyToProxyAndRateLimits. The facet makes
// no state changing external call, in any function and for any caller: it reaches neither the
// proxy nor the rate limits nor any other contract, so it moves no value and has no rate limit to
// consume.
rule noExternalCalls(method f) {
    env e;
    calldataarg args;

    require facetCalls == 0;

    f(e, args);

    assert facetCalls == 0;
}

// --- Storage isolation ---

// Replaces sharedStorageUntouched. The facet writes the Controller's namespace and nothing else:
// neither the shared addresses nor any facet's namespace. What it writes there is pinned down by
// the removeIntegrations rules below.
rule onlyControllerNamespaceWritten(method f) filtered { f -> !f.isView } {
    env e;
    calldataarg args;

    clearNamespaceWrites();

    f(e, args);

    assert !written_SharedController;
    assertOnlyOwnFacetNamespaceWritten(OWN_NAMESPACE());
}

// --- Controller invariants preserved ---
//
// The inductive step of each Controller.spec invariant on the integration storage, for this
// facet's removeIntegrations. The hypotheses are those of the preserved blocks of
// Controller.removeIntegrations in Controller.spec. The remaining Controller invariants are
// covered by other rules: the reentrancy guard is released on exit (reentrancyGuarded) and the
// shared addresses are not written (onlyControllerNamespaceWritten).

rule removeIntegrations_preserves_integrationAtIsMember(bytes32[] ids, uint256 i) {
    env e;

    require allSetConsistent();

    removeIntegrations(e, ids);

    assert integrationAtIsMember(i);
}

rule removeIntegrations_preserves_integrationPosIndexed(bytes32[] ids, bytes32 id, uint256 p) {
    env e;

    require allSetConsistent();

    removeIntegrations(e, ids);

    assert integrationPosIndexed(id, p);
}

rule removeIntegrations_preserves_integrationConfigConsistency(bytes32[] ids, bytes32 id) {
    env e;

    require allSetConsistent();
    require integrationConfigConsistency(id);

    removeIntegrations(e, ids);

    assert integrationConfigConsistency(id);
}

// The uniqueness instances are tied to the loop bound of the conf (loop_iter 2), as in
// Controller.spec: a batch has at most two entries and every wire array at most two elements.
rule removeIntegrations_preserves_wireDispatchConsistency(bytes32[] ids, bytes32 id, uint256 i) {
    env e;

    require wireDispatchConsistency(id, i);

    // A removed entry's deletion only clears its own selectors, which differ from those of any
    // id that is kept
    require wireSelectorUniqueness(id, i, ids[0], 0);
    require wireSelectorUniqueness(id, i, ids[0], 1);
    require wireSelectorUniqueness(id, i, ids[1], 0);
    require wireSelectorUniqueness(id, i, ids[1], 1);

    removeIntegrations(e, ids);

    assert wireDispatchConsistency(id, i);
}

rule removeIntegrations_preserves_wireSelectorUniqueness(bytes32[] ids, bytes32 id1, uint256 i, bytes32 id2, uint256 j) {
    env e;

    require wireSelectorUniqueness(id1, i, id2, j);

    removeIntegrations(e, ids);

    assert wireSelectorUniqueness(id1, i, id2, j);
}

// --- Facet remover functions: removeIntegrations ---

// Same effect as Controller.removeIntegrations (Controller.spec, removeIntegrations)
rule removeIntegrations(bytes32[] ids) {
    env e;

    // Swap and pop bookkeeping relies on a well-formed set
    require allSetConsistent();

    uint256 integrationCountBefore = integrationCount();

    // An integration of the batch and one of its stored wires
    uint256 k;
    require k < ids.length;
    bytes32 id = ids[k];
    uint256 j;
    require j < wireCount(id);
    bytes4 oldSel = wireCallSelector(id, j);

    // An integration outside the batch and one of its stored wires (if any)
    bytes32 otherId;
    require !idIn(ids, otherId);
    uint256 otherWireIdx;
    require wireCount(otherId) == 0 || otherWireIdx < wireCount(otherId);

    // A selector that is not a stored wire of any integration of the batch
    bytes4 otherSel;
    require !batchStoredWireIn(ids, otherSel);

    bool    otherIsMemberBefore         = integrationPos(otherId) != 0;
    address otherFacetBefore            = configFacet(otherId);
    uint256 otherWireCountBefore        = wireCount(otherId);
    bytes4  otherCallSelectorBefore     = wireCallSelector(otherId, otherWireIdx);
    bytes4  otherDelegateSelectorBefore = wireDelegateSelector(otherId, otherWireIdx);
    address otherDispatchFacetBefore            = dispatchFacet(otherSel);
    bytes4  otherDispatchDelegateSelectorBefore = dispatchDelegateSelector(otherSel);

    removeIntegrations(e, ids);

    // integrationIds: every id of the batch is removed, the batch had no repeats
    assert integrationPos(id)  == 0;
    assert integrationCount()  == integrationCountBefore - ids.length;
    // configs: the config is cleared
    assert configFacet(id) == 0;
    assert wireCount(id)   == 0;
    // dispatches: old wires are cleared
    assert dispatchFacet(oldSel)            == 0;
    assert dispatchDelegateSelector(oldSel) == to_bytes4(0);
    // Integrations outside the batch keep their membership (positions may move) and config
    assert (integrationPos(otherId) != 0) == otherIsMemberBefore;
    assert configFacet(otherId) == otherFacetBefore;
    assert wireCount(otherId)   == otherWireCountBefore;
    assert otherWireIdx < otherWireCountBefore => wireCallSelector(otherId, otherWireIdx)     == otherCallSelectorBefore;
    assert otherWireIdx < otherWireCountBefore => wireDelegateSelector(otherId, otherWireIdx) == otherDelegateSelectorBefore;
    // Unrelated selectors are untouched
    assert dispatchFacet(otherSel)            == otherDispatchFacetBefore;
    assert dispatchDelegateSelector(otherSel) == otherDispatchDelegateSelectorBefore;
}

// The facet cannot remove itself: an integration served by this facet keeps its membership, its
// config and its dispatches, whatever the batch. So a facet remover keeps the ability to remove
// further integrations for as long as the admin leaves the facet installed.
rule removeIntegrations_keepsOwnIntegrations(bytes32[] ids, bytes32 ownId) {
    env e;

    // Swap and pop bookkeeping relies on a well-formed set
    require allSetConsistent();

    address self_ = self();

    // An integration served by this facet and one of its stored wires (if any)
    require configFacet(ownId) == self_;
    uint256 j;
    require wireCount(ownId) == 0 || j < wireCount(ownId);
    bytes4 ownSel = wireCallSelector(ownId, j);

    // No integration of the batch shares that selector (Controller.spec, wireSelectorUniqueness),
    // for the loop bound of the conf (loop_iter 2)
    require wireSelectorUniqueness(ownId, j, ids[0], 0);
    require wireSelectorUniqueness(ownId, j, ids[0], 1);
    require wireSelectorUniqueness(ownId, j, ids[1], 0);
    require wireSelectorUniqueness(ownId, j, ids[1], 1);

    bool    ownIsMemberBefore                 = integrationPos(ownId) != 0;
    uint256 ownWireCountBefore                = wireCount(ownId);
    bytes4  ownDelegateSelectorBefore         = wireDelegateSelector(ownId, j);
    address ownDispatchFacetBefore            = dispatchFacet(ownSel);
    bytes4  ownDispatchDelegateSelectorBefore = dispatchDelegateSelector(ownSel);

    removeIntegrations(e, ids);

    assert (integrationPos(ownId) != 0) == ownIsMemberBefore;
    assert configFacet(ownId) == self_;
    assert wireCount(ownId)   == ownWireCountBefore;
    assert j < ownWireCountBefore => wireCallSelector(ownId, j)     == ownSel;
    assert j < ownWireCountBefore => wireDelegateSelector(ownId, j) == ownDelegateSelectorBefore;
    assert j < ownWireCountBefore => dispatchFacet(ownSel)            == ownDispatchFacetBefore;
    assert j < ownWireCountBefore => dispatchDelegateSelector(ownSel) == ownDispatchDelegateSelectorBefore;
}

rule removeIntegrations_revert(bytes32[] ids) {
    env e;

    // Excludes the out of bounds swap of a corrupted set (unreachable given integrationPosIndexed)
    require allSetConsistent();

    uint256 statusBefore         = status();
    bool    senderIsFacetRemover = isFacetRemover(e.msg.sender);
    address self_                = self();

    // An id of the batch that is not registered, or that was already removed earlier in the batch
    bool anyNotFound = exists uint256 k. k < ids.length && (
        integrationPos(ids[k]) == 0 ||
        (exists uint256 k2. k2 < k && ids[k2] == ids[k])
    );

    // An id of the batch that is served by this facet
    bool anyOwn = exists uint256 k. k < ids.length && configFacet(ids[k]) == self_;

    removeIntegrations@withrevert(e, ids);

    bool revert1 = e.msg.value > 0;
    bool revert2 = statusBefore == ENTERED();
    bool revert3 = !senderIsFacetRemover;
    bool revert4 = ids.length == 0;
    bool revert5 = anyNotFound;
    bool revert6 = anyOwn;

    assert lastReverted <=> revert1 || revert2 || revert3 || revert4 || revert5 || revert6;
}
