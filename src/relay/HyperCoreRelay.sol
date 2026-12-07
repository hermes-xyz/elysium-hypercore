// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {IHyperCoreRelay} from "../interfaces/IHyperCoreRelay.sol";
import {AddressAlias} from "../lib/AddressAlias.sol";
import {Feeds} from "../lib/Feeds.sol";

/// @title HyperCoreRelay
/// @notice Child-chain (Elysium) store of HyperCore readings sent by a HyperCoreBeacon on HyperEVM through the Orbit
///         Inbox as retryable tickets.
///
///         Trust model. The relay accepts writes from exactly one address: the beacon's ALIASED address (Nitro adds
///         0x1111000000000000000000000000000000001111 to the address of the parent-chain contract that created the
///         ticket). The beacon reads every value from HyperEVM's precompiles inside the pushing transaction, so the
///         party that pays for a push chooses only WHEN a reading is taken, never WHAT it says. The relay is therefore
///         exactly as trustworthy as (a) HyperEVM's precompiles, (b) the beacon's code and configuration and (c) the
///         Orbit bridge.
///
///         Never revert on data. A retryable ticket whose auto-redeem reverts is NOT discarded: it stays redeemable by
///         anyone for the retryable lifetime (one week by default). A relay that reverted on, say, an out-of-order
///         reading would leave that reading in a ticket that someone could redeem later, at a moment of their
///         choosing. This relay therefore reverts only for an unauthorised caller or a malformed message (neither can
///         come from the beacon) and otherwise SKIPS what it does not store, with an event saying why. Every honest
///         ticket is consumed by its first redeem attempt.
///
///         Ordering. Retryables are created in order on the parent chain but their redeems are not guaranteed to
///         land in that order (a failed auto-redeem can be redeemed manually later). Per feed, a reading is stored
///         only if it is strictly newer (HyperCore block) and not older (read time) than the newest stored one, so
///         the stored sequence of each feed is monotonic in both `l1Block` and `readAt`.
///
///         History. Each feed keeps its last `capacity` readings in a ring. Reading `i` of a feed lives in ring slot
///         `i % capacity`; after the ring has wrapped once, each new reading overwrites a non-zero slot, which costs
///         5,000 gas instead of the 22,100 of a fresh slot (EIP-2929/3529 pricing): see docs/COSTS.md. `firstAfter`
///         answers "which was the first reading taken after time t", which a settlement or dispute flow can rely on as
///         long as the ring still retains the reading before it (`provablyFirst`).
///
///         Freshness. The relay does not decide what is too old: consumers compare `block.timestamp` with `readAt`
///         (or `l1Block` with their own bound) for their own risk model. The relay only skips readings that are in
///         the future (clock skew beyond `maxFutureDrift`) or, if `maxDelay` is set, that arrived too long after they
///         were read.
contract HyperCoreRelay is IHyperCoreRelay {
    /// @notice The beacon contract on the parent chain (HyperEVM), unaliased.
    address public immutable beacon;
    /// @notice The only accepted `msg.sender` of `update`: AddressAlias.applyL1ToL2Alias(beacon).
    address public immutable sender;
    /// @notice Readings kept per feed.
    uint256 public immutable capacity;
    /// @notice A message that arrives more than this many seconds after it was read is skipped (0: never skipped).
    uint64 public immutable maxDelay;
    /// @notice A message whose read time is more than this many seconds ahead of this chain's clock is skipped.
    uint64 public immutable maxFutureDrift;

    uint256 public constant MAX_CAPACITY = 1 << 24;

    struct Message {
        uint64 l1Block;
        uint64 readAt;
        uint64 arrivedAt;
    }

    mapping(uint64 feed => uint256) private _count;
    mapping(uint64 feed => mapping(uint256 slot => Reading)) private _ring;
    Message private _last;

    error NotSender(address caller);
    error LengthMismatch();
    error BadConfig();
    error NotRetained(uint64 feed, uint256 index);

    /// @param beacon_          the HyperCoreBeacon address on the parent chain
    /// @param capacity_        readings kept per feed (1 .. MAX_CAPACITY)
    /// @param maxDelay_        skip messages that arrive more than this many seconds after their read (0: off)
    /// @param maxFutureDrift_  tolerated clock skew between the two chains, in seconds
    constructor(address beacon_, uint256 capacity_, uint64 maxDelay_, uint64 maxFutureDrift_) {
        if (beacon_ == address(0) || capacity_ == 0 || capacity_ > MAX_CAPACITY) revert BadConfig();
        beacon = beacon_;
        sender = AddressAlias.applyL1ToL2Alias(beacon_);
        capacity = capacity_;
        maxDelay = maxDelay_;
        maxFutureDrift = maxFutureDrift_;
    }

    // ---------------------------------------------------------------------------------------------------------------
    // Write
    // ---------------------------------------------------------------------------------------------------------------

    /// @inheritdoc IHyperCoreRelay
    function update(uint64[] calldata feeds, uint64[] calldata values, uint64 l1Block, uint64 readAt) external {
        if (msg.sender != sender) revert NotSender(msg.sender);
        if (feeds.length != values.length) revert LengthMismatch();

        // Message-level checks: skip the whole message, never revert (see the contract notes).
        if (uint256(readAt) > block.timestamp + maxFutureDrift) {
            emit MessageSkipped(l1Block, readAt, SkipReason.Future);
            return;
        }
        if (maxDelay != 0 && block.timestamp > uint256(readAt) + maxDelay) {
            emit MessageSkipped(l1Block, readAt, SkipReason.Late);
            return;
        }

        uint64 arrivedAt = uint64(block.timestamp);
        uint256 cap = capacity;
        bool stored;
        for (uint256 i; i < feeds.length; ++i) {
            uint64 feed = feeds[i];
            uint64 value = values[i];
            if (!Feeds.isValid(feed)) {
                emit ReadingSkipped(feed, l1Block, readAt, SkipReason.BadFeed);
                continue;
            }
            if (value == 0) {
                emit ReadingSkipped(feed, l1Block, readAt, SkipReason.Zero);
                continue;
            }
            uint256 n = _count[feed];
            if (n != 0) {
                Reading storage last = _ring[feed][(n - 1) % cap];
                if (l1Block <= last.l1Block || readAt < last.readAt) {
                    emit ReadingSkipped(feed, l1Block, readAt, SkipReason.Stale);
                    continue;
                }
            }
            _ring[feed][n % cap] = Reading(value, l1Block, readAt, arrivedAt);
            _count[feed] = n + 1;
            emit ReadingStored(feed, value, l1Block, readAt, n);
            stored = true;
        }
        if (stored && l1Block > _last.l1Block) _last = Message(l1Block, readAt, arrivedAt);
    }

    // ---------------------------------------------------------------------------------------------------------------
    // Views
    // ---------------------------------------------------------------------------------------------------------------

    /// @inheritdoc IHyperCoreRelay
    function latest(uint64 feed) external view returns (Reading memory r) {
        uint256 n = _count[feed];
        if (n != 0) r = _ring[feed][(n - 1) % capacity];
    }

    /// @inheritdoc IHyperCoreRelay
    function count(uint64 feed) external view returns (uint256) {
        return _count[feed];
    }

    /// @inheritdoc IHyperCoreRelay
    function oldestRetained(uint64 feed) public view returns (uint256) {
        uint256 n = _count[feed];
        return n > capacity ? n - capacity : 0;
    }

    /// @inheritdoc IHyperCoreRelay
    function at(uint64 feed, uint256 index) external view returns (Reading memory) {
        uint256 n = _count[feed];
        if (index >= n || index < oldestRetained(feed)) revert NotRetained(feed, index);
        return _ring[feed][index % capacity];
    }

    /// @inheritdoc IHyperCoreRelay
    function firstAfter(uint64 feed, uint64 t)
        external
        view
        returns (bool found, bool provablyFirst, uint256 index, Reading memory reading)
    {
        uint256 n = _count[feed];
        uint256 oldest = oldestRetained(feed);
        uint256 cap = capacity;
        // readAt is non-decreasing in the index (update enforces it): binary search for the first readAt > t.
        uint256 lo = oldest;
        uint256 hi = n;
        while (lo < hi) {
            uint256 mid = (lo + hi) >> 1;
            if (_ring[feed][mid % cap].readAt > t) hi = mid;
            else lo = mid + 1;
        }
        if (lo == n) return (false, false, 0, reading);
        found = true;
        index = lo;
        reading = _ring[feed][lo % cap];
        // Reading lo - 1 is retained (so, by the search, it has readAt <= t), or lo is the very first reading.
        provablyFirst = lo == 0 || lo > oldest;
    }

    /// @inheritdoc IHyperCoreRelay
    function latestMessage() external view returns (uint64 l1Block, uint64 readAt, uint64 arrivedAt) {
        Message memory m = _last;
        return (m.l1Block, m.readAt, m.arrivedAt);
    }
}
