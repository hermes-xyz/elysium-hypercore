// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

/// @title IInbox
/// @notice The subset of an Arbitrum Orbit chain's Inbox (deployed on its PARENT chain) used to create retryable
///         tickets. For Elysium the parent chain is HyperEVM and the deposit is paid in HYPE (msg.value).
interface IInbox {
    /// @notice (1400 + 6 * dataLength) * (baseFee == 0 ? block.basefee : baseFee), in parent-chain wei.
    function calculateRetryableSubmissionFee(uint256 dataLength, uint256 baseFee) external view returns (uint256);

    /// @notice Creates a retryable ticket: `to.call{value: l2CallValue}(data)` on the child chain with `gasLimit` gas at
    ///         up to `maxFeePerGas`. Requires msg.value >= maxSubmissionCost + l2CallValue + gasLimit * maxFeePerGas.
    ///         Refund addresses that are contracts on the parent chain are aliased by the Inbox.
    /// @return messageNum The sequence number of the message in the bridge's delayed inbox. The child-chain ticket id
    ///         is derived from it off chain (it is the hash of the submit-retryable transaction; see docs/OPERATING.md).
    function createRetryableTicket(
        address to,
        uint256 l2CallValue,
        uint256 maxSubmissionCost,
        address excessFeeRefundAddress,
        address callValueRefundAddress,
        uint256 gasLimit,
        uint256 maxFeePerGas,
        bytes calldata data
    ) external payable returns (uint256 messageNum);
}
