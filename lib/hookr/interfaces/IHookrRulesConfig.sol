// SPDX-License-Identifier: MIT
pragma solidity 0.8.37;

import {PoolId} from "@uniswap/v4-core/src/types/PoolId.sol";
import {HookrTypes} from "../types/HookrTypes.sol";

/// @dev STUB, not the released file. Copied from hookr-1/src/interfaces/IHookrRulesConfig.sol.
interface IHookrRulesConfig {
    function config(PoolId id) external view returns (HookrTypes.RulesConfig memory);
}
