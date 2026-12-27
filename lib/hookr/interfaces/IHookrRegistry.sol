// SPDX-License-Identifier: MIT
pragma solidity 0.8.37;

import {HookrTypes} from "../types/HookrTypes.sol";

/// @dev STUB, not the released file. Trimmed from hookr-1/src/interfaces/IHookrRegistry.sol: the enums,
///      the Admission struct and the three functions below are verbatim, the rest of the registry surface
///      and its inheritance from IHookrFactoryRegistry are left out.
interface IHookrRegistry {
    enum Kind {
        RULES,
        ADVISORY,
        GATE
    }

    enum QuoteBadge {
        NONE,
        NATIVE,
        CATALOG,
        CLASS,
        UNREVIEWED
    }

    struct Admission {
        Kind kind;
        address implementation;
        bytes32 codeHash;
        bytes32 schemaHash;
        HookrTypes.Caps caps;
        uint32 gasLimit;
        uint8 phaseMask;
        bool feeOnly;
        bool failOpen;
    }

    function isRoot(address root) external view returns (bool);

    function admission(address root, address implementation) external view returns (Admission memory);

    function badgeForQuote(address asset) external view returns (QuoteBadge);
}
