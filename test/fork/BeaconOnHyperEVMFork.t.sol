// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {Test} from "forge-std/Test.sol";
import {HyperCoreBeacon} from "../../src/relay/HyperCoreBeacon.sol";
import {IInbox} from "../../src/interfaces/IInbox.sol";
import {Feeds} from "../../src/lib/Feeds.sol";
import {MockHyperCoreInstaller as Mock} from "../mocks/MockHyperCore.sol";

interface IInboxView {
    function allowListEnabled() external view returns (bool);
    function bridge() external view returns (address);
}

/// @title BeaconOnHyperEVMFork
/// @notice Runs HyperCoreBeacon.push against the REAL Elysium Inbox on a local fork of HyperEVM, to measure the
///         parent-chain side of a push (beacon + Inbox + Bridge) with production contracts. Nothing is broadcast.
///         Foundry's EVM has no HyperCore precompiles, so they are mocked on the fork.
///
///             HYPEREVM_RPC=https://rpc.hyperliquid.xyz/evm forge test --match-contract BeaconOnHyperEVMFork -vv
///
///         ELYSIUM_INBOX overrides the Inbox address (default: Elysium's Inbox on HyperEVM as read from chain;
///         check it against Kinetiq's published deployment).
contract BeaconOnHyperEVMForkTest is Test {
    address internal constant DEFAULT_INBOX = 0xce59f8B65ad41C9DAE4c07A0571a39824bD92cff;

    function test_push_throughRealInbox() public {
        string memory url = vm.envOr("HYPEREVM_RPC", string(""));
        if (bytes(url).length == 0) {
            vm.skip(true, "set HYPEREVM_RPC to run against a fork of HyperEVM");
            return;
        }
        vm.createSelectFork(url);
        IInbox inbox = IInbox(vm.envOr("ELYSIUM_INBOX", DEFAULT_INBOX));
        assertGt(address(inbox).code.length, 0, "no Inbox at that address");
        assertFalse(IInboxView(address(inbox)).allowListEnabled(), "Inbox allow-list is on");

        Mock.install();
        Mock.l1Base(1_249_311_000);
        uint64[] memory feeds = new uint64[](6);
        for (uint32 i; i < 6; ++i) {
            Mock.mark(i, 100_000 + i);
            feeds[i] = Feeds.mark(i);
        }
        address owner = makeAddr("owner");
        address pusher = makeAddr("pusher");
        HyperCoreBeacon beacon =
            new HyperCoreBeacon(inbox, makeAddr("relay-on-elysium"), owner, feeds, 60_000, 65_000, 0.01 gwei);
        vm.prank(owner);
        beacon.setPusher(pusher, true);
        vm.deal(pusher, 10 ether);

        uint256 baseFee = block.basefee;
        assertEq(
            inbox.calculateRetryableSubmissionFee(beacon.messageLength(), baseFee),
            (1400 + 6 * beacon.messageLength()) * baseFee
        );
        uint256 gasLimit = beacon.minGasLimit();
        uint256 maxFee = 1 gwei;
        (uint256 sub, uint256 deposit,,) = beacon.quote(gasLimit, maxFee, baseFee, pusher);

        uint256 before = pusher.balance;
        vm.prank(pusher);
        uint256 g = gasleft();
        uint256 msgNum = beacon.push{value: deposit * 2}(gasLimit, maxFee, address(0));
        uint256 used = g - gasleft();

        assertGt(msgNum, 0);
        assertEq(before - pusher.balance, deposit, "deposit forwarded exactly, excess returned");
        emit log_named_uint("parent base fee (wei)", baseFee);
        emit log_named_uint("message length (bytes)", beacon.messageLength());
        emit log_named_uint("submission fee (wei)", sub);
        emit log_named_uint("deposit = submission + gasLimit * maxFeePerGas (wei)", deposit);
        emit log_named_uint("parent execution gas of push(), 6 feeds", used);
        emit log_named_uint("delayed message number", msgNum);
    }
}
