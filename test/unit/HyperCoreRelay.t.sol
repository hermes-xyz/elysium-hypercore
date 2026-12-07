// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {Test} from "forge-std/Test.sol";
import {HyperCoreRelay} from "../../src/relay/HyperCoreRelay.sol";
import {IHyperCoreRelay} from "../../src/interfaces/IHyperCoreRelay.sol";
import {AddressAlias} from "../../src/lib/AddressAlias.sol";
import {Feeds} from "../../src/lib/Feeds.sol";

contract HyperCoreRelayTest is Test {
    address internal constant BEACON = 0x00000000000000000000000000000000000bEaC0;
    uint64 internal constant BTC = 1 << 32; // Feeds.mark(0)
    uint64 internal constant ETH = (1 << 32) | 1; // Feeds.mark(1)

    HyperCoreRelay internal relay;
    address internal aliased;

    function setUp() public {
        vm.warp(1_800_000_000);
        relay = new HyperCoreRelay(BEACON, 4, 0, 30);
        aliased = AddressAlias.applyL1ToL2Alias(BEACON);
    }

    function _one(uint64 feed, uint64 value) internal pure returns (uint64[] memory f, uint64[] memory v) {
        f = new uint64[](1);
        v = new uint64[](1);
        (f[0], v[0]) = (feed, value);
    }

    function _push(uint64 feed, uint64 value, uint64 l1Block, uint64 readAt) internal {
        (uint64[] memory f, uint64[] memory v) = _one(feed, value);
        vm.prank(aliased);
        relay.update(f, v, l1Block, readAt);
    }

    // --- aliasing -------------------------------------------------------------------------------------------------

    function test_alias_knownVectors() public pure {
        assertEq(AddressAlias.applyL1ToL2Alias(address(0)), 0x1111000000000000000000000000000000001111);
        assertEq(AddressAlias.applyL1ToL2Alias(address(1)), 0x1111000000000000000000000000000000001112);
        // wraps modulo 2^160
        assertEq(
            AddressAlias.applyL1ToL2Alias(0xFFfFfFffFFfffFFfFFfFFFFFffFFFffffFfFFFfF),
            0x1111000000000000000000000000000000001110
        );
        assertEq(
            AddressAlias.applyL1ToL2Alias(0xeeeF000000000000000000000000000000000000),
            0x0000000000000000000000000000000000001111
        );
    }

    function testFuzz_alias_roundTrip(address a) public pure {
        assertEq(AddressAlias.undoL1ToL2Alias(AddressAlias.applyL1ToL2Alias(a)), a);
        assertEq(AddressAlias.applyL1ToL2Alias(AddressAlias.undoL1ToL2Alias(a)), a);
    }

    function test_sender_isAliasedBeacon() public view {
        assertEq(relay.beacon(), BEACON);
        assertEq(relay.sender(), address(uint160(BEACON) + uint160(0x1111000000000000000000000000000000001111)));
    }

    function test_update_rejectsUnaliasedBeacon() public {
        // A child-chain account at the beacon's own address (e.g. same deployer and nonce) must not be able to write.
        (uint64[] memory f, uint64[] memory v) = _one(BTC, 1);
        vm.prank(BEACON);
        vm.expectRevert(abi.encodeWithSelector(HyperCoreRelay.NotSender.selector, BEACON));
        relay.update(f, v, 1, uint64(block.timestamp));
    }

    function testFuzz_update_rejectsAnyOtherCaller(address caller) public {
        vm.assume(caller != aliased);
        (uint64[] memory f, uint64[] memory v) = _one(BTC, 1);
        vm.prank(caller);
        vm.expectRevert(abi.encodeWithSelector(HyperCoreRelay.NotSender.selector, caller));
        relay.update(f, v, 1, uint64(block.timestamp));
    }

    function test_update_lengthMismatch() public {
        uint64[] memory f = new uint64[](2);
        uint64[] memory v = new uint64[](1);
        vm.prank(aliased);
        vm.expectRevert(HyperCoreRelay.LengthMismatch.selector);
        relay.update(f, v, 1, uint64(block.timestamp));
    }

    function test_constructor_validates() public {
        vm.expectRevert(HyperCoreRelay.BadConfig.selector);
        new HyperCoreRelay(address(0), 4, 0, 0);
        vm.expectRevert(HyperCoreRelay.BadConfig.selector);
        new HyperCoreRelay(BEACON, 0, 0, 0);
        uint256 tooBig = relay.MAX_CAPACITY() + 1;
        vm.expectRevert(HyperCoreRelay.BadConfig.selector);
        new HyperCoreRelay(BEACON, tooBig, 0, 0);
    }

    // --- storing --------------------------------------------------------------------------------------------------

    function test_update_storesBatch() public {
        uint64[] memory f = new uint64[](2);
        uint64[] memory v = new uint64[](2);
        (f[0], f[1], v[0], v[1]) = (BTC, ETH, 475_530, 144_930);
        uint64 readAt = uint64(block.timestamp - 20);
        vm.expectEmit(address(relay));
        emit IHyperCoreRelay.ReadingStored(BTC, 475_530, 1000, readAt, 0);
        vm.expectEmit(address(relay));
        emit IHyperCoreRelay.ReadingStored(ETH, 144_930, 1000, readAt, 0);
        vm.prank(aliased);
        relay.update(f, v, 1000, readAt);

        IHyperCoreRelay.Reading memory r = relay.latest(BTC);
        assertEq(r.value, 475_530);
        assertEq(r.l1Block, 1000);
        assertEq(r.readAt, readAt);
        assertEq(r.arrivedAt, block.timestamp);
        assertEq(relay.count(BTC), 1);
        assertEq(relay.at(ETH, 0).value, 144_930);
        (uint64 l1, uint64 at_, uint64 arrived) = relay.latestMessage();
        assertEq(l1, 1000);
        assertEq(at_, readAt);
        assertEq(arrived, block.timestamp);
    }

    function test_latest_emptyFeedIsZero() public view {
        IHyperCoreRelay.Reading memory r = relay.latest(BTC);
        assertEq(r.l1Block, 0);
        assertEq(relay.count(BTC), 0);
    }

    // --- ordering -------------------------------------------------------------------------------------------------

    function test_outOfOrder_isSkipped_notReverted() public {
        _push(BTC, 100, 1000, uint64(block.timestamp));
        // an older HyperCore block arrives later (e.g. a ticket redeemed by hand after a newer one landed)
        vm.expectEmit(address(relay));
        emit IHyperCoreRelay.ReadingSkipped(BTC, 999, uint64(block.timestamp), IHyperCoreRelay.SkipReason.Stale);
        _push(BTC, 90, 999, uint64(block.timestamp));
        // the same HyperCore block again (duplicate)
        _push(BTC, 91, 1000, uint64(block.timestamp));
        // a newer block but an older read time (cannot come from one beacon; still refused)
        _push(BTC, 92, 1001, uint64(block.timestamp - 1));
        assertEq(relay.count(BTC), 1);
        assertEq(relay.latest(BTC).value, 100);
        // a strictly newer one is stored
        _push(BTC, 101, 1001, uint64(block.timestamp));
        assertEq(relay.count(BTC), 2);
        assertEq(relay.latest(BTC).value, 101);
    }

    function test_duplicateFeedInOneMessage_secondSkipped() public {
        uint64[] memory f = new uint64[](2);
        uint64[] memory v = new uint64[](2);
        (f[0], f[1], v[0], v[1]) = (BTC, BTC, 1, 2);
        vm.prank(aliased);
        relay.update(f, v, 5, uint64(block.timestamp));
        assertEq(relay.count(BTC), 1);
        assertEq(relay.latest(BTC).value, 1);
    }

    function test_futureReadAt_isSkipped() public {
        uint64 drift = relay.maxFutureDrift();
        // exactly at the tolerance: stored
        _push(BTC, 1, 10, uint64(block.timestamp + drift));
        assertEq(relay.count(BTC), 1);
        // beyond: whole message skipped
        vm.expectEmit(address(relay));
        emit IHyperCoreRelay.MessageSkipped(11, uint64(block.timestamp + drift + 1), IHyperCoreRelay.SkipReason.Future);
        _push(ETH, 1, 11, uint64(block.timestamp + drift + 1));
        assertEq(relay.count(ETH), 0);
    }

    function test_maxDelay_skipsLateMessages() public {
        HyperCoreRelay strict = new HyperCoreRelay(BEACON, 4, 60, 30);
        (uint64[] memory f, uint64[] memory v) = _one(BTC, 7);
        vm.startPrank(aliased);
        strict.update(f, v, 1, uint64(block.timestamp - 60)); // exactly maxDelay: stored
        vm.expectEmit(address(strict));
        emit IHyperCoreRelay.MessageSkipped(2, uint64(block.timestamp - 61), IHyperCoreRelay.SkipReason.Late);
        strict.update(f, v, 2, uint64(block.timestamp - 61));
        vm.stopPrank();
        assertEq(strict.count(BTC), 1);
        // with maxDelay = 0 (the default relay) a week-old reading is still stored: age is the consumer's call
        _push(BTC, 7, 1, uint64(block.timestamp - 7 days));
        assertEq(relay.count(BTC), 1);
    }

    function test_zeroValueAndBadFeed_skipped() public {
        _push(BTC, 0, 1, uint64(block.timestamp));
        assertEq(relay.count(BTC), 0);
        uint64 bad = uint64(9) << 32;
        vm.expectEmit(address(relay));
        emit IHyperCoreRelay.ReadingSkipped(bad, 1, uint64(block.timestamp), IHyperCoreRelay.SkipReason.BadFeed);
        _push(bad, 5, 1, uint64(block.timestamp));
        assertEq(relay.count(bad), 0);
    }

    // --- ring -----------------------------------------------------------------------------------------------------

    function test_ring_wraparound() public {
        // capacity 4, 10 readings: indexes 6..9 retained
        for (uint64 i; i < 10; ++i) {
            _push(BTC, 100 + i, 1000 + i, uint64(block.timestamp) + i);
        }
        assertEq(relay.count(BTC), 10);
        assertEq(relay.oldestRetained(BTC), 6);
        for (uint256 i = 6; i < 10; ++i) {
            assertEq(relay.at(BTC, i).value, 100 + i);
        }
        assertEq(relay.latest(BTC).value, 109);
        vm.expectRevert(abi.encodeWithSelector(HyperCoreRelay.NotRetained.selector, BTC, 5));
        relay.at(BTC, 5);
        vm.expectRevert(abi.encodeWithSelector(HyperCoreRelay.NotRetained.selector, BTC, 10));
        relay.at(BTC, 10);
    }

    function test_firstAfter() public {
        uint64 t0 = uint64(block.timestamp);
        // readAt = t0, t0+10, t0+20 (indexes 0, 1, 2)
        for (uint64 i; i < 3; ++i) {
            _push(BTC, 100 + i, 1000 + i, t0 + 10 * i);
        }
        (bool found, bool first, uint256 index, IHyperCoreRelay.Reading memory r) = relay.firstAfter(BTC, t0 + 5);
        assertTrue(found);
        assertTrue(first);
        assertEq(index, 1);
        assertEq(r.value, 101);
        (found, first, index,) = relay.firstAfter(BTC, t0 - 1);
        assertTrue(found && first);
        assertEq(index, 0);
        (found, first, index,) = relay.firstAfter(BTC, t0 + 10); // strictly after
        assertEq(index, 2);
        (found,,,) = relay.firstAfter(BTC, t0 + 20);
        assertFalse(found);
        (found,,,) = relay.firstAfter(ETH, 0);
        assertFalse(found);
    }

    function test_firstAfter_afterWraparound_notProvable() public {
        uint64 t0 = uint64(block.timestamp - 100); // all ten readings in the past
        for (uint64 i; i < 10; ++i) {
            _push(BTC, 100 + i, 1000 + i, t0 + 10 * i);
        }
        // oldest retained is index 6 (readAt t0+60). Asking for "first after t0+5" finds index 6, but readings 1..5
        // (also after t0+5) were evicted: not provably first.
        (bool found, bool first, uint256 index,) = relay.firstAfter(BTC, t0 + 5);
        assertTrue(found);
        assertFalse(first);
        assertEq(index, 6);
        // "first after t0+65": index 7, and index 6 (readAt t0+60 <= t) is retained: provable
        (found, first, index,) = relay.firstAfter(BTC, t0 + 65);
        assertTrue(found && first);
        assertEq(index, 7);
    }

    /// Whatever arrives, in whatever order, the stored sequence of a feed is strictly increasing in l1Block and
    /// non-decreasing in readAt, and count only grows.
    function testFuzz_storedSequenceIsMonotonic(uint64[12] memory l1s, uint8[12] memory dts) public {
        HyperCoreRelay big = new HyperCoreRelay(BEACON, 64, 0, 3600);
        vm.startPrank(aliased);
        for (uint256 i; i < 12; ++i) {
            (uint64[] memory f, uint64[] memory v) = _one(BTC, 1 + uint64(i));
            big.update(f, v, l1s[i], uint64(block.timestamp) + dts[i]);
        }
        vm.stopPrank();
        uint256 n = big.count(BTC);
        for (uint256 i = 1; i < n; ++i) {
            IHyperCoreRelay.Reading memory a = big.at(BTC, i - 1);
            IHyperCoreRelay.Reading memory b = big.at(BTC, i);
            assertGt(b.l1Block, a.l1Block);
            assertGe(b.readAt, a.readAt);
        }
    }

    // --- gas (documented in docs/COSTS.md) -----------------------------------------------------------------------

    function _batch(uint256 n, uint64 l1, uint64 v) internal pure returns (uint64[] memory f, uint64[] memory vals) {
        f = new uint64[](n);
        vals = new uint64[](n);
        for (uint256 i; i < n; ++i) {
            f[i] = Feeds.mark(uint32(i));
            vals[i] = v + uint64(i) + l1;
        }
    }

    function _measure(HyperCoreRelay r, uint256 n, uint64 l1) internal returns (uint256 used) {
        (uint64[] memory f, uint64[] memory v) = _batch(n, l1, 1_000_000);
        vm.cool(address(r)); // every slot cold, as in a fresh transaction
        vm.prank(aliased);
        uint256 g = gasleft();
        r.update(f, v, l1, uint64(block.timestamp));
        used = g - gasleft();
    }

    /// Execution gas of `update` for 1, 6 and 32 feeds in three regimes: first message (every slot new), ring not
    /// yet full (ring slot new, counter slot reused) and ring wrapped (every slot reused). Logged for docs/COSTS.md.
    function test_gas_updateRegimes() public {
        uint256[3] memory sizes = [uint256(1), 6, 32];
        for (uint256 s; s < sizes.length; ++s) {
            uint256 n = sizes[s];
            HyperCoreRelay r = new HyperCoreRelay(BEACON, 4, 0, 30);
            uint256 first = _measure(r, n, 1);
            uint256 filling = _measure(r, n, 2);
            _measure(r, n, 3);
            _measure(r, n, 4);
            uint256 wrapped = _measure(r, n, 5);
            emit log_named_uint(string.concat("feeds=", vm.toString(n), " first"), first);
            emit log_named_uint(string.concat("feeds=", vm.toString(n), " filling"), filling);
            emit log_named_uint(string.concat("feeds=", vm.toString(n), " wrapped"), wrapped);
            assertGt(first, filling);
            assertGt(filling, wrapped);
        }
    }
}
