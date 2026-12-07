// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {HyperCoreConformance} from "./HyperCoreConformance.sol";
import {HyperCorePrecompiles as HC} from "../../src/lib/HyperCorePrecompiles.sol";
import {MockHyperCoreInstaller as Mock} from "../mocks/MockHyperCore.sol";

/// @title MockConformance
/// @notice Runs the conformance suite in-process against MockHyperCore, seeded with the HyperEVM mainnet golden
///         vectors' values. It checks the SUITE (every requirement can pass, and the failure paths are exercised), not an
///         implementation. Runs in CI.
contract MockConformanceTest is HyperCoreConformance {
    function setUp() public {
        Mock.install();
        Mock.l1Base(1_249_311_458);
        // values from test/conformance/vectors/hyperevm-mainnet.json (BTC, ETH, HYPE perps; HYPE/USDC spot)
        Mock.mark(0, 475_530);
        Mock.oracle(0, 475_670);
        Mock.mark(1, 144_930);
        Mock.oracle(1, 144_990);
        Mock.mark(159, 577_230);
        Mock.oracle(159, 577_153);
        Mock.spot(107, 57_702_000);
        Mock.blob(HC.PERP_ASSET_INFO, 0, abi.encode(HC.PerpAssetInfo("BTC", 56, 5, 40, false)));
        Mock.blob(HC.PERP_ASSET_INFO, 1, abi.encode(HC.PerpAssetInfo("ETH", 55, 4, 25, false)));
        Mock.blob(HC.PERP_ASSET_INFO, 159, abi.encode(HC.PerpAssetInfo("HYPE", 52, 2, 10, false)));
        Mock.blob(HC.SPOT_INFO, 107, abi.encode(HC.SpotInfo("@107", [uint64(150), uint64(0)])));
        uint64[] memory spots = new uint64[](1);
        spots[0] = 107;
        Mock.blob(HC.TOKEN_INFO, 150, abi.encode(HC.TokenInfo("HYPE", spots, 0, address(0), address(0), 2, 8, 0)));
        Mock.blob(HC.BBO, 0, abi.encode(HC.Bbo(475_490, 475_500)));
        Mock.blob(HC.BBO, 1, abi.encode(HC.Bbo(144_920, 144_940)));
        Mock.blob(HC.BBO, 159, abi.encode(HC.Bbo(577_200, 577_260)));
    }

    function _available() internal pure override returns (bool, string memory) {
        return (true, "");
    }

    function _call(address target, bytes memory input) internal view override returns (bool, bytes memory) {
        return target.staticcall{gas: 1_000_000}(input);
    }

    function _callAt(address target, bytes memory input, uint256) internal view override returns (bool, bytes memory) {
        return target.staticcall{gas: 1_000_000}(input);
    }

    function _probe(bytes memory initCode) internal override returns (bytes memory) {
        address a;
        assembly {
            a := create(0, add(initCode, 0x20), mload(initCode))
        }
        require(a != address(0), "probe deployment failed");
        return a.code;
    }

    function _blockNumber() internal view override returns (uint256) {
        return block.number;
    }

    function _wait(uint256 ms) internal override {
        vm.roll(block.number + 1 + ms / 1000);
        vm.warp(block.timestamp + 1 + ms / 1000);
    }

    function _referenceL1Block() internal view override returns (bool, uint64) {
        // The mock is its own reference: lag 0.
        return (true, uint64(abi.decode(_mockL1(), (uint256))));
    }

    function _mockL1() internal view returns (bytes memory out) {
        (, out) = HC.L1_BLOCK_NUMBER.staticcall("");
    }
}
