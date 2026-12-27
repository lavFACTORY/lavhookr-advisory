// SPDX-License-Identifier: MIT
pragma solidity 0.8.37;

import {Currency} from "@uniswap/v4-core/src/types/Currency.sol";
import {PoolId} from "@uniswap/v4-core/src/types/PoolId.sol";

/// @dev STUB, not the released file. Local stand-in for hookr-1/src/types/HookrTypes.sol, trimmed to what
///      LavVaultAdvisory and LavHookrSpigot name. The two constants, RULES_CONFIG_SCHEMA and the four
///      structs are copied verbatim from the released declarations, field names, types and order included.
library HookrTypes {
    uint8 internal constant BEFORE_SWAP = 1;
    uint8 internal constant AFTER_SWAP = 2;

    bytes32 internal constant RULES_CONFIG_SCHEMA = keccak256(
        "RulesConfig(uint40 guardEndBlock,uint24 maxFeePips,uint24 snipeTaxPips,uint24 snipeFloorPips,uint16 snipeDecaySeconds,uint16 dynamicFeeSens,uint16 burnBps,uint16 lpBps,uint16 potBps,uint16 royaltyBps,uint16 protocolShareBps,uint32 potEveryNBuys,uint128 maxBuyQuoteAmount,uint128 potMinBuyQuote,address royaltyTo,address integrator)"
    );

    struct Caps {
        uint24 maxLpFeePips;
        uint24 maxQuoteTakePips;
        uint16 maxSubjectTakeBps;
    }

    struct PoolConfig {
        Currency subject;
        Currency quote;
        address rules;
        address advisory;
        address liquidityOwner;
        uint24 baseLpFeePips;
        Caps caps;
        uint32 rulesGasLimit;
        uint32 advisoryGasLimit;
        uint8 advisoryPhases;
        bool advisoryFailOpen;
        bytes32 policyId;
    }

    struct RulesConfig {
        uint40 guardEndBlock;
        uint24 maxFeePips;
        uint24 snipeTaxPips;
        uint24 snipeFloorPips;
        uint16 snipeDecaySeconds;
        uint16 dynamicFeeSens;
        uint16 burnBps;
        uint16 lpBps;
        uint16 potBps;
        uint16 royaltyBps;
        uint16 protocolShareBps;
        uint32 potEveryNBuys;
        uint128 maxBuyQuoteAmount;
        uint128 potMinBuyQuote;
        address royaltyTo;
        address integrator;
    }

    struct SwapContext {
        PoolId id;
        address sender;
        address payer;
        address beneficiary;
        Currency subject;
        Currency quote;
        bool authenticated;
        bool isBuy;
        bool exactInput;
        bool zeroForOne;
        int256 amountSpecified;
        uint160 sqrtPriceLimitX96;
        uint24 baseLpFeePips;
    }

    struct Advice {
        uint24 lpFeeSurchargePips;
        uint24 quoteTakePips;
        address recipient;
        bool reject;
    }
}
