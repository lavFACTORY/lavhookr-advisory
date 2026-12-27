// SPDX-License-Identifier: MIT
pragma solidity 0.8.37;

import {IPoolManager} from "@uniswap/v4-core/src/interfaces/IPoolManager.sol";
import {PoolId} from "@uniswap/v4-core/src/types/PoolId.sol";
import {HookrTypes} from "../types/HookrTypes.sol";
import {IHookrRegistry} from "./IHookrRegistry.sol";

/// @dev STUB, not the released file. Trimmed from hookr-1/src/interfaces/IHookrRoot.sol: the four functions
///      below are verbatim, the launcher and receipt surface is left out.
interface IHookrRoot {
    function poolManager() external view returns (IPoolManager);

    function registry() external view returns (IHookrRegistry);

    function poolConfig(PoolId id) external view returns (HookrTypes.PoolConfig memory);

    function bindingPool() external view returns (PoolId);
}
