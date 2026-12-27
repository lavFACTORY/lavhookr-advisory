// SPDX-License-Identifier: MIT
pragma solidity 0.8.37;

import {PoolKey} from "@uniswap/v4-core/src/types/PoolKey.sol";
import {PoolId} from "@uniswap/v4-core/src/types/PoolId.sol";
import {HookrTypes} from "../types/HookrTypes.sol";

/// @dev STUB, not the released file. Copied from hookr-1/src/interfaces/IHookrAdvisory.sol, comments cut.
interface IHookrAdvisory {
    function configSchemaHash() external pure returns (bytes32);

    function bind(PoolKey calldata key, HookrTypes.PoolConfig calldata config, bytes calldata data)
        external
        returns (bytes32 configHash);

    function beforeAddLiquidity(PoolId id, address sender) external view returns (bool);

    function beforeSwap(HookrTypes.SwapContext calldata context) external view returns (HookrTypes.Advice memory);

    function afterSwap(HookrTypes.SwapContext calldata context, int128 amount0, int128 amount1)
        external
        view
        returns (HookrTypes.Advice memory);
}
