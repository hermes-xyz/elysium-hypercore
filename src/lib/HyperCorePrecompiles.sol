// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

/// @title HyperCorePrecompiles
/// @notice Addresses, ABI types and typed call helpers for the HyperCore read precompiles, exactly as HyperEVM exposes
///         them (source: Hyperliquid's L1Read.sol, attached to the "Interacting with HyperCore" page of the Hyperliquid
///         docs). The same addresses and encodings are proposed for a native implementation on Elysium
///         (docs/SPEC.md), so code written against this library is portable between the two chains.
///
///         Calling convention (differs from an ordinary contract call):
///         - The input is the raw ABI encoding of the arguments, with NO 4-byte function selector.
///         - The output is the raw ABI encoding of the result (a single word for the scalar reads).
///         - An invalid input (unknown index, malformed calldata) makes the precompile fail, and the failure consumes
///           ALL gas forwarded to the call frame. Every helper here therefore forwards a bounded amount of gas.
///         - The precompiles have no code (`extcodesize == 0`): presence cannot be detected with `code.length`; a
///           staticcall that succeeds with the expected return length is the only reliable test (see `isPresent`).
///         - Gas (HyperEVM): 2000 + 65 * (input_len + output_len).
library HyperCorePrecompiles {
    // ---------------------------------------------------------------------------------------------------------------
    // Addresses (L1Read.sol)
    // ---------------------------------------------------------------------------------------------------------------

    address internal constant POSITION = 0x0000000000000000000000000000000000000800;
    address internal constant SPOT_BALANCE = 0x0000000000000000000000000000000000000801;
    address internal constant VAULT_EQUITY = 0x0000000000000000000000000000000000000802;
    address internal constant WITHDRAWABLE = 0x0000000000000000000000000000000000000803;
    address internal constant DELEGATIONS = 0x0000000000000000000000000000000000000804;
    address internal constant DELEGATOR_SUMMARY = 0x0000000000000000000000000000000000000805;
    address internal constant MARK_PX = 0x0000000000000000000000000000000000000806;
    address internal constant ORACLE_PX = 0x0000000000000000000000000000000000000807;
    address internal constant SPOT_PX = 0x0000000000000000000000000000000000000808;
    address internal constant L1_BLOCK_NUMBER = 0x0000000000000000000000000000000000000809;
    address internal constant PERP_ASSET_INFO = 0x000000000000000000000000000000000000080a;
    address internal constant SPOT_INFO = 0x000000000000000000000000000000000000080b;
    address internal constant TOKEN_INFO = 0x000000000000000000000000000000000000080C;
    address internal constant TOKEN_SUPPLY = 0x000000000000000000000000000000000000080D;
    address internal constant BBO = 0x000000000000000000000000000000000000080e;
    address internal constant ACCOUNT_MARGIN_SUMMARY = 0x000000000000000000000000000000000000080F;
    address internal constant CORE_USER_EXISTS = 0x0000000000000000000000000000000000000810;
    address internal constant BORROW_LEND_USER_STATE = 0x0000000000000000000000000000000000000811;
    address internal constant BORROW_LEND_RESERVE_STATE = 0x0000000000000000000000000000000000000812;
    address internal constant POSITION2 = 0x0000000000000000000000000000000000000813;
    address internal constant OUTCOME_STATUS = 0x0000000000000000000000000000000000000814;

    // ---------------------------------------------------------------------------------------------------------------
    // Gas caps forwarded to a precompile call frame. A failing precompile burns everything it is given, so the caller
    // bounds the loss. HyperEVM charges 2000 + 65 * (in + out): 6,160 gas for a scalar read with a 32-byte input; the
    // caps leave a wide margin for a different (native Elysium) gas schedule.
    // ---------------------------------------------------------------------------------------------------------------

    /// @dev For reads with a one-word output (prices, block number, withdrawable, ...).
    uint256 internal constant SCALAR_GAS = 30_000;
    /// @dev For reads returning a struct or dynamic data (strings, arrays): up to ~3 KB of output on HyperEVM's schedule.
    uint256 internal constant STRUCT_GAS = 250_000;

    // ---------------------------------------------------------------------------------------------------------------
    // Output types (field names, types and order exactly as in L1Read.sol)
    // ---------------------------------------------------------------------------------------------------------------

    struct Position {
        int64 szi;
        uint64 entryNtl;
        int64 isolatedRawUsd;
        uint32 leverage;
        bool isIsolated;
    }

    struct SpotBalance {
        uint64 total;
        uint64 hold;
        uint64 entryNtl;
    }

    struct UserVaultEquity {
        uint64 equity;
        uint64 lockedUntilTimestamp;
    }

    struct Withdrawable {
        uint64 withdrawable;
    }

    struct Delegation {
        address validator;
        uint64 amount;
        uint64 lockedUntilTimestamp;
    }

    struct DelegatorSummary {
        uint64 delegated;
        uint64 undelegated;
        uint64 totalPendingWithdrawal;
        uint64 nPendingWithdrawals;
    }

    struct PerpAssetInfo {
        string coin;
        uint32 marginTableId;
        uint8 szDecimals;
        uint8 maxLeverage;
        bool onlyIsolated;
    }

    struct SpotInfo {
        string name;
        uint64[2] tokens;
    }

    struct TokenInfo {
        string name;
        uint64[] spots;
        uint64 deployerTradingFeeShare;
        address deployer;
        address evmContract;
        uint8 szDecimals;
        uint8 weiDecimals;
        int8 evmExtraWeiDecimals;
    }

    struct UserBalance {
        address user;
        uint64 balance;
    }

    struct TokenSupply {
        uint64 maxSupply;
        uint64 totalSupply;
        uint64 circulatingSupply;
        uint64 futureEmissions;
        UserBalance[] nonCirculatingUserBalances;
    }

    struct Bbo {
        uint64 bid;
        uint64 ask;
    }

    struct AccountMarginSummary {
        int64 accountValue;
        uint64 marginUsed;
        uint64 ntlPos;
        int64 rawUsd;
    }

    struct CoreUserExists {
        bool exists;
    }

    struct BasisAndValue {
        uint64 basis;
        uint64 value;
    }

    struct BorrowLendUserTokenState {
        BasisAndValue borrow;
        BasisAndValue supply;
    }

    struct BorrowLendReserveState {
        uint64 borrowYearlyRateBps;
        uint64 supplyYearlyRateBps;
        uint64 balance;
        uint64 utilizationBps;
        uint64 oraclePx;
        uint64 ltvBps;
        uint64 totalSupplied;
        uint64 totalBorrowed;
    }

    struct OutcomeStatus {
        uint8 status;
        uint64 settledValue;
        uint32 question;
    }

    /// @notice A precompile call failed (unknown index, malformed input, precompile absent) or returned an output of
    ///         an unexpected length.
    error PrecompileCallFailed(address precompile, bytes input);

    // ---------------------------------------------------------------------------------------------------------------
    // Low level
    // ---------------------------------------------------------------------------------------------------------------

    /// @notice Static-calls `precompile` with `input` and at most `gasCap` gas. Never reverts.
    function rawCall(address precompile, bytes memory input, uint256 gasCap)
        internal
        view
        returns (bool ok, bytes memory output)
    {
        (ok, output) = precompile.staticcall{gas: gasCap}(input);
    }

    /// @notice Reads a one-word output that must fit in 64 bits. `ok` is false if the call failed, returned anything
    ///         other than exactly 32 bytes, or returned a word with any of the upper 192 bits set.
    function tryReadUint64(address precompile, bytes memory input) internal view returns (bool ok, uint64 value) {
        (bool success, bytes memory out) = precompile.staticcall{gas: SCALAR_GAS}(input);
        if (!success || out.length != 32) return (false, 0);
        uint256 word = abi.decode(out, (uint256));
        if (word > type(uint64).max) return (false, 0);
        return (true, uint64(word));
    }

    function _readUint64(address precompile, bytes memory input) private view returns (uint64 value) {
        bool ok;
        (ok, value) = tryReadUint64(precompile, input);
        if (!ok) revert PrecompileCallFailed(precompile, input);
    }

    function _readStruct(address precompile, bytes memory input) private view returns (bytes memory out) {
        bool ok;
        (ok, out) = precompile.staticcall{gas: STRUCT_GAS}(input);
        if (!ok || out.length == 0) revert PrecompileCallFailed(precompile, input);
    }

    /// @notice Whether the HyperCore read precompiles are available on this chain. Tests `l1BlockNumber` (0x809): on
    ///         a chain without it the staticcall to the empty account succeeds with EMPTY return data, which is how
    ///         absence is told apart from presence (32 bytes).
    function isPresent() internal view returns (bool) {
        (bool ok,) = tryReadUint64(L1_BLOCK_NUMBER, "");
        return ok;
    }

    // ---------------------------------------------------------------------------------------------------------------
    // Scalar reads
    // ---------------------------------------------------------------------------------------------------------------

    /// @notice The HyperCore block number the reads reflect.
    function l1BlockNumber() internal view returns (uint64) {
        return _readUint64(L1_BLOCK_NUMBER, "");
    }

    /// @notice Mark price of perp `perp`, raw. Human price = raw / 10^(6 - szDecimals) (see HyperCoreUnits).
    function markPx(uint32 perp) internal view returns (uint64) {
        return _readUint64(MARK_PX, abi.encode(perp));
    }

    /// @notice Oracle price of perp `perp`, raw. Same scaling as `markPx`.
    function oraclePx(uint32 perp) internal view returns (uint64) {
        return _readUint64(ORACLE_PX, abi.encode(perp));
    }

    /// @notice Price of spot market `spot`, raw. Human price = raw / 10^(8 - base token szDecimals).
    function spotPx(uint32 spot) internal view returns (uint64) {
        return _readUint64(SPOT_PX, abi.encode(spot));
    }

    function tryMarkPx(uint32 perp) internal view returns (bool, uint64) {
        return tryReadUint64(MARK_PX, abi.encode(perp));
    }

    function tryOraclePx(uint32 perp) internal view returns (bool, uint64) {
        return tryReadUint64(ORACLE_PX, abi.encode(perp));
    }

    function trySpotPx(uint32 spot) internal view returns (bool, uint64) {
        return tryReadUint64(SPOT_PX, abi.encode(spot));
    }

    function tryL1BlockNumber() internal view returns (bool, uint64) {
        return tryReadUint64(L1_BLOCK_NUMBER, "");
    }

    // ---------------------------------------------------------------------------------------------------------------
    // Struct reads
    // ---------------------------------------------------------------------------------------------------------------

    function position(address user, uint16 perp) internal view returns (Position memory) {
        return abi.decode(_readStruct(POSITION, abi.encode(user, perp)), (Position));
    }

    function position2(address user, uint32 perp) internal view returns (Position memory) {
        return abi.decode(_readStruct(POSITION2, abi.encode(user, perp)), (Position));
    }

    function spotBalance(address user, uint64 token) internal view returns (SpotBalance memory) {
        return abi.decode(_readStruct(SPOT_BALANCE, abi.encode(user, token)), (SpotBalance));
    }

    function userVaultEquity(address user, address vault) internal view returns (UserVaultEquity memory) {
        return abi.decode(_readStruct(VAULT_EQUITY, abi.encode(user, vault)), (UserVaultEquity));
    }

    function withdrawable(address user) internal view returns (Withdrawable memory) {
        return abi.decode(_readStruct(WITHDRAWABLE, abi.encode(user)), (Withdrawable));
    }

    function delegations(address user) internal view returns (Delegation[] memory) {
        return abi.decode(_readStruct(DELEGATIONS, abi.encode(user)), (Delegation[]));
    }

    function delegatorSummary(address user) internal view returns (DelegatorSummary memory) {
        return abi.decode(_readStruct(DELEGATOR_SUMMARY, abi.encode(user)), (DelegatorSummary));
    }

    function perpAssetInfo(uint32 perp) internal view returns (PerpAssetInfo memory) {
        return abi.decode(_readStruct(PERP_ASSET_INFO, abi.encode(perp)), (PerpAssetInfo));
    }

    function spotInfo(uint32 spot) internal view returns (SpotInfo memory) {
        return abi.decode(_readStruct(SPOT_INFO, abi.encode(spot)), (SpotInfo));
    }

    function tokenInfo(uint32 token) internal view returns (TokenInfo memory) {
        return abi.decode(_readStruct(TOKEN_INFO, abi.encode(token)), (TokenInfo));
    }

    function tokenSupply(uint32 token) internal view returns (TokenSupply memory) {
        return abi.decode(_readStruct(TOKEN_SUPPLY, abi.encode(token)), (TokenSupply));
    }

    /// @notice Best bid and offer of asset `asset` (a perp index, or 10000 + spot index for spot), raw prices.
    function bbo(uint32 asset) internal view returns (Bbo memory) {
        return abi.decode(_readStruct(BBO, abi.encode(asset)), (Bbo));
    }

    function accountMarginSummary(uint32 perpDexIndex, address user)
        internal
        view
        returns (AccountMarginSummary memory)
    {
        return abi.decode(_readStruct(ACCOUNT_MARGIN_SUMMARY, abi.encode(perpDexIndex, user)), (AccountMarginSummary));
    }

    function coreUserExists(address user) internal view returns (CoreUserExists memory) {
        return abi.decode(_readStruct(CORE_USER_EXISTS, abi.encode(user)), (CoreUserExists));
    }

    function borrowLendUserState(address user, uint64 token) internal view returns (BorrowLendUserTokenState memory) {
        return abi.decode(_readStruct(BORROW_LEND_USER_STATE, abi.encode(user, token)), (BorrowLendUserTokenState));
    }

    function borrowLendReserveState(uint64 token) internal view returns (BorrowLendReserveState memory) {
        return abi.decode(_readStruct(BORROW_LEND_RESERVE_STATE, abi.encode(token)), (BorrowLendReserveState));
    }

    function outcomeStatus(uint32 outcome) internal view returns (OutcomeStatus memory) {
        return abi.decode(_readStruct(OUTCOME_STATUS, abi.encode(outcome)), (OutcomeStatus));
    }
}
