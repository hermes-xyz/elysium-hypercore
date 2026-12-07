// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {IHyperCoreReader} from "../interfaces/IHyperCoreReader.sol";
import {HyperCoreRead} from "./HyperCoreRead.sol";
import {Feeds} from "../lib/Feeds.sol";

/// @title HyperCoreReader
/// @notice Deployable reader: native HyperCore precompiles when the chain has them, a HyperCoreRelay otherwise
///         (see HyperCoreRead for the selection rules). Deploy one per chain and point applications at it; when the
///         chain enables native reads, the same deployment starts serving them with no change to the application or
///         to this contract (in Mode.Auto).
///
///         Example (Elysium today, relay backend):
///
///             IHyperCoreReader reader = IHyperCoreReader(READER);
///             IHyperCoreReader.Reading memory r = reader.markPx(0);           // BTC
///             require(block.timestamp - r.observedAt <= MAX_AGE, "stale");
///             uint256 px = HyperCoreUnits.perpPxToWad(r.value, 5);           // BTC szDecimals = 5
contract HyperCoreReader is IHyperCoreReader {
    /// @notice The relay used when the chain has no native reads (may be zero on a chain that has them).
    address public immutable relay;
    HyperCoreRead.Mode public immutable mode;

    error BadConfig();

    constructor(address relay_, HyperCoreRead.Mode mode_) {
        if (mode_ != HyperCoreRead.Mode.NativeOnly && relay_ == address(0)) revert BadConfig();
        relay = relay_;
        mode = mode_;
    }

    function markPx(uint32 perp) external view returns (Reading memory) {
        return HyperCoreRead.read(mode, relay, Feeds.mark(perp));
    }

    function oraclePx(uint32 perp) external view returns (Reading memory) {
        return HyperCoreRead.read(mode, relay, Feeds.oracle(perp));
    }

    function spotPx(uint32 spot) external view returns (Reading memory) {
        return HyperCoreRead.read(mode, relay, Feeds.spot(spot));
    }

    function l1BlockNumber() external view returns (Reading memory) {
        return HyperCoreRead.l1BlockNumber(mode, relay);
    }

    function backend() external view returns (Backend b) {
        (b,) = HyperCoreRead.backend(mode, relay);
    }
}
