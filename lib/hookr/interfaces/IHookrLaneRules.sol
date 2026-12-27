// SPDX-License-Identifier: MIT
pragma solidity 0.8.37;

import {PoolId} from "@uniswap/v4-core/src/types/PoolId.sol";

/// @dev STUB, not the released file. Trimmed from hookr-1/src/interfaces/IHookrLaneRules.sol: the getter
///      the advisory reads, verbatim.
interface IHookrLaneRules {
    function recaptureMode(PoolId id) external view returns (uint256);
}
