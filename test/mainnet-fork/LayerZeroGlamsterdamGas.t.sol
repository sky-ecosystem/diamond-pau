// SPDX-License-Identifier: AGPL-3.0-or-later
pragma solidity ^0.8.34;

import {
    OptionsBuilder
} from "../../lib/layerzero-v2/packages/layerzero-v2/evm/oapp/contracts/oapp/libs/OptionsBuilder.sol";

import { Test }    from "../../lib/forge-std/src/Test.sol";
import { Vm }      from "../../lib/forge-std/src/Vm.sol";
import { console } from "../../lib/forge-std/src/console.sol";

import { Arbitrum } from "../../lib/spark-address-registry/src/Arbitrum.sol";
import { Ethereum } from "../../lib/spark-address-registry/src/Ethereum.sol";

/**
 *  Demonstrates that the hard-coded 200k `lzReceive` executor option in `LayerZeroFacet` (plus the
 *  80k enforced by the USDT0 OFTs, 280k total) is sufficient after the Glamsterdam gas repricing
 *  (EIP-8037 / EIP-8038), including the worst case where the recipient holds zero tokens.
 *
 *  Forge cannot execute with Glamsterdam gas rules, so the approach is:
 *    1. Run the real `EndpointV2.lzReceive` against live contracts, each call in its own
 *       transaction (`forge test --isolate`, REQUIRED), so cold/warm access and SSTORE "original
 *       value" semantics match a real executor transaction.
 *    2. Record every storage write and account access made by that call, and price the EXTRA gas
 *       each would cost under EIP-8037/8038 (`glamsterdamExtra`).
 *    3. Re-run the delivery with `gasLimit = 280_000 - glamsterdamExtra` under current rules.
 *       At every point of execution this run has no more gas left than a Glamsterdam run with
 *       280k would have, and gas forwarding (63/64) is monotonic, so success here implies success
 *       under Glamsterdam.
 *
 *  Gas constants are from the EIPs in Last Call as of December 2026:
 *    - SSTORE zero -> nonzero : 22,100 -> 110,020 (2,100 + 10,000 + 64 * 1,530 state gas)
 *    - SSTORE first change    :  5,000 ->  12,100 (STORAGE_WRITE 2,800 -> 10,000)
 *    - Cold account access    :  2,600 ->   3,000
 *    - EXTCODESIZE/EXTCODECOPY: +100
 */

interface IEndpointLike {

    struct Origin {
        uint32  srcEid;
        bytes32 sender;
        uint64  nonce;
    }

    function getReceiveLibrary(address receiver, uint32 srcEid)
        external view returns (address lib, bool isDefault);

    function inboundNonce(address receiver, uint32 srcEid, bytes32 sender)
        external view returns (uint64);

    function inboundPayloadHash(address receiver, uint32 srcEid, bytes32 sender, uint64 nonce)
        external view returns (bytes32);

    function lzReceive(
        Origin  calldata origin,
        address          receiver,
        bytes32          guid,
        bytes   calldata message,
        bytes   calldata extraData
    ) external payable;

    function verify(Origin calldata origin, address receiver, bytes32 payloadHash) external;

}

interface IOFTLike {

    function combineOptions(uint32 eid, uint16 msgType, bytes calldata extraOptions)
        external view returns (bytes memory);

    function enforcedOptions(uint32 eid, uint16 msgType) external view returns (bytes memory);

}

interface IERC20Like {

    function balanceOf(address account) external view returns (uint256);

}

// Mirrors the gas-limited try/catch in LayerZero's `Executor.execute302`.
contract MockExecutor {

    function execute(
        address                       endpoint,
        IEndpointLike.Origin calldata origin,
        address                       receiver,
        bytes32                       guid,
        bytes                calldata message,
        uint256                       gasLimit
    )
        external returns (bool success)
    {
        try IEndpointLike(endpoint).lzReceive{gas: gasLimit}(origin, receiver, guid, message, "") {
            success = true;
        } catch {}
    }

    function ping() external {}

}

