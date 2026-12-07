// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {IHyperCoreReader} from "../interfaces/IHyperCoreReader.sol";
import {HyperCoreRead} from "../reader/HyperCoreRead.sol";
import {HyperCoreUnits} from "../lib/HyperCoreUnits.sol";

/// @title PriceConsumerExample
/// @notice How an application consumes HyperCore prices through IHyperCoreReader: one call, an explicit age bound,
///         an explicit scaling. The same code works on HyperEVM (native), on Elysium today (relay) and on Elysium
///         with native reads, because the reader hides the backend. Not production code: a real consumer would also
///         bound the price itself (circuit breakers, deviation from a second source, etc.).
contract PriceConsumerExample {
    IHyperCoreReader public immutable reader;
    uint32 public immutable perp;
    uint8 public immutable szDecimals;
    uint256 public immutable maxAge;

    /// @param szDecimals_  the perp's size decimals (perpAssetInfo); pinned here because it is not readable through
    ///                     the relay. Monitor it off chain: Hyperliquid can change an asset's parameters.
    /// @param maxAge_      the oldest reading, in seconds, this application accepts
    constructor(IHyperCoreReader reader_, uint32 perp_, uint8 szDecimals_, uint256 maxAge_) {
        reader = reader_;
        perp = perp_;
        szDecimals = szDecimals_;
        maxAge = maxAge_;
    }

    /// @notice The perp's mark price as an 18-decimal number; reverts if the reading is older than `maxAge`.
    function price() external view returns (uint256) {
        IHyperCoreReader.Reading memory r = reader.markPx(perp);
        return HyperCoreUnits.perpPxToWad(HyperCoreRead.requireFresh(r, maxAge), szDecimals);
    }
}
