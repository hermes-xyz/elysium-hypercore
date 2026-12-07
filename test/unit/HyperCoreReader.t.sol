// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {Test} from "forge-std/Test.sol";
import {HyperCoreReader} from "../../src/reader/HyperCoreReader.sol";
import {HyperCoreRead} from "../../src/reader/HyperCoreRead.sol";
import {IHyperCoreReader} from "../../src/interfaces/IHyperCoreReader.sol";
import {HyperCoreRelay} from "../../src/relay/HyperCoreRelay.sol";
import {HyperCorePrecompiles as HC} from "../../src/lib/HyperCorePrecompiles.sol";
import {HyperCoreUnits} from "../../src/lib/HyperCoreUnits.sol";
import {AddressAlias} from "../../src/lib/AddressAlias.sol";
import {Feeds} from "../../src/lib/Feeds.sol";
import {MockHyperCoreInstaller as Mock} from "../mocks/MockHyperCore.sol";
import {PriceConsumerExample} from "../../src/examples/PriceConsumerExample.sol";

/// @dev Exposes the library's revert paths at a lower call depth (vm.expectRevert needs an external call).
contract ReadHarness {
    function requireFresh(IHyperCoreReader.Reading memory r, uint256 maxAge) external view returns (uint64) {
        return HyperCoreRead.requireFresh(r, maxAge);
    }

    function perpPxToWad(uint64 raw, uint8 sz) external pure returns (uint256) {
        return HyperCoreUnits.perpPxToWad(raw, sz);
    }

    function spotPxToWad(uint64 raw, uint8 sz) external pure returns (uint256) {
        return HyperCoreUnits.spotPxToWad(raw, sz);
    }

    function markPx(uint32 perp) external view returns (uint64) {
        return HC.markPx(perp);
    }
}