abstract contract LayerZeroGlamsterdamGasTestBase is Test {

    using OptionsBuilder for bytes;

    /**********************************************************************************************/
    /*** Constants                                                                              ***/
    /**********************************************************************************************/

    address internal constant ENDPOINT = 0x1a44076050125825900e736c501f859c50fE728c;

    address internal constant MAINNET_USDT_OFT  = 0x6C96dE32CEa08842dcc4058c14d3aaAD7Fa41dee;
    address internal constant ARBITRUM_USDT_OFT = 0x14E4A1B13bf7F943c8ff7C51fb60FA964A298D92;
    address internal constant ARBITRUM_USDT0    = 0xFd086bC7CD5C481DCC9C85ebE478A1C0b69FCbb9;

    uint32 internal constant MAINNET_EID  = 30101;
    uint32 internal constant ARBITRUM_EID = 30110;

    uint256 internal constant FACET_GAS    = 200_000;  // LayerZeroFacet.quoteTransfer
    uint256 internal constant ENFORCED_GAS = 80_000;   // USDT0 OFT enforcedOptions
    uint256 internal constant TOTAL_GAS    = FACET_GAS + ENFORCED_GAS;

    // Extra gas per operation under EIP-8037/8038 relative to current rules.
    uint256 internal constant EXTRA_STORAGE_SET    = 110_020 - 22_100;  // zero -> nonzero
    uint256 internal constant EXTRA_STORAGE_WRITE  = 10_000 - 2_800;    // any other first change
    uint256 internal constant EXTRA_COLD_ACCOUNT   = 3_000 - 2_600;
    uint256 internal constant EXTRA_ACCOUNT_ACCESS = 100;               // Applied to EVERY access (conservative)

    uint256 internal constant AMOUNT = 1_000_000e6;

    /**********************************************************************************************/
    /*** State                                                                                  ***/
    /**********************************************************************************************/

    MockExecutor internal executor;

    mapping(bytes32 => bool) internal slotSeen;
    mapping(address => bool) internal accountSeen;

    /**********************************************************************************************/
    /*** Chain configuration                                                                    ***/
    /**********************************************************************************************/

    function _token()    internal view virtual returns (address);
    function _receiver() internal view virtual returns (address);  // Local OFT
    function _srcEid()   internal view virtual returns (uint32);
    function _sender()   internal view virtual returns (bytes32);  // Remote OFT

    function _recipients() internal view virtual returns (address[] memory);

    // Lowest executor gas limit that delivers under CURRENT rules (exact, found by bisection).
    function _minGasZeroBalance()     internal view virtual returns (uint256);
    function _minGasExistingBalance() internal view virtual returns (uint256);

    // Extra gas the delivery costs under Glamsterdam rules (asserted against the state diff).
    function _extraZeroBalance()     internal view virtual returns (uint256);
    function _extraExistingBalance() internal view virtual returns (uint256);

    function _setUp() internal {
        executor = new MockExecutor();

        // Guard: without `--isolate` every call shares one transaction and gas is understated.
        uint256 gasBefore = gasleft();
        executor.ping();
        require(gasBefore - gasleft() > 21_000, "run with: forge test --isolate");
    }

    /**********************************************************************************************/
    /*** Glamsterdam tests                                                                      ***/
    /**********************************************************************************************/

    // The live recipients hold no tokens, so the next inbound transfer creates a new storage slot.
    function test_liveRecipientsHoldZeroBalance() external view {
        address[] memory recipients = _recipients();

        for (uint256 i; i < recipients.length; ++i) {
            assertEq(IERC20Like(_token()).balanceOf(recipients[i]), 0);
        }
    }

    // Step 1: Deliver with 280k under current rules and price the Glamsterdam delta.

    function test_glamsterdamExtra_zeroBalance() external {
        ( uint256 extra, uint256 newSlots ) = _deliverAndPriceExtra(_recipients()[0]);

        assertEq(newSlots, 1);  // Recipient balance
        assertEq(extra,    _extraZeroBalance());
    }

    function test_glamsterdamExtra_existingBalance() external {
        deal(_token(), _recipients()[0], 1);

        ( uint256 extra, uint256 newSlots ) = _deliverAndPriceExtra(_recipients()[0]);

        assertEq(newSlots, 0);
        assertEq(extra,    _extraExistingBalance());
    }

    // Step 2: Deliver with 280k minus the Glamsterdam delta.

    function test_lzReceive_zeroBalance_succeedsUnderGlamsterdam_almProxy() external {
        _assertDelivers(_recipients()[0], TOTAL_GAS - _extraZeroBalance());
    }

    function test_lzReceive_zeroBalance_succeedsUnderGlamsterdam_almProxyFreezable() external {
        _assertDelivers(_recipients()[1], TOTAL_GAS - _extraZeroBalance());
    }

    function test_lzReceive_existingBalance_succeedsUnderGlamsterdam() external {
        deal(_token(), _recipients()[0], 1);

        _assertDelivers(_recipients()[0], TOTAL_GAS - _extraExistingBalance());
    }

    // Even without the 80k enforced by the OFT, the facet's 200k alone covers the worst case.
    function test_lzReceive_zeroBalance_succeedsUnderGlamsterdam_facetGasOnly() external {
        _assertDelivers(_recipients()[0], FACET_GAS - _extraZeroBalance());
    }

    /**********************************************************************************************/
    /*** Exact gas boundary tests                                                               ***/
    /**********************************************************************************************/

    function test_lzReceive_zeroBalance_gasBoundary() external {
        _assertGasBoundary(_recipients()[0], _minGasZeroBalance());

        assertLt(_minGasZeroBalance() + _extraZeroBalance(), FACET_GAS);

        console.log("zero balance recipient");
        console.log("  min gas limit, current rules:", _minGasZeroBalance());
        console.log("  upper bound, Glamsterdam:    ", _minGasZeroBalance() + _extraZeroBalance());
        console.log("  headroom vs 280k:            ", TOTAL_GAS - _minGasZeroBalance() - _extraZeroBalance());
    }

    function test_lzReceive_existingBalance_gasBoundary() external {
        deal(_token(), _recipients()[0], 1);

        _assertGasBoundary(_recipients()[0], _minGasExistingBalance());

        console.log("existing balance recipient");
        console.log("  min gas limit, current rules:", _minGasExistingBalance());
        console.log("  upper bound, Glamsterdam:    ", _minGasExistingBalance() + _extraExistingBalance());
        console.log("  headroom vs 280k:            ", TOTAL_GAS - _minGasExistingBalance() - _extraExistingBalance());
    }

    /**********************************************************************************************/
    /*** Recovery tests                                                                         ***/
    /**********************************************************************************************/

    // If a delivery ever runs out of gas, nothing is lost: the verified payload stays in the
    // endpoint and ANYONE can re-execute it with a higher gas limit.
    function test_lzReceive_outOfGas_permissionlessRetry() external {
        address recipient = _recipients()[0];

        ( IEndpointLike.Origin memory origin, bytes32 guid, bytes memory message )
            = _verifyMessage(recipient);

        bytes32 payloadHash = keccak256(abi.encodePacked(guid, message));

        assertFalse(
            executor.execute(ENDPOINT, origin, _receiver(), guid, message, _minGasZeroBalance() - 1)
        );

        assertEq(IERC20Like(_token()).balanceOf(recipient), 0);

        assertEq(
            IEndpointLike(ENDPOINT).inboundPayloadHash(_receiver(), _srcEid(), _sender(), origin.nonce),
            payloadHash
        );

        vm.prank(makeAddr("anyone"));
        IEndpointLike(ENDPOINT).lzReceive{gas: 1_000_000}(origin, _receiver(), guid, message, "");

        assertEq(IERC20Like(_token()).balanceOf(recipient), AMOUNT);

        assertEq(
            IEndpointLike(ENDPOINT).inboundPayloadHash(_receiver(), _srcEid(), _sender(), origin.nonce),
            bytes32(0)
        );
    }

    // Alternative recovery: seed the recipient with dust so the balance slot already exists, then
    // re-execute with the SAME gas limit that failed.
    function test_lzReceive_outOfGas_seedDustThenRetryWithSameGas() external {
        address recipient = _recipients()[0];

        uint256 gasLimit = _minGasZeroBalance() - 1;

        ( IEndpointLike.Origin memory origin, bytes32 guid, bytes memory message )
            = _verifyMessage(recipient);

        assertFalse(executor.execute(ENDPOINT, origin, _receiver(), guid, message, gasLimit));

        deal(_token(), recipient, 1);

        assertTrue(executor.execute(ENDPOINT, origin, _receiver(), guid, message, gasLimit));

        assertEq(IERC20Like(_token()).balanceOf(recipient), AMOUNT + 1);
    }

    /**********************************************************************************************/
    /*** Helpers                                                                                ***/
    /**********************************************************************************************/

    // NOTE: Each test performs at most one successful delivery, and state snapshots are not used.
    //       Reverting to a snapshot leaves touched slots warm, understating the next delivery.

    function _assertDelivers(address recipient, uint256 gasLimit) internal {
        ( IEndpointLike.Origin memory origin, bytes32 guid, bytes memory message )
            = _verifyMessage(recipient);

        uint256 startingBalance = IERC20Like(_token()).balanceOf(recipient);

        assertTrue(executor.execute(ENDPOINT, origin, _receiver(), guid, message, gasLimit));

        assertEq(IERC20Like(_token()).balanceOf(recipient), startingBalance + AMOUNT);
    }

    function _assertGasBoundary(address recipient, uint256 minGas) internal {
        ( IEndpointLike.Origin memory origin, bytes32 guid, bytes memory message )
            = _verifyMessage(recipient);

        assertFalse(executor.execute(ENDPOINT, origin, _receiver(), guid, message, minGas - 1));
        assertTrue(executor.execute(ENDPOINT, origin, _receiver(), guid, message, minGas));
    }

    function _deliverAndPriceExtra(address recipient)
        internal returns (uint256 extra, uint256 newSlots)
    {
        ( IEndpointLike.Origin memory origin, bytes32 guid, bytes memory message )
            = _verifyMessage(recipient);

        vm.startStateDiffRecording();

        assertTrue(executor.execute(ENDPOINT, origin, _receiver(), guid, message, TOTAL_GAS));

        ( extra, newSlots ) = _glamsterdamExtra(vm.stopAndReturnStateDiff());
    }

    // Prices every storage write and account access under EIP-8037/8038 minus current cost.
    function _glamsterdamExtra(Vm.AccountAccess[] memory accesses)
        internal returns (uint256 extra, uint256 newSlots)
    {
        for (uint256 i; i < accesses.length; ++i) {
            Vm.AccountAccess memory access = accesses[i];

            extra += EXTRA_ACCOUNT_ACCESS;

            if (!accountSeen[access.account]) {
                accountSeen[access.account] = true;
                extra += EXTRA_COLD_ACCOUNT;
            }

            for (uint256 j; j < access.storageAccesses.length; ++j) {
                Vm.StorageAccess memory sa = access.storageAccesses[j];

                if (!sa.isWrite || sa.previousValue == sa.newValue) continue;

                bytes32 slotKey = keccak256(abi.encode(sa.account, sa.slot));

                // Only the first change to a slot in a transaction pays the write surcharge.
                // With isolation, `previousValue` of that first change is the original value.
                if (slotSeen[slotKey]) continue;

                slotSeen[slotKey] = true;

                if (sa.previousValue == bytes32(0)) {
                    extra += EXTRA_STORAGE_SET;
                    newSlots++;
                } else {
                    extra += EXTRA_STORAGE_WRITE;
                }
            }
        }
    }

    function _verifyMessage(address recipient)
        internal returns (IEndpointLike.Origin memory origin, bytes32 guid, bytes memory message)
    {
        origin = IEndpointLike.Origin({
            srcEid : _srcEid(),
            sender : _sender(),
            nonce  : IEndpointLike(ENDPOINT).inboundNonce(_receiver(), _srcEid(), _sender()) + 1
        });

        guid    = keccak256(abi.encode("guid", origin.nonce));
        message = abi.encodePacked(bytes32(uint256(uint160(recipient))), uint64(AMOUNT));

        ( address receiveLib, ) = IEndpointLike(ENDPOINT).getReceiveLibrary(_receiver(), _srcEid());

        // Committed in its own transaction, as the DVN verification is in production.
        vm.prank(receiveLib);
        IEndpointLike(ENDPOINT).verify(origin, _receiver(), keccak256(abi.encodePacked(guid, message)));
    }

    function _toArray(address a, address b) internal pure returns (address[] memory array) {
        array = new address[](2);

        array[0] = a;
        array[1] = b;
    }

}

