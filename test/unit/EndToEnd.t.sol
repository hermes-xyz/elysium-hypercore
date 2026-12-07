// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {HyperCoreBeacon} from "../../src/relay/HyperCoreBeacon.sol";
import {HyperCoreRelay} from "../../src/relay/HyperCoreRelay.sol";
import {HyperCoreReader} from "../../src/reader/HyperCoreReader.sol";
import {HyperCoreRead} from "../../src/reader/HyperCoreRead.sol";
import {IHyperCoreReader} from "../../src/interfaces/IHyperCoreReader.sol";
import {IHyperCoreRelay} from "../../src/interfaces/IHyperCoreRelay.sol";
import {IInbox} from "../../src/interfaces/IInbox.sol";
import {HyperCorePrecompiles as HC} from "../../src/lib/HyperCorePrecompiles.sol";
import {Feeds} from "../../src/lib/Feeds.sol";
import {MockInbox} from "../mocks/MockInbox.sol";
import {MockHyperCoreInstaller as Mock} from "../mocks/MockHyperCore.sol";
import {RetryableHarness} from "../mocks/RetryableHarness.sol";

/// @notice HyperEVM -> Inbox -> (auto-redeem) -> HyperCoreRelay -> HyperCoreReader, in one EVM. The precompiles are
///         mocked for the beacon's reads and REMOVED before the reader is used, so the reader sees a chain without
///         native reads (Elysium today) and serves the relay.
contract EndToEndTest is RetryableHarness {
    uint256 internal constant GAS_BASE = 60_000;
    uint256 internal constant GAS_PER_FEED = 65_000;
    uint256 internal constant CHILD_BASE_FEE = 0.02 gwei;

    address internal owner = makeAddr("owner");
    address internal pusher = makeAddr("pusher");

    MockInbox internal inbox;
    HyperCoreBeacon internal beacon;
    HyperCoreRelay internal relay;
    HyperCoreReader internal reader;

    function setUp() public {
        vm.warp(1_800_000_000);
        vm.roll(1000);
        vm.fee(0.1 gwei);
        Mock.install();
        Mock.l1Base(1_249_310_000);
        for (uint32 i; i < 32; ++i) {
            Mock.mark(i, 100_000 + i);
            Mock.oracle(i, 100_100 + i);
        }
        Mock.spot(107, 57_702_000);

        inbox = new MockInbox();
        // The beacon address is needed by the relay (to derive the alias) and the relay address by the beacon:
        // deploy the beacon with a placeholder relay and point it at the relay afterwards (or predict addresses).
        uint64[] memory feeds = new uint64[](3);
        (feeds[0], feeds[1], feeds[2]) = (Feeds.mark(0), Feeds.oracle(0), Feeds.spot(107));
        beacon =
            new HyperCoreBeacon(IInbox(address(inbox)), address(1), owner, feeds, GAS_BASE, GAS_PER_FEED, 0.05 gwei);
        relay = new HyperCoreRelay(address(beacon), 64, 0, 30);
        reader = new HyperCoreReader(address(relay), HyperCoreRead.Mode.Auto);
        vm.startPrank(owner);
        beacon.setRelay(address(relay));
        beacon.setPusher(pusher, true);
        vm.stopPrank();
        vm.deal(pusher, 100 ether);
    }

    function _push(uint256 gasLimit, uint256 maxFee) internal returns (uint256 msgNum) {
        vm.prank(pusher);
        msgNum = beacon.push{value: 1 ether}(gasLimit, maxFee, address(0));
    }

    function _removePrecompiles() internal {
        vm.etch(HC.MARK_PX, "");
        vm.etch(HC.ORACLE_PX, "");
        vm.etch(HC.SPOT_PX, "");
        vm.etch(HC.L1_BLOCK_NUMBER, "");
    }

    function test_pushRedeemRead() public {
        uint256 msgNum = _push(beacon.minGasLimit(), 0.1 gwei);
        uint64 readAt = uint64(block.timestamp);
        vm.warp(block.timestamp + 25); // transit
        Redeem memory r = _autoRedeem(inbox, msgNum, CHILD_BASE_FEE);
        assertTrue(r.attempted && r.success, "auto-redeem failed");
        assertLe(r.gasUsed, beacon.minGasLimit());

        _removePrecompiles(); // the reader now runs "on Elysium"
        assertEq(uint8(reader.backend()), uint8(IHyperCoreReader.Backend.Relay));
        IHyperCoreReader.Reading memory m = reader.markPx(0);
        assertEq(m.value, 100_000);
        assertEq(m.l1Block, 1_249_310_000 + 1000);
        assertEq(m.observedAt, readAt);
        assertEq(uint8(m.backend), uint8(IHyperCoreReader.Backend.Relay));
        assertEq(HyperCoreRead.age(m), 25);
        assertEq(reader.oraclePx(0).value, 100_100);
        assertEq(reader.spotPx(107).value, 57_702_000);
        assertEq(reader.l1BlockNumber().value, 1_249_310_000 + 1000);
        vm.expectRevert(abi.encodeWithSelector(HyperCoreRead.NoReading.selector, Feeds.mark(1)));
        reader.markPx(1);
    }

    /// The beacon's floor covers the relay's worst case (every storage slot written for the first time) for the
    /// maximum number of feeds, including intrinsic and calldata gas: an honest push cannot run out of gas.
    function test_floorCoversWorstCase_32feeds() public {
        uint64[] memory feeds = new uint64[](32);
        for (uint32 i; i < 32; ++i) {
            feeds[i] = Feeds.mark(i);
        }
        vm.prank(owner);
        beacon.setFeeds(feeds);
        uint256 msgNum = _push(beacon.minGasLimit(), 0.1 gwei);
        vm.cool(address(relay));
        Redeem memory r = _autoRedeem(inbox, msgNum, CHILD_BASE_FEE);
        assertTrue(r.success, "worst-case delivery ran out of gas at the floor");
        emit log_named_uint("32 feeds, fresh relay: child gas used", r.gasUsed);
        emit log_named_uint("32 feeds: floor (minGasLimit)", beacon.minGasLimit());
        assertEq(relay.count(feeds[31]), 1);
    }

    function test_childGas_6feeds_steadyState() public {
        uint64[] memory feeds = new uint64[](6);
        for (uint32 i; i < 6; ++i) {
            feeds[i] = Feeds.mark(i);
        }
        vm.prank(owner);
        beacon.setFeeds(feeds);
        uint256 gasLimit = beacon.minGasLimit();
        uint256 used;
        for (uint256 k; k < 70; ++k) {
            // 70 pushes: past the ring capacity (64), so the last ones overwrite slots
            vm.roll(block.number + 1);
            vm.warp(block.timestamp + 2);
            uint256 msgNum = _push(gasLimit, 0.1 gwei);
            vm.cool(address(relay));
            Redeem memory r = _autoRedeem(inbox, msgNum, CHILD_BASE_FEE);
            assertTrue(r.success);
            if (k == 0) emit log_named_uint("6 feeds, first message: child gas", r.gasUsed);
            if (k == 1) emit log_named_uint("6 feeds, ring filling: child gas", r.gasUsed);
            used = r.gasUsed;
        }
        emit log_named_uint("6 feeds, ring wrapped: child gas", used);
        emit log_named_uint("6 feeds: floor (minGasLimit)", gasLimit);
    }

    /// A ticket whose fee cap is under the child base fee is not auto-redeemed. Redeemed by hand later, after a
    /// newer reading landed, it is skipped as stale; on a relay with maxDelay it would also be skipped as late.
    function test_heldBackTicket_cannotRewriteHistory() public {
        uint256 gasLimit = beacon.minGasLimit();
        uint256 lowFee = beacon.minMaxFeePerGas(); // 0.05 gwei: under a spiked child base fee
        uint256 stuck = _push(gasLimit, lowFee);
        Redeem memory r = _autoRedeem(inbox, stuck, 0.2 gwei);
        assertFalse(r.attempted, "no auto-redeem below the child base fee");

        vm.roll(block.number + 1);
        vm.warp(block.timestamp + 5);
        Mock.mark(0, 120_000);
        uint256 fresh = _push(gasLimit, 1 gwei);
        assertTrue(_autoRedeem(inbox, fresh, 0.2 gwei).success);
        assertEq(relay.latest(Feeds.mark(0)).value, 120_000);

        // days later, someone redeems the stuck ticket by hand: it executes, but stores nothing
        vm.warp(block.timestamp + 3 days);
        vm.expectEmit(address(relay));
        emit IHyperCoreRelay.ReadingSkipped(
            Feeds.mark(0), 1_249_310_000 + 1000, uint64(1_800_000_000), IHyperCoreRelay.SkipReason.Stale
        );
        r = _manualRedeem(inbox, stuck, 1_000_000);
        assertTrue(r.success, "the redeem itself succeeds: the ticket is consumed");
        assertEq(relay.latest(Feeds.mark(0)).value, 120_000);
        assertEq(relay.count(Feeds.mark(0)), 1);
    }

    /// Only the aliased beacon can write: a ticket sent by any other parent-chain contract through the same Inbox
    /// arrives from that contract's alias and is refused.
    function test_otherParentContract_cannotWrite() public {
        uint64[] memory f = new uint64[](1);
        uint64[] memory v = new uint64[](1);
        (f[0], v[0]) = (Feeds.mark(0), 1);
        address imposter = makeAddr("imposter");
        vm.deal(imposter, 1 ether);
        bytes memory data =
            abi.encodeCall(IHyperCoreRelay.update, (f, v, type(uint64).max - 1, uint64(block.timestamp)));
        vm.prank(imposter);
        uint256 msgNum = inbox.createRetryableTicket{value: 0.1 ether}(
            address(relay), 0, 0.01 ether, imposter, imposter, 500_000, 0.1 gwei, data
        );
        Redeem memory r = _autoRedeem(inbox, msgNum, CHILD_BASE_FEE);
        assertTrue(r.attempted);
        assertFalse(r.success, "a ticket from another sender must revert");
        assertEq(relay.count(Feeds.mark(0)), 0);
    }
}
