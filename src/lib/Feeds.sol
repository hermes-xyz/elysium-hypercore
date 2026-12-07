// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {HyperCorePrecompiles} from "./HyperCorePrecompiles.sol";

/// @title Feeds
/// @notice A feed is one relayed HyperCore scalar, identified by a 64-bit id: the kind in bits 32..39 and the
///         HyperCore index (perp index or spot index) in bits 0..31.
///
///             feedId = uint64(kind) << 32 | index
///
///         Example: the BTC mark price (perp 0) is feed 0x1_0000_0000; the HYPE/USDC spot price (spot 107) is feed
///         0x3_0000_006b.
library Feeds {
    uint8 internal constant MARK = 1; // markPx(perp)   -> precompile 0x806
    uint8 internal constant ORACLE = 2; // oraclePx(perp) -> precompile 0x807
    uint8 internal constant SPOT = 3; // spotPx(spot)   -> precompile 0x808

    error BadFeed(uint64 feed);

    function id(uint8 kind, uint32 index) internal pure returns (uint64) {
        return (uint64(kind) << 32) | uint64(index);
    }

    function mark(uint32 perp) internal pure returns (uint64) {
        return id(MARK, perp);
    }

    function oracle(uint32 perp) internal pure returns (uint64) {
        return id(ORACLE, perp);
    }

    function spot(uint32 spotIndex) internal pure returns (uint64) {
        return id(SPOT, spotIndex);
    }

    function kindOf(uint64 feed) internal pure returns (uint8) {
        return uint8(feed >> 32);
    }

    function indexOf(uint64 feed) internal pure returns (uint32) {
        return uint32(feed);
    }

    /// @notice Whether `feed` is well formed: a known kind and nothing above bit 39.
    function isValid(uint64 feed) internal pure returns (bool) {
        uint8 kind = kindOf(feed);
        return feed >> 40 == 0 && kind >= MARK && kind <= SPOT;
    }

    /// @notice The precompile that serves `feed`.
    function precompileOf(uint64 feed) internal pure returns (address) {
        uint8 kind = kindOf(feed);
        if (feed >> 40 != 0) revert BadFeed(feed);
        if (kind == MARK) return HyperCorePrecompiles.MARK_PX;
        if (kind == ORACLE) return HyperCorePrecompiles.ORACLE_PX;
        if (kind == SPOT) return HyperCorePrecompiles.SPOT_PX;
        revert BadFeed(feed);
    }
}
