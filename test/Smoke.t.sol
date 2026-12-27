// SPDX-License-Identifier: MIT
pragma solidity 0.8.37;

// Deliberately no forge-std: this project vendors no dependency, so nothing here can drift from what was
// reviewed. A failed require is the failure, and forge prints the reason.

import {PoolId} from "@uniswap/v4-core/src/types/PoolId.sol";
import {LavVaultAdvisory} from "../src/LavVaultAdvisory.sol";
import {LavHookrSpigot, ILavFactory} from "../src/LavHookrSpigot.sol";
import {IHookrRegistry} from "hookr/interfaces/IHookrRegistry.sol";

contract MockWeth {
    receive() external payable {}

    function deposit() external payable {}

    function transfer(address, uint256) external pure returns (bool) {
        return true;
    }

    function balanceOf(address) external pure returns (uint256) {
        return 0;
    }
}

contract MockLavFactory {
    address public constant protocolTreasury = address(0xFEE);

    function CREATION_FEE() external pure returns (uint256) {
        return 0.002 ether;
    }

    function isVault(address) external pure returns (bool) {
        return false;
    }

    function createVault(address, address) external payable returns (address) {
        revert("not needed for the compile check");
    }
}

contract MockRegistry {}

contract Smoke {
    function test_constructs_and_derives_the_same_claim_account() external {
        MockWeth weth = new MockWeth();
        MockLavFactory factory = new MockLavFactory();
        MockRegistry registry = new MockRegistry();

        LavHookrSpigot spigot = new LavHookrSpigot(ILavFactory(address(factory)), address(weth), address(0));
        LavVaultAdvisory advisory = new LavVaultAdvisory(IHookrRegistry(address(registry)), address(spigot));

        require(advisory.MIN_ADVISORY_GAS_LIMIT() == 180_000, "gas floor is not 180000");
        require(advisory.PHASES() == 3, "phases are not BEFORE_SWAP | AFTER_SWAP");
        require(advisory.MAX_QUOTE_TAKE_PIPS() == 50_000, "max take is not 50000");
        require(advisory.MIN_HOOKR_SHARE_BPS() == 2_000, "hookr floor is not 2000");
        require(
            advisory.configSchemaHash()
                == keccak256(
                    "LavVaultAdvisoryConfig(uint24 buyTakePips,uint24 sellTakePips,uint16 vaultShareBps,address opsWallet)"
                ),
            "schema hash"
        );
        require(spigot.CALLER_TIP_BPS() == 50, "caller tip is not 50");
        require(spigot.advisory() == address(0), "advisory should be unpinned at deploy");
        require(spigot.accountInitCodeHash() != bytes32(0), "init code hash");

        // The two sides must derive the same CREATE2 address for (root, id), or quote takes would accrue
        // at an address no one can deploy, let alone claim.
        address root = address(0xA11CE);
        PoolId[2] memory ids = [PoolId.wrap(bytes32(uint256(1))), PoolId.wrap(keccak256("pool"))];
        for (uint256 i; i < ids.length; ++i) {
            address fromAdvisory = advisory.spigotOf(root, ids[i]);
            address fromSpigot = spigot.spigotOf(root, ids[i]);
            require(fromAdvisory == fromSpigot, "spigotOf disagrees between the two contracts");
            require(fromAdvisory != address(0), "spigotOf is zero");
        }
    }
}
