// SPDX-License-Identifier: MIT
pragma solidity 0.8.37;

/// @dev STUB, not the released file. Trimmed from hookr-1/src/interfaces/IHookrLanes.sol: the getter the
///      advisory reads, verbatim, without the event and switch surface.
interface IHookrLanes {
    function activeLaneOf(address root)
        external
        view
        returns (address executor, bytes32 codeHash, uint32 gasCap, uint16 partnerBps);
}
