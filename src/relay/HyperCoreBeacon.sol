// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {IInbox} from "../interfaces/IInbox.sol";
import {IHyperCoreRelay} from "../interfaces/IHyperCoreRelay.sol";
import {HyperCorePrecompiles} from "../lib/HyperCorePrecompiles.sol";
import {Feeds} from "../lib/Feeds.sol";

/// @title HyperCoreBeacon
/// @notice Parent-chain (HyperEVM) half of the relay. `push` reads a configured list of HyperCore feeds (mark, oracle
///         or spot prices) and the HyperCore block number through HyperEVM's read precompiles, in the same
///         transaction, and sends them to a HyperCoreRelay on the child chain (Elysium) as ONE retryable ticket through
///         the child chain's Inbox.
///
///         What a pusher controls. Only the moment of the read and the fee parameters of the ticket. The values come
///         from the precompiles inside `push`; a pusher cannot alter them, and the relay accepts writes only from this
///         contract's aliased address.
///
///         Gas floors. A push must request at least `minGasLimit()` child gas and `minMaxFeePerGas` per gas. If the
///         ticket's auto-redeem ran out of gas (or its fee cap were below the child base fee) the ticket would stay
///         redeemable for a week and its holder could choose when to land it. The floors make the honest path the
///         only cheap one: set `gasBase` and `gasPerFeed` from the relay's measured worst case (every slot written
///         for the first time, see docs/COSTS.md) plus a margin, and `minMaxFeePerGas` well above the child chain's
///         usual base fee. The fee floor cannot GUARANTEE an auto-redeem (the child base fee can spike above any
///         number); the relay's optional `maxDelay` and the consumers' own age checks cover that residual case.
///
///         Access. Either an allow-list of pushers (`isPusher`), or permissionless (`permissionless == true`), in
///         which case callers not on the allow-list pay `pushFee` to `feeRecipient` on top of the ticket's cost, and
///         `minInterval` bounds how often a reading can be taken. The interval matters for the relay's history: a
///         ring of `capacity` readings covers at least `capacity * minInterval` seconds, so nobody can flush the
///         history faster than that.
///
///         Deposit. The Inbox requires msg.value >= submission + gasLimit * maxFeePerGas. The beacon forwards exactly
///         that amount and returns any excess to the caller on HyperEVM, so no unexpected balance is created on the
///         child chain. Unused child gas and the unused part of the fee cap are refunded on the CHILD chain to
///         `refundTo` (the Inbox aliases it if it is a contract on HyperEVM).
contract HyperCoreBeacon {
    using Feeds for uint64;

    uint256 public constant MAX_FEEDS = 32;

    /// @notice The child chain's Inbox on this (parent) chain.
    IInbox public immutable inbox;

    address public owner;
    address public pendingOwner;
    /// @notice The HyperCoreRelay on the child chain.
    address public relay;

    uint64[] private _feeds;
    /// @notice minGasLimit() = gasBase + gasPerFeed * feeds().length
    uint256 public gasBase;
    uint256 public gasPerFeed;
    uint256 public minMaxFeePerGas;

    bool public permissionless;
    mapping(address => bool) public isPusher;
    uint256 public pushFee;
    address public feeRecipient;
    uint64 public minInterval;
    uint64 public lastPushAt;

    event Pushed(
        uint256 indexed messageNum,
        address indexed pusher,
        uint64 l1Block,
        uint64 readAt,
        uint64[] feeds,
        uint64[] values,
        uint256 submissionCost
    );
    event FeedsSet(uint64[] feeds);
    event RelaySet(address relay);
    event GasFloorsSet(uint256 gasBase, uint256 gasPerFeed, uint256 minMaxFeePerGas);
    event AccessSet(bool permissionless, uint256 pushFee, address feeRecipient, uint64 minInterval);
    event PusherSet(address indexed pusher, bool allowed);
    event OwnershipTransferStarted(address indexed from, address indexed to);
    event OwnershipTransferred(address indexed from, address indexed to);

    error NotOwner();
    error NotPusher(address caller);
    error TooSoon(uint64 nextAllowedAt);
    error GasTooLow(uint256 gasLimit, uint256 minGasLimit, uint256 maxFeePerGas, uint256 minMaxFeePerGas);
    error InsufficientValue(uint256 required, uint256 provided);
    error BadFeeds();
    error BadConfig();
    error RefundFailed();

    modifier onlyOwner() {
        if (msg.sender != owner) revert NotOwner();
        _;
    }

    constructor(
        IInbox inbox_,
        address relay_,
        address owner_,
        uint64[] memory feeds_,
        uint256 gasBase_,
        uint256 gasPerFeed_,
        uint256 minMaxFeePerGas_
    ) {
        if (address(inbox_) == address(0) || owner_ == address(0)) revert BadConfig();
        inbox = inbox_;
        owner = owner_;
        emit OwnershipTransferred(address(0), owner_);
        _setRelay(relay_);
        _setFeeds(feeds_);
        _setGasFloors(gasBase_, gasPerFeed_, minMaxFeePerGas_);
    }

    // ---------------------------------------------------------------------------------------------------------------
    // Push
    // ---------------------------------------------------------------------------------------------------------------

    /// @notice Reads the feeds now and sends them to the relay in one retryable ticket.
    /// @param gasLimit      child-chain gas for the relay's `update` (>= minGasLimit())
    /// @param maxFeePerGas  child-chain fee cap per gas (>= minMaxFeePerGas); should sit above the child base fee
    /// @param refundTo      receives, on the CHILD chain, the unused gas and fee-cap refunds (aliased by the Inbox if
    ///                      it is a contract here)
    /// @return messageNum   the Inbox's message number (identifies the ticket; see docs/OPERATING.md)
    function push(uint256 gasLimit, uint256 maxFeePerGas, address refundTo)
        external
        payable
        returns (uint256 messageNum)
    {
        uint256 fee = _authorize(gasLimit, maxFeePerGas);
        (uint64[] memory feeds_, uint64[] memory values, uint64 l1Block) = read();
        uint64 readAt = uint64(block.timestamp);
        bytes memory data = abi.encodeCall(IHyperCoreRelay.update, (feeds_, values, l1Block, readAt));
        uint256 submission;
        (messageNum, submission) =
            _createTicket(data, gasLimit, maxFeePerGas, fee, refundTo == address(0) ? msg.sender : refundTo);
        emit Pushed(messageNum, msg.sender, l1Block, readAt, feeds_, values, submission);
    }

    /// @dev Access, rate and gas-floor checks; records the push time. Returns the push fee owed by the caller.
    function _authorize(uint256 gasLimit, uint256 maxFeePerGas) private returns (uint256 fee) {
        bool listed = isPusher[msg.sender];
        if (!listed && !permissionless) revert NotPusher(msg.sender);
        uint64 last = lastPushAt;
        if (last != 0 && block.timestamp < uint256(last) + minInterval) revert TooSoon(last + minInterval);
        uint256 minGas = minGasLimit();
        if (gasLimit < minGas || maxFeePerGas < minMaxFeePerGas) {
            revert GasTooLow(gasLimit, minGas, maxFeePerGas, minMaxFeePerGas);
        }
        lastPushAt = uint64(block.timestamp);
        fee = listed ? 0 : pushFee;
    }

    /// @dev Parameters of one ticket (kept in memory to stay within the legacy code generator's stack limit).
    struct Ticket {
        bytes data;
        uint256 submission;
        uint256 deposit;
        uint256 gasLimit;
        uint256 maxFeePerGas;
        address refundTo;
    }

    /// @dev Creates the ticket with exactly the deposit the Inbox requires, pays the push fee and returns the rest.
    function _createTicket(bytes memory data, uint256 gasLimit, uint256 maxFeePerGas, uint256 fee, address refundTo)
        private
        returns (uint256 messageNum, uint256 submission)
    {
        // The Inbox checks maxSubmissionCost against this same formula at this block's base fee.
        submission = inbox.calculateRetryableSubmissionFee(data.length, block.basefee);
        uint256 deposit = submission + gasLimit * maxFeePerGas;
        if (msg.value < deposit + fee) revert InsufficientValue(deposit + fee, msg.value);
        messageNum = _submit(Ticket(data, submission, deposit, gasLimit, maxFeePerGas, refundTo));
        if (fee != 0) _send(feeRecipient, fee);
        uint256 excess = msg.value - deposit - fee;
        if (excess != 0) _send(msg.sender, excess);
    }

    function _submit(Ticket memory t) private returns (uint256) {
        return inbox.createRetryableTicket{value: t.deposit}(
            relay, 0, t.submission, t.refundTo, t.refundTo, t.gasLimit, t.maxFeePerGas, t.data
        );
    }

    // ---------------------------------------------------------------------------------------------------------------
    // Views
    // ---------------------------------------------------------------------------------------------------------------

    /// @notice The configured feeds, their current raw values and the HyperCore block, as this chain sees them now.
    ///         Reverts if any precompile call fails (an invalid index is a configuration error: a partial message is
    ///         never sent).
    function read() public view returns (uint64[] memory feeds_, uint64[] memory values, uint64 l1Block) {
        feeds_ = _feeds;
        values = new uint64[](feeds_.length);
        for (uint256 i; i < feeds_.length; ++i) {
            address pc = feeds_[i].precompileOf();
            bytes memory input = abi.encode(feeds_[i].indexOf());
            (bool ok, uint64 v) = HyperCorePrecompiles.tryReadUint64(pc, input);
            if (!ok) revert HyperCorePrecompiles.PrecompileCallFailed(pc, input);
            values[i] = v;
        }
        l1Block = HyperCorePrecompiles.l1BlockNumber();
    }

    function feeds() external view returns (uint64[] memory) {
        return _feeds;
    }

    /// @notice The least child gas a push may request.
    function minGasLimit() public view returns (uint256) {
        return gasBase + gasPerFeed * _feeds.length;
    }

    /// @notice Length in bytes of the relay calldata a push sends (it only depends on the number of feeds).
    function messageLength() public view returns (uint256) {
        // selector + 4 head words + 2 arrays (length word + one word per element)
        return 4 + 32 * 4 + 2 * 32 * (1 + _feeds.length);
    }

    /// @notice What a push costs in msg.value at parent base fee `parentBaseFee` (pass the base fee you expect at
    ///         inclusion, with a margin: eth_call commonly evaluates block.basefee as 0).
    function quote(uint256 gasLimit, uint256 maxFeePerGas, uint256 parentBaseFee, address caller)
        external
        view
        returns (uint256 submission, uint256 deposit, uint256 fee, uint256 total)
    {
        submission = inbox.calculateRetryableSubmissionFee(messageLength(), parentBaseFee);
        deposit = submission + gasLimit * maxFeePerGas;
        fee = isPusher[caller] ? 0 : pushFee;
        total = deposit + fee;
    }

    // ---------------------------------------------------------------------------------------------------------------
    // Configuration (owner). None of it can change a value that is relayed, only which feeds and how.
    // ---------------------------------------------------------------------------------------------------------------

    function setRelay(address relay_) external onlyOwner {
        _setRelay(relay_);
    }

    function setFeeds(uint64[] calldata feeds_) external onlyOwner {
        _setFeeds(feeds_);
    }

    function setGasFloors(uint256 gasBase_, uint256 gasPerFeed_, uint256 minMaxFeePerGas_) external onlyOwner {
        _setGasFloors(gasBase_, gasPerFeed_, minMaxFeePerGas_);
    }

    function setAccess(bool permissionless_, uint256 pushFee_, address feeRecipient_, uint64 minInterval_)
        external
        onlyOwner
    {
        if (pushFee_ != 0 && feeRecipient_ == address(0)) revert BadConfig();
        permissionless = permissionless_;
        pushFee = pushFee_;
        feeRecipient = feeRecipient_;
        minInterval = minInterval_;
        emit AccessSet(permissionless_, pushFee_, feeRecipient_, minInterval_);
    }

    function setPusher(address pusher, bool allowed) external onlyOwner {
        isPusher[pusher] = allowed;
        emit PusherSet(pusher, allowed);
    }

    function transferOwnership(address to) external onlyOwner {
        pendingOwner = to;
        emit OwnershipTransferStarted(owner, to);
    }

    function acceptOwnership() external {
        if (msg.sender != pendingOwner) revert NotOwner();
        emit OwnershipTransferred(owner, msg.sender);
        owner = msg.sender;
        pendingOwner = address(0);
    }

    // ---------------------------------------------------------------------------------------------------------------

    function _setRelay(address relay_) private {
        if (relay_ == address(0)) revert BadConfig();
        relay = relay_;
        emit RelaySet(relay_);
    }

    function _setFeeds(uint64[] memory feeds_) private {
        uint256 n = feeds_.length;
        if (n == 0 || n > MAX_FEEDS) revert BadFeeds();
        for (uint256 i; i < n; ++i) {
            if (!feeds_[i].isValid()) revert BadFeeds();
            for (uint256 j; j < i; ++j) {
                if (feeds_[j] == feeds_[i]) revert BadFeeds();
            }
        }
        _feeds = feeds_;
        emit FeedsSet(feeds_);
    }

    function _setGasFloors(uint256 gasBase_, uint256 gasPerFeed_, uint256 minMaxFeePerGas_) private {
        if (gasBase_ < 21_000 || minMaxFeePerGas_ == 0) revert BadConfig();
        gasBase = gasBase_;
        gasPerFeed = gasPerFeed_;
        minMaxFeePerGas = minMaxFeePerGas_;
        emit GasFloorsSet(gasBase_, gasPerFeed_, minMaxFeePerGas_);
    }

    function _send(address to, uint256 amount) private {
        (bool ok,) = to.call{value: amount}("");
        if (!ok) revert RefundFailed();
    }
}