contract HyperCoreReaderTest is Test {
    address internal constant BEACON = address(0xBEAC);
    HyperCoreRelay internal relay;
    HyperCoreReader internal reader;
    ReadHarness internal h;

    function setUp() public {
        vm.warp(1_800_000_000);
        vm.roll(500);
        relay = new HyperCoreRelay(BEACON, 16, 0, 30);
        reader = new HyperCoreReader(address(relay), HyperCoreRead.Mode.Auto);
        h = new ReadHarness();
        // a relayed reading, taken 40 s ago on HyperEVM
        uint64[] memory f = new uint64[](3);
        uint64[] memory v = new uint64[](3);
        (f[0], f[1], f[2]) = (Feeds.mark(0), Feeds.oracle(0), Feeds.spot(107));
        (v[0], v[1], v[2]) = (475_000, 475_100, 57_000_000);
        vm.prank(AddressAlias.applyL1ToL2Alias(BEACON));
        relay.update(f, v, 1_249_000_000, uint64(block.timestamp - 40));
    }

    function _installNative() internal {
        Mock.install();
        Mock.l1Base(1_249_311_000);
        Mock.mark(0, 475_530);
        Mock.oracle(0, 475_670);
        Mock.spot(107, 57_702_000);
    }

    // --- relay backend (a chain without native reads) -------------------------------------------------------------

    function test_relayBackend() public view {
        assertFalse(HC.isPresent());
        assertEq(uint8(reader.backend()), uint8(IHyperCoreReader.Backend.Relay));
        IHyperCoreReader.Reading memory r = reader.markPx(0);
        assertEq(r.value, 475_000);
        assertEq(r.l1Block, 1_249_000_000);
        assertEq(r.observedAt, block.timestamp - 40);
        assertEq(uint8(r.backend), uint8(IHyperCoreReader.Backend.Relay));
        assertEq(reader.oraclePx(0).value, 475_100);
        assertEq(reader.spotPx(107).value, 57_000_000);
        IHyperCoreReader.Reading memory l1 = reader.l1BlockNumber();
        assertEq(l1.value, 1_249_000_000);
        assertEq(l1.observedAt, block.timestamp - 40);
    }

    function test_relayBackend_noReading() public {
        vm.expectRevert(abi.encodeWithSelector(HyperCoreRead.NoReading.selector, Feeds.mark(5)));
        reader.markPx(5);
        HyperCoreReader emptyReader =
            new HyperCoreReader(address(new HyperCoreRelay(BEACON, 1, 0, 0)), HyperCoreRead.Mode.Auto);
        vm.expectRevert(abi.encodeWithSelector(HyperCoreRead.NoReading.selector, uint64(0)));
        emptyReader.l1BlockNumber();
    }

    // --- native backend --------------------------------------------------------------------------------------------

    function test_nativeBackend() public {
        _installNative();
        assertTrue(HC.isPresent());
        assertEq(uint8(reader.backend()), uint8(IHyperCoreReader.Backend.Native));
        IHyperCoreReader.Reading memory r = reader.markPx(0);
        assertEq(r.value, 475_530);
        assertEq(r.l1Block, 1_249_311_000 + 500);
        assertEq(r.observedAt, block.timestamp);
        assertEq(uint8(r.backend), uint8(IHyperCoreReader.Backend.Native));
        assertEq(reader.oraclePx(0).value, 475_670);
        assertEq(reader.spotPx(107).value, 57_702_000);
        assertEq(reader.l1BlockNumber().value, 1_249_311_000 + 500);
    }

    /// The point of the reader: the SAME deployment, with no change, switches from the relay to native reads when
    /// the chain starts exposing the precompiles.
    function test_switchesToNativeWithZeroCodeChange() public {
        IHyperCoreReader.Reading memory before = reader.markPx(0);
        assertEq(uint8(before.backend), uint8(IHyperCoreReader.Backend.Relay));
        _installNative(); // "the chain upgrade"
        IHyperCoreReader.Reading memory afterUpgrade = reader.markPx(0);
        assertEq(uint8(afterUpgrade.backend), uint8(IHyperCoreReader.Backend.Native));
        assertEq(afterUpgrade.value, 475_530);
    }

    /// Native present: a failing native read reverts; it never silently falls back to the relay. And the failure
    /// costs at most the library's gas cap, not the caller's whole gas.
    function test_native_unknownIndex_revertsWithoutFallback_boundedGas() public {
        _installNative();
        uint256 g = gasleft();
        try reader.markPx(77) {
            fail();
        } catch (bytes memory err) {
            assertEq(err, abi.encodeWithSelector(HC.PrecompileCallFailed.selector, HC.MARK_PX, abi.encode(uint32(77))));
        }
        assertLt(g - gasleft(), HC.SCALAR_GAS + 40_000, "failure must cost about the cap, not all gas");
    }

    function test_tryReadUint64_rejectsOversizedWord() public {
        _installNative();
        Mock.blob(HC.MARK_PX, 9, abi.encode(uint256(type(uint64).max) + 1));
        (bool ok,) = HC.tryMarkPx(9);
        assertFalse(ok);
        Mock.blob(HC.MARK_PX, 10, abi.encode(uint256(type(uint64).max)));
        (bool ok2, uint64 v) = HC.tryMarkPx(10);
        assertTrue(ok2);
        assertEq(v, type(uint64).max);
        vm.expectRevert(abi.encodeWithSelector(HC.PrecompileCallFailed.selector, HC.MARK_PX, abi.encode(uint32(9))));
        h.markPx(9);
    }

    // --- modes ----------------------------------------------------------------------------------------------------

    function test_relayOnly_ignoresNative() public {
        _installNative();
        HyperCoreReader pinned = new HyperCoreReader(address(relay), HyperCoreRead.Mode.RelayOnly);
        assertEq(uint8(pinned.backend()), uint8(IHyperCoreReader.Backend.Relay));
        assertEq(pinned.markPx(0).value, 475_000);
    }

    function test_nativeOnly() public {
        HyperCoreReader native_ = new HyperCoreReader(address(0), HyperCoreRead.Mode.NativeOnly);
        assertEq(uint8(native_.backend()), uint8(IHyperCoreReader.Backend.None));
        vm.expectRevert(HyperCoreRead.NoBackend.selector);
        native_.markPx(0);
        _installNative();
        assertEq(native_.markPx(0).value, 475_530);
    }

    function test_constructor_requiresRelayUnlessNativeOnly() public {
        vm.expectRevert(HyperCoreReader.BadConfig.selector);
        new HyperCoreReader(address(0), HyperCoreRead.Mode.Auto);
        vm.expectRevert(HyperCoreReader.BadConfig.selector);
        new HyperCoreReader(address(0), HyperCoreRead.Mode.RelayOnly);
    }

    // --- freshness and units ---------------------------------------------------------------------------------------

    function test_requireFresh() public {
        IHyperCoreReader.Reading memory r = reader.markPx(0); // 40 s old
        assertEq(HyperCoreRead.age(r), 40);
        assertEq(h.requireFresh(r, 40), 475_000);
        vm.expectRevert(abi.encodeWithSelector(HyperCoreRead.TooOld.selector, 40, 39));
        h.requireFresh(r, 39);
    }

    function test_units() public {
        assertEq(HyperCoreUnits.perpPxToWad(475_530, 5), 47_553e18); // BTC: 47553.0
        assertEq(HyperCoreUnits.perpPxToWad(144_930, 4), 1449.3e18); // ETH: 1449.30
        assertEq(HyperCoreUnits.perpPxToWad(577_230, 2), 57.723e18); // HYPE perp: 57.7230
        assertEq(HyperCoreUnits.spotPxToWad(57_702_000, 2), 57.702e18); // HYPE/USDC spot: 57.702000
        assertEq(HyperCoreUnits.perpPxDecimals(5), 1);
        assertEq(HyperCoreUnits.spotPxDecimals(2), 6);
        vm.expectRevert(abi.encodeWithSelector(HyperCoreUnits.BadSzDecimals.selector, 7, 6));
        h.perpPxToWad(1, 7);
        vm.expectRevert(abi.encodeWithSelector(HyperCoreUnits.BadSzDecimals.selector, 9, 8));
        h.spotPxToWad(1, 9);
    }

    function testFuzz_units_neverOverflow(uint64 raw, uint8 sz) public pure {
        sz = uint8(bound(sz, 0, 6));
        assertEq(HyperCoreUnits.perpPxToWad(raw, sz) / 10 ** (12 + sz), raw);
    }

    function test_feeds() public pure {
        assertEq(Feeds.mark(0), 0x100000000);
        assertEq(Feeds.spot(107), 0x30000006b);
        assertEq(Feeds.kindOf(Feeds.oracle(159)), Feeds.ORACLE);
        assertEq(Feeds.indexOf(Feeds.oracle(159)), 159);
        assertEq(Feeds.precompileOf(Feeds.spot(1)), HC.SPOT_PX);
        assertFalse(Feeds.isValid(0));
        assertFalse(Feeds.isValid(uint64(4) << 32));
        assertFalse(Feeds.isValid(uint64(1) << 40 | uint64(1) << 32));
    }

    // --- the example consumer ----------------------------------------------------------------------------------------

    function test_exampleConsumer() public {
        PriceConsumerExample c = new PriceConsumerExample(reader, 0, 5, 60);
        assertEq(c.price(), 47_500e18); // relay: 475000 / 10 = 47500.0, 40 s old
        vm.warp(block.timestamp + 21);
        vm.expectRevert(abi.encodeWithSelector(HyperCoreRead.TooOld.selector, 61, 60));
        c.price();
        _installNative();
        assertEq(c.price(), 47_553e18);
    }
}
