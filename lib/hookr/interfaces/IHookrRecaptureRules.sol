// SPDX-License-Identifier: MIT
pragma solidity 0.8.37;

import {PoolId} from "@uniswap/v4-core/src/types/PoolId.sol";

/// @dev STUB, not the released file. Trimmed from hookr-1/src/interfaces/IHookrRecaptureRules.sol: two
///      getters out of about forty, verbatim. The released interface also inherits IHookrLaneRules and
///      IHookrRecaptureEvents and serves the whole recapture surface.
interface IHookrRecaptureRules {
    function protocolShareFloor() external view returns (uint16);

    function minimumFee(PoolId id) external view returns (uint16);
}
