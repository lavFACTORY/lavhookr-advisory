// SPDX-License-Identifier: MIT
pragma solidity 0.8.37;

import {Currency} from "./Currency.sol";
import {IHooks} from "../interfaces/IHooks.sol";

// STUB, not the released file. Field names, types and order match the released PoolKey.
struct PoolKey {
    Currency currency0;
    Currency currency1;
    uint24 fee;
    int24 tickSpacing;
    IHooks hooks;
}
