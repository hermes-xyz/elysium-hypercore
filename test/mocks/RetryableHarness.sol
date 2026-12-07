// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {Test} from "forge-std/Test.sol";
import {MockInbox} from "./MockInbox.sol";
import {AddressAlias} from "../../src/lib/AddressAlias.sol";

/// @notice Plays the child chain's side of a retryable ticket recorded by MockInbox, the way ArbOS does it:
///         - no auto-redeem if maxFeePerGas < child base fee or gasLimit < 21,000 (the ticket stays redeemable);
///         - otherwise one attempt with `gasLimit` gas in total (intrinsic + calldata + execution), with msg.sender =
///           the ALIASED parent-chain sender.
///         Both chains live in the same test EVM; only the sender aliasing and the gas accounting are modelled.
abstract contract RetryableHarness is Test {
    struct Redeem {
        bool attempted;
        bool success;
        uint256 gasUsed; // intrinsic + calldata + execution, as the child chain would charge it
    }

    function _intrinsicGas(bytes memory data) internal pure returns (uint256 g) {
        g = 21_000;
        for (uint256 i; i < data.length; ++i) {
            g += data[i] == 0 ? 4 : 16;
        }
    }

    /// @dev The automatic redeem ArbOS schedules in the block that creates the ticket.
    function _autoRedeem(MockInbox inbox, uint256 messageNum, uint256 childBaseFee) internal returns (Redeem memory r) {
        MockInbox.Ticket memory t = inbox.ticket(messageNum);
        if (t.maxFeePerGas < childBaseFee || t.gasLimit < 21_000) return r;
        return _redeemWithGas(t, t.gasLimit);
    }

    /// @dev A manual redeem (ArbRetryableTx.redeem) at a later time, by anyone, with the gas it donates.
    function _manualRedeem(MockInbox inbox, uint256 messageNum, uint256 gas) internal returns (Redeem memory) {
        return _redeemWithGas(inbox.ticket(messageNum), gas);
    }

    function _redeemWithGas(MockInbox.Ticket memory t, uint256 gasLimit) private returns (Redeem memory r) {
        r.attempted = true;
        uint256 intrinsic = _intrinsicGas(t.data);
        if (gasLimit < intrinsic) return r;
        vm.prank(AddressAlias.applyL1ToL2Alias(t.sender));
        uint256 g = gasleft();
        (r.success,) = t.to.call{gas: gasLimit - intrinsic}(t.data);
        r.gasUsed = intrinsic + (g - gasleft());
    }
}
