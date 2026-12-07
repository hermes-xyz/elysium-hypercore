// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

/// @title IHyperCoreReader
/// @notice One interface for HyperCore prices on any chain: served by native read precompiles where the chain has them
///         (HyperEVM today, Elysium once it ships them) and by a HyperCoreRelay otherwise. An application written
///         against this interface moves from the relay to native reads without a code change.
interface IHyperCoreReader {
    enum Backend {
        None,
        Native, // the chain's HyperCore read precompiles (0x0000...0800 and up)
        Relay // a HyperCoreRelay fed from HyperEVM through retryable tickets
    }

    /// @notice A value with its provenance and freshness.
    /// @param value       HyperCore's raw integer (see HyperCoreUnits for the scaling)
    /// @param l1Block     the HyperCore block number the value reflects
    /// @param observedAt  when the value was read, in seconds: for Native the current block's timestamp (the value is
    ///                    the state the chain exposes in this block); for Relay the HyperEVM timestamp of the read.
    ///                    Age = block.timestamp - observedAt.
    /// @param backend     which backend served it
    struct Reading {
        uint64 value;
        uint64 l1Block;
        uint64 observedAt;
        Backend backend;
    }

    function markPx(uint32 perp) external view returns (Reading memory);
    function oraclePx(uint32 perp) external view returns (Reading memory);
    function spotPx(uint32 spot) external view returns (Reading memory);
    /// @notice `value` and `l1Block` are both the HyperCore block number.
    function l1BlockNumber() external view returns (Reading memory);

    /// @notice The backend reads are served by right now.
    function backend() external view returns (Backend);
}
