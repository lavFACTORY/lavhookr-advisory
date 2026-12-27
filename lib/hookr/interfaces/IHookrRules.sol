// SPDX-License-Identifier: MIT
pragma solidity 0.8.37;

import {Currency} from "@uniswap/v4-core/src/types/Currency.sol";

/// @dev STUB, not the released file. Trimmed from hookr-1/src/interfaces/IHookrRules.sol: these three are
///      verbatim, the bind, swap, settlement and invariant surface is left out.
interface IHookrRules {
    function configSchemaHash() external pure returns (bytes32);

    function claimable(Currency currency, address beneficiary) external view returns (uint256);

    function claimTo(Currency currency, address to) external returns (uint256);
}
