// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

/// @title AddressAlias
/// @notice Arbitrum Nitro's parent-to-child address aliasing.
///
///         Every message an address on the parent chain sends through an Orbit chain's Inbox (a retryable ticket
///         included) executes on the child chain with `msg.sender` equal to the sender's address PLUS a fixed offset,
///         modulo 2^160. The Inbox applies it unconditionally to the sender of a retryable ticket (Nitro's
///         Inbox._deliverToBridge), so a contract on the child chain that must accept messages only from a given
///         parent-chain contract compares `msg.sender` with `applyL1ToL2Alias(thatContract)`.
///
///         Aliasing exists so that a parent-chain contract can never impersonate a child-chain account that happens to
///         have the same address (e.g. a different contract deployed by the same deployer at the same nonce).
library AddressAlias {
    uint160 internal constant OFFSET = uint160(0x1111000000000000000000000000000000001111);

    function applyL1ToL2Alias(address parentAddress) internal pure returns (address) {
        unchecked {
            return address(uint160(parentAddress) + OFFSET);
        }
    }

    function undoL1ToL2Alias(address childAddress) internal pure returns (address) {
        unchecked {
            return address(uint160(childAddress) - OFFSET);
        }
    }
}
