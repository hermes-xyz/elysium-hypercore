// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {IInbox} from "../../src/interfaces/IInbox.sol";
import {AddressAlias} from "../../src/lib/AddressAlias.sol";

/// @notice Minimal model of an Orbit Inbox for unit tests: the same submission-fee formula, deposit check, submission
///         cost check and refund-address aliasing as Nitro's Inbox, and it records each ticket so a test can play the
///         child chain's auto-redeem (see RetryableHarness).
contract MockInbox is IInbox {
    struct Ticket {
        address sender; // unaliased parent-chain sender; the child chain sees AddressAlias.applyL1ToL2Alias(sender)
        address to;
        uint256 l2CallValue;
        uint256 maxSubmissionCost;
        address excessFeeRefundAddress;
        address callValueRefundAddress;
        uint256 gasLimit;
        uint256 maxFeePerGas;
        uint256 deposit;
        bytes data;
    }

    Ticket[] internal _tickets;

    error InsufficientValue(uint256 expected, uint256 actual);
    error InsufficientSubmissionCost(uint256 expected, uint256 actual);

    event InboxMessageDelivered(uint256 indexed messageNum, bytes data);

    function calculateRetryableSubmissionFee(uint256 dataLength, uint256 baseFee) public view returns (uint256) {
        return (1400 + 6 * dataLength) * (baseFee == 0 ? block.basefee : baseFee);
    }

    function createRetryableTicket(
        address to,
        uint256 l2CallValue,
        uint256 maxSubmissionCost,
        address excessFeeRefundAddress,
        address callValueRefundAddress,
        uint256 gasLimit,
        uint256 maxFeePerGas,
        bytes calldata data
    ) external payable returns (uint256 messageNum) {
        uint256 required = maxSubmissionCost + l2CallValue + gasLimit * maxFeePerGas;
        if (msg.value < required) revert InsufficientValue(required, msg.value);
        uint256 fee = calculateRetryableSubmissionFee(data.length, block.basefee);
        if (maxSubmissionCost < fee) revert InsufficientSubmissionCost(fee, maxSubmissionCost);
        if (excessFeeRefundAddress.code.length != 0) {
            excessFeeRefundAddress = AddressAlias.applyL1ToL2Alias(excessFeeRefundAddress);
        }
        if (callValueRefundAddress.code.length != 0) {
            callValueRefundAddress = AddressAlias.applyL1ToL2Alias(callValueRefundAddress);
        }
        messageNum = _tickets.length;
        _tickets.push(
            Ticket(
                msg.sender,
                to,
                l2CallValue,
                maxSubmissionCost,
                excessFeeRefundAddress,
                callValueRefundAddress,
                gasLimit,
                maxFeePerGas,
                msg.value,
                data
            )
        );
        emit InboxMessageDelivered(messageNum, data);
    }

    function ticket(uint256 messageNum) external view returns (Ticket memory) {
        return _tickets[messageNum];
    }

    function ticketCount() external view returns (uint256) {
        return _tickets.length;
    }
}