// Arbitrum -> Ethereum: the direction affected by Glamsterdam (USDT unlocked from the adapter).
contract LayerZeroGlamsterdamGas_MainnetReceive_Tests is LayerZeroGlamsterdamGasTestBase {

    function setUp() external {
        vm.createSelectFork(vm.envString("MAINNET_RPC_URL"), 26658800);  // December 18, 2026

        _setUp();
    }

    function _minGasZeroBalance()     internal pure override returns (uint256) { return 77_853; }
    function _minGasExistingBalance() internal pure override returns (uint256) { return 60_753; }

    function _extraZeroBalance()     internal pure override returns (uint256) { return 112_820; }
    function _extraExistingBalance() internal pure override returns (uint256) { return 32_100; }

    function _token()    internal pure override returns (address) { return Ethereum.USDT; }
    function _receiver() internal pure override returns (address) { return MAINNET_USDT_OFT; }
    function _srcEid()   internal pure override returns (uint32)  { return ARBITRUM_EID; }

    function _sender() internal pure override returns (bytes32) {
        return bytes32(uint256(uint160(ARBITRUM_USDT_OFT)));
    }

    function _recipients() internal pure override returns (address[] memory) {
        return _toArray(Ethereum.ALM_PROXY, Ethereum.ALM_PROXY_FREEZABLE);
    }

}

