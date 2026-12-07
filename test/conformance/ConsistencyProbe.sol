// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

/// @title ConsistencyProbe
/// @notice Executed as a contract CREATION inside eth_call (no `to`): the constructor performs several precompile
///         calls in one transaction and returns the raw results in place of runtime code. This observes exactly what a
///         contract sees within a single transaction, against any node, without deploying anything.
///
///         Returns 0x00 ++ abi.encode(bool[] ok, bytes[] outputs, uint256[] gasUsed, uint256 blockNumber,
///         uint256 timestamp). The leading zero byte keeps the returned "code" from starting with 0xEF (EIP-3541) when
///         the probe is executed in-process with CREATE (MockConformance).
contract ConsistencyProbe {
    constructor(address[] memory targets, bytes[] memory inputs, uint256 gasCap) {
        uint256 n = targets.length;
        bool[] memory oks = new bool[](n);
        bytes[] memory outs = new bytes[](n);
        uint256[] memory gasUsed = new uint256[](n);
        for (uint256 i; i < n; ++i) {
            uint256 g = gasleft();
            (oks[i], outs[i]) = targets[i].staticcall{gas: gasCap}(inputs[i]);
            gasUsed[i] = g - gasleft();
        }
        bytes memory result =
            abi.encodePacked(bytes1(0x00), abi.encode(oks, outs, gasUsed, block.number, block.timestamp));
        assembly {
            return(add(result, 0x20), mload(result))
        }
    }
}
