// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

/// @title IHyperCoreRelay
/// @notice The child-chain (Elysium) side of the relay: HyperCore readings taken on HyperEVM by a beacon contract and
///         delivered through Orbit retryable tickets.
interface IHyperCoreRelay {
    /// @notice One stored reading of one feed. Packed in a single storage slot.
    /// @param value      HyperCore's raw integer (see HyperCoreUnits for the scaling)
    /// @param l1Block    the HyperCore block number the value reflects (precompile 0x809 at read time)
    /// @param readAt     the HyperEVM block timestamp of the read (seconds)
    /// @param arrivedAt  the child-chain block timestamp at which the reading was stored (seconds)
    struct Reading {
        uint64 value;
        uint64 l1Block;
        uint64 readAt;
        uint64 arrivedAt;
    }

    /// @notice Why a message or a single reading was not stored. A relay never reverts on data it was given by its
    ///         beacon (see HyperCoreRelay.update): it records what it skipped and why.
    enum SkipReason {
        None,
        Stale, // not newer than the stored reading (out-of-order delivery, or a duplicate)
        Future, // readAt is ahead of the child chain's clock by more than maxFutureDrift
        Late, // arrived more than maxDelay after it was read (e.g. a ticket redeemed by hand, long after)
        Zero, // the value is zero (no price)
        BadFeed // malformed feed id
    }

    event ReadingStored(uint64 indexed feed, uint64 value, uint64 l1Block, uint64 readAt, uint256 index);
    event ReadingSkipped(uint64 indexed feed, uint64 l1Block, uint64 readAt, SkipReason reason);
    event MessageSkipped(uint64 l1Block, uint64 readAt, SkipReason reason);

    /// @notice Stores a batch of readings taken together at HyperCore block `l1Block` and HyperEVM time `readAt`.
    ///         Callable only by the beacon's aliased address.
    function update(uint64[] calldata feeds, uint64[] calldata values, uint64 l1Block, uint64 readAt) external;

    /// @notice The beacon on the parent chain (unaliased) and the only accepted `msg.sender` (its alias).
    function beacon() external view returns (address);
    function sender() external view returns (address);

    /// @notice How many readings of each feed the ring keeps.
    function capacity() external view returns (uint256);

    /// @notice The newest stored reading of `feed` (all zero if none).
    function latest(uint64 feed) external view returns (Reading memory);

    /// @notice How many readings of `feed` were ever stored (the next reading gets this index).
    function count(uint64 feed) external view returns (uint256);

    /// @notice Reading number `index` of `feed`. Reverts unless `index` is still retained by the ring.
    function at(uint64 feed, uint256 index) external view returns (Reading memory);

    /// @notice The oldest index of `feed` still retained (`count` if none).
    function oldestRetained(uint64 feed) external view returns (uint256);

    /// @notice The first retained reading of `feed` with `readAt > t`.
    /// @return found          whether such a reading is retained
    /// @return provablyFirst  whether it is provably the first such reading ever stored (it is reading 0, or the reading
    ///                        before it is still retained, and therefore has readAt <= t). False when the ring has
    ///                        already evicted the readings that could have been earlier.
    /// @return index          its index
    /// @return reading        the reading
    function firstAfter(uint64 feed, uint64 t)
        external
        view
        returns (bool found, bool provablyFirst, uint256 index, Reading memory reading);

    /// @notice The HyperCore block and read time of the newest message stored (any feed).
    function latestMessage() external view returns (uint64 l1Block, uint64 readAt, uint64 arrivedAt);
}
