// SPDX-License-Identifier: MIT
pragma solidity 0.8.37;

import {IPoolManager} from "@uniswap/v4-core/src/interfaces/IPoolManager.sol";
import {Currency} from "@uniswap/v4-core/src/types/Currency.sol";

/// @dev STUB, not the released file. Copied from hookr-1/src/interfaces/IHookrProtocolClaims.sol.
interface IHookrProtocolClaims {
    function protocolRecipient() external view returns (address);

    function poolManager() external view returns (IPoolManager);

    function claimable(Currency currency, address account) external view returns (uint256);

    function claimTo(Currency currency, address to) external returns (uint256);
}