// Ethereum -> Arbitrum: Glamsterdam pricing applied to Arbitrum as a worst case (USDT0 minted).
contract LayerZeroGlamsterdamGas_ArbitrumReceive_Tests is LayerZeroGlamsterdamGasTestBase {

    using OptionsBuilder for bytes;

    function setUp() external {
        vm.createSelectFork(vm.envString("ARBITRUM_ONE_RPC_URL"), 534536000);  // December 18, 2026

        _setUp();
    }

    function _minGasZeroBalance()     internal pure override returns (uint256) { return 78_917; }
    function _minGasExistingBalance() internal pure override returns (uint256) { return 61_817; }

    function _extraZeroBalance()     internal pure override returns (uint256) { return 113_320; }
    function _extraExistingBalance() internal pure override returns (uint256) { return 32_600; }

    function _token()    internal pure override returns (address) { return ARBITRUM_USDT0; }
    function _receiver() internal pure override returns (address) { return ARBITRUM_USDT_OFT; }
    function _srcEid()   internal pure override returns (uint32)  { return MAINNET_EID; }

    function _sender() internal pure override returns (bytes32) {
        return bytes32(uint256(uint160(MAINNET_USDT_OFT)));
    }

    function _recipients() internal pure override returns (address[] memory) {
        return _toArray(Arbitrum.ALM_PROXY, Arbitrum.ALM_PROXY_FREEZABLE);
    }

    // The facet's 200k option is appended to the OFT's enforced 80k for Arbitrum -> Ethereum, and
    // the executor sums all lzReceive options (ExecutorFeeLib._decodeExecutorOptions).
    function test_combinedOptions_arbitrumToMainnet() external view {
        bytes memory enforced = OptionsBuilder.newOptions().addExecutorLzReceiveOption(uint128(ENFORCED_GAS), 0);
        bytes memory extra    = OptionsBuilder.newOptions().addExecutorLzReceiveOption(uint128(FACET_GAS),    0);

        assertEq(IOFTLike(ARBITRUM_USDT_OFT).enforcedOptions(MAINNET_EID, 1), enforced);

        assertEq(
            IOFTLike(ARBITRUM_USDT_OFT).combineOptions(MAINNET_EID, 1, extra),
            abi.encodePacked(
                OptionsBuilder.newOptions()
                    .addExecutorLzReceiveOption(uint128(ENFORCED_GAS), 0)
                    .addExecutorLzReceiveOption(uint128(FACET_GAS),    0)
            )
        );
    }

}
