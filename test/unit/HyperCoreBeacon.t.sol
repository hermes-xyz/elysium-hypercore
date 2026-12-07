// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {Test} from "forge-std/Test.sol";
import {HyperCoreBeacon} from "../../src/relay/HyperCoreBeacon.sol";
import {IHyperCoreRelay} from "../../src/interfaces/IHyperCoreRelay.sol";
import {IInbox} from "../../src/interfaces/IInbox.sol";
import {HyperCorePrecompiles as HC} from "../../src/lib/HyperCorePrecompiles.sol";
import {AddressAlias} from "../../src/lib/AddressAlias.sol";
import {Feeds} from "../../src/lib/Feeds.sol";
import {MockInbox} from "../mocks/MockInbox.sol";
import {MockHyperCoreInstaller as Mock} from "../mocks/MockHyperCore.sol";

contract RefundSink {
    receive() external payable {}
}

contract HyperCoreBeaconTest is Test {
    // Example floors (see docs/COSTS.md for how they are derived from the relay's measured worst case).
    uint256 internal constant GAS_BASE = 60_000;
    uint256 internal constant GAS_PER_FEED = 65_000;
    uint256 internal constant MIN_FEE = 0.1 gwei;

    address internal constant RELAY = address(0xE1A7);
    address internal owner = makeAddr("owner");
    address internal pusher = makeAddr("pusher");
    address internal stranger = makeAddr("stranger");
    address internal feeSink = makeAddr("feeSink");

    MockInbox internal inbox;
    HyperCoreBeacon internal beacon;
    uint64[] internal feeds;

    function setUp() public {
        vm.warp(1_800_000_000);
        vm.roll(100);
        vm.fee(0.1 gwei); // parent base fee
        Mock.install();
        Mock.l1Base(1_249_311_358);
        Mock.mark(0, 475_530);
        Mock.mark(1, 144_930);
        Mock.oracle(0, 475_670);
        Mock.spot(107, 57_702_000);

        inbox = new MockInbox();
        feeds.push(Feeds.mark(0));
        feeds.push(Feeds.mark(1));
        feeds.push(Feeds.oracle(0));
        feeds.push(Feeds.spot(107));
        beacon = new HyperCoreBeacon(IInbox(address(inbox)), RELAY, owner, feeds, GAS_BASE, GAS_PER_FEED, MIN_FEE);
        vm.prank(owner);
        beacon.setPusher(pusher, true);
        vm.deal(pusher, 100 ether);
        vm.deal(stranger, 100 ether);
    }

    function _cost(uint256 gasLimit, uint256 maxFeePerGas) internal view returns (uint256) {
        (,,, uint256 total) = beacon.quote(gasLimit, maxFeePerGas, block.basefee, pusher);
        return total;
    }

    function test_read() public view {
        (uint64[] memory f, uint64[] memory v, uint64 l1) = beacon.read();
        assertEq(f.length, 4);
        assertEq(v[0], 475_530);
        assertEq(v[1], 144_930);
        assertEq(v[2], 475_670);
        assertEq(v[3], 57_702_000);
        assertEq(l1, 1_249_311_358 + 100);
    }

    function test_push_createsExactTicket() public {
        uint256 gasLimit = beacon.minGasLimit();
        uint256 maxFee = 1 gwei;
        uint256 balBefore = pusher.balance;
        vm.prank(pusher);
        uint256 msgNum = beacon.push{value: 1 ether}(gasLimit, maxFee, address(0));

        MockInbox.Ticket memory t = inbox.ticket(msgNum);
        assertEq(t.sender, address(beacon));
        assertEq(t.to, RELAY);
        assertEq(t.l2CallValue, 0);
        assertEq(t.gasLimit, gasLimit);
        assertEq(t.maxFeePerGas, maxFee);
        assertEq(t.excessFeeRefundAddress, pusher, "refunds go to the pusher (an EOA: not aliased)");
        assertEq(t.callValueRefundAddress, pusher);
        // submission cost = (1400 + 6 * len) * parent base fee, exactly
        assertEq(t.data.length, beacon.messageLength());
        assertEq(t.maxSubmissionCost, (1400 + 6 * t.data.length) * block.basefee);
        // the deposit is exactly what the Inbox requires; the excess came back to the pusher on this chain
        assertEq(t.deposit, t.maxSubmissionCost + gasLimit * maxFee);
        assertEq(balBefore - pusher.balance, t.deposit);
        assertEq(address(beacon).balance, 0);

        // the calldata is relay.update(feeds, values, l1Block, readAt) with the precompile values
        bytes memory args = new bytes(t.data.length - 4);
        for (uint256 i; i < args.length; ++i) {
            args[i] = t.data[i + 4];
        }
        assertEq(bytes4(t.data), IHyperCoreRelay.update.selector);
        (uint64[] memory f, uint64[] memory v, uint64 l1, uint64 readAt) =
            abi.decode(args, (uint64[], uint64[], uint64, uint64));
        assertEq(abi.encode(f), abi.encode(feeds));
        assertEq(v[0], 475_530);
        assertEq(v[3], 57_702_000);
        assertEq(l1, 1_249_311_358 + 100);
        assertEq(readAt, block.timestamp);
    }

    function test_push_refundToContract_isAliasedByInbox() public {
        RefundSink sink = new RefundSink();
        uint256 gasLimit = beacon.minGasLimit();
        vm.prank(pusher);
        uint256 msgNum = beacon.push{value: 1 ether}(gasLimit, 1 gwei, address(sink));
        assertEq(inbox.ticket(msgNum).excessFeeRefundAddress, AddressAlias.applyL1ToL2Alias(address(sink)));
    }

    function test_push_insufficientValue() public {
        uint256 gasLimit = beacon.minGasLimit();
        uint256 need = _cost(gasLimit, 1 gwei);
        vm.prank(pusher);
        vm.expectRevert(abi.encodeWithSelector(HyperCoreBeacon.InsufficientValue.selector, need, need - 1));
        beacon.push{value: need - 1}(gasLimit, 1 gwei, address(0));
        vm.prank(pusher);
        beacon.push{value: need}(gasLimit, 1 gwei, address(0));
    }

    function test_push_gasFloors() public {
        uint256 minGas = beacon.minGasLimit();
        assertEq(minGas, GAS_BASE + GAS_PER_FEED * 4);
        vm.startPrank(pusher);
        vm.expectRevert(abi.encodeWithSelector(HyperCoreBeacon.GasTooLow.selector, minGas - 1, minGas, 1 gwei, MIN_FEE));
        beacon.push{value: 1 ether}(minGas - 1, 1 gwei, address(0));
        vm.expectRevert(
            abi.encodeWithSelector(HyperCoreBeacon.GasTooLow.selector, minGas, minGas, MIN_FEE - 1, MIN_FEE)
        );
        beacon.push{value: 1 ether}(minGas, MIN_FEE - 1, address(0));
        vm.stopPrank();
    }

    function test_push_accessControl() public {
        uint256 gasLimit = beacon.minGasLimit();
        vm.prank(stranger);
        vm.expectRevert(abi.encodeWithSelector(HyperCoreBeacon.NotPusher.selector, stranger));
        beacon.push{value: 1 ether}(gasLimit, 1 gwei, address(0));
    }

    function test_push_permissionlessWithFee() public {
        vm.prank(owner);
        beacon.setAccess(true, 0.01 ether, feeSink, 0);
        uint256 gasLimit = beacon.minGasLimit();
        (uint256 sub, uint256 deposit, uint256 fee, uint256 total) =
            beacon.quote(gasLimit, 1 gwei, block.basefee, stranger);
        assertEq(fee, 0.01 ether);
        assertEq(total, sub + gasLimit * 1 gwei + fee);
        uint256 before = stranger.balance;
        vm.prank(stranger);
        beacon.push{value: 1 ether}(gasLimit, 1 gwei, address(0));
        assertEq(feeSink.balance, 0.01 ether);
        assertEq(before - stranger.balance, deposit + fee);
        // allow-listed pushers pay no fee
        vm.roll(block.number + 1);
        vm.prank(pusher);
        beacon.push{value: 1 ether}(gasLimit, 1 gwei, address(0));
        assertEq(feeSink.balance, 0.01 ether);
    }

    function test_push_minInterval() public {
        vm.prank(owner);
        beacon.setAccess(false, 0, address(0), 30);
        uint256 gasLimit = beacon.minGasLimit();
        vm.prank(pusher);
        beacon.push{value: 1 ether}(gasLimit, 1 gwei, address(0));
        vm.warp(block.timestamp + 29);
        vm.prank(pusher);
        vm.expectRevert(abi.encodeWithSelector(HyperCoreBeacon.TooSoon.selector, uint64(block.timestamp + 1)));
        beacon.push{value: 1 ether}(gasLimit, 1 gwei, address(0));
        vm.warp(block.timestamp + 1);
        vm.prank(pusher);
        beacon.push{value: 1 ether}(gasLimit, 1 gwei, address(0));
    }

    function test_push_revertsOnFailedRead_neverSendsPartialMessage() public {
        uint64[] memory bad = new uint64[](2);
        bad[0] = Feeds.mark(0);
        bad[1] = Feeds.mark(77); // not set in the mock: the precompile fails
        vm.prank(owner);
        beacon.setFeeds(bad);
        uint256 gasLimit = beacon.minGasLimit();
        vm.prank(pusher);
        vm.expectRevert(abi.encodeWithSelector(HC.PrecompileCallFailed.selector, HC.MARK_PX, abi.encode(uint32(77))));
        beacon.push{value: 1 ether}(gasLimit, 1 gwei, address(0));
        assertEq(inbox.ticketCount(), 0);
    }

    function test_setFeeds_validation() public {
        vm.startPrank(owner);
        uint64[] memory empty = new uint64[](0);
        vm.expectRevert(HyperCoreBeacon.BadFeeds.selector);
        beacon.setFeeds(empty);
        uint64[] memory dup = new uint64[](2);
        (dup[0], dup[1]) = (Feeds.mark(0), Feeds.mark(0));
        vm.expectRevert(HyperCoreBeacon.BadFeeds.selector);
        beacon.setFeeds(dup);
        uint64[] memory badKind = new uint64[](1);
        badKind[0] = uint64(7) << 32;
        vm.expectRevert(HyperCoreBeacon.BadFeeds.selector);
        beacon.setFeeds(badKind);
        uint64[] memory tooMany = new uint64[](33);
        for (uint256 i; i < 33; ++i) {
            tooMany[i] = Feeds.mark(uint32(i));
        }
        vm.expectRevert(HyperCoreBeacon.BadFeeds.selector);
        beacon.setFeeds(tooMany);
        vm.stopPrank();
    }

    function test_onlyOwner_and_twoStepOwnership() public {
        vm.startPrank(stranger);
        vm.expectRevert(HyperCoreBeacon.NotOwner.selector);
        beacon.setRelay(address(1));
        vm.expectRevert(HyperCoreBeacon.NotOwner.selector);
        beacon.setPusher(stranger, true);
        vm.expectRevert(HyperCoreBeacon.NotOwner.selector);
        beacon.setGasFloors(100_000, 1, 1);
        vm.stopPrank();

        vm.prank(owner);
        beacon.transferOwnership(stranger);
        assertEq(beacon.owner(), owner);
        vm.prank(pusher);
        vm.expectRevert(HyperCoreBeacon.NotOwner.selector);
        beacon.acceptOwnership();
        vm.prank(stranger);
        beacon.acceptOwnership();
        assertEq(beacon.owner(), stranger);
    }

    function test_config_validation() public {
        vm.startPrank(owner);
        vm.expectRevert(HyperCoreBeacon.BadConfig.selector);
        beacon.setRelay(address(0));
        vm.expectRevert(HyperCoreBeacon.BadConfig.selector);
        beacon.setGasFloors(20_999, 0, 1);
        vm.expectRevert(HyperCoreBeacon.BadConfig.selector);
        beacon.setGasFloors(21_000, 0, 0);
        vm.expectRevert(HyperCoreBeacon.BadConfig.selector);
        beacon.setAccess(true, 1, address(0), 0);
        vm.stopPrank();
    }

    function testFuzz_messageLength_matchesEncoding(uint8 n) public {
        n = uint8(bound(n, 1, 32));
        uint64[] memory f = new uint64[](n);
        uint64[] memory v = new uint64[](n);
        for (uint256 i; i < n; ++i) {
            f[i] = Feeds.mark(uint32(i));
        }
        vm.prank(owner);
        beacon.setFeeds(f);
        assertEq(beacon.messageLength(), abi.encodeCall(IHyperCoreRelay.update, (f, v, 0, 0)).length);
        assertEq(beacon.minGasLimit(), GAS_BASE + GAS_PER_FEED * n);
    }
}
