// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

/// @title HyperCoreUnits
/// @notice Conversions from HyperCore's raw integer prices to 18-decimal fixed point ("wad").
///
///         HyperCore prices are integers whose implied decimals depend on the asset's SIZE decimals (`szDecimals`,
///         from `perpAssetInfo` for a perp and from the base token's `tokenInfo` for a spot market):
///
///             perp price  = raw / 10^(6 - szDecimals)        (MAX_DECIMALS = 6 for perps)
///             spot price  = raw / 10^(8 - baseSzDecimals)    (MAX_DECIMALS = 8 for spot)
///
///         Example (HyperEVM mainnet, recorded in test/conformance/vectors): BTC is perp 0 with szDecimals 5, so a raw
///         mark price of 475500 is 475500 / 10^1 = 47550.0 USD.
///
///         The scaling depends on `szDecimals`, which is an asset parameter, not a constant: read it on chain
///         (`perpAssetInfo`) or pin it per market at deployment time and re-check it in monitoring.
library HyperCoreUnits {
    uint8 internal constant PERP_MAX_DECIMALS = 6;
    uint8 internal constant SPOT_MAX_DECIMALS = 8;

    error BadSzDecimals(uint8 szDecimals, uint8 maxDecimals);

    /// @notice A perp price (mark or oracle) as an 18-decimal number: raw * 10^(18 - (6 - szDecimals)).
    function perpPxToWad(uint64 raw, uint8 szDecimals) internal pure returns (uint256) {
        if (szDecimals > PERP_MAX_DECIMALS) revert BadSzDecimals(szDecimals, PERP_MAX_DECIMALS);
        return uint256(raw) * 10 ** (18 - PERP_MAX_DECIMALS + szDecimals);
    }

    /// @notice A spot price as an 18-decimal number: raw * 10^(18 - (8 - baseSzDecimals)).
    function spotPxToWad(uint64 raw, uint8 baseSzDecimals) internal pure returns (uint256) {
        if (baseSzDecimals > SPOT_MAX_DECIMALS) revert BadSzDecimals(baseSzDecimals, SPOT_MAX_DECIMALS);
        return uint256(raw) * 10 ** (18 - SPOT_MAX_DECIMALS + baseSzDecimals);
    }

    /// @notice The number of decimals of a raw perp price: 6 - szDecimals.
    function perpPxDecimals(uint8 szDecimals) internal pure returns (uint8) {
        if (szDecimals > PERP_MAX_DECIMALS) revert BadSzDecimals(szDecimals, PERP_MAX_DECIMALS);
        return PERP_MAX_DECIMALS - szDecimals;
    }

    /// @notice The number of decimals of a raw spot price: 8 - baseSzDecimals.
    function spotPxDecimals(uint8 baseSzDecimals) internal pure returns (uint8) {
        if (baseSzDecimals > SPOT_MAX_DECIMALS) revert BadSzDecimals(baseSzDecimals, SPOT_MAX_DECIMALS);
        return SPOT_MAX_DECIMALS - baseSzDecimals;
    }
}
