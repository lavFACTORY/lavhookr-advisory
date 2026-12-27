// SPDX-License-Identifier: MIT
pragma solidity 0.8.37;

import {BenchBase, BenchToken, IBenchVault} from "./GasBenchmark.t.sol";
import {LavHookrSpigot} from "../src/LavHookrSpigot.sol";
import {PoolKey} from "@uniswap/v4-core/src/types/PoolKey.sol";
import {PoolId, PoolIdLibrary} from "@uniswap/v4-core/src/types/PoolId.sol";
import {Currency} from "@uniswap/v4-core/src/types/Currency.sol";
import {IHooks} from "@uniswap/v4-core/src/interfaces/IHooks.sol";
import {HookrTypes} from "hookr/types/HookrTypes.sol";

interface VmRegression {
    function deal(address who, uint256 newBalance) external;
    function etch(address target, bytes calldata code) external;
    function mockCallRevert(address target, bytes calldata data, bytes calldata revertData) external;
    function clearMockedCalls() external;
    function prank(address msgSender) external;
}

interface ISync {
    function syncYield() external;
}

/// @dev Regression tests for the 2026-12-27 audit: one pool has one vault, the quote's decimals, the ops wallet,
///      and a vault leg that cannot hold back the other payouts.
contract Regression is BenchBase {
    using PoolIdLibrary for PoolKey;

    VmRegression internal constant VMR = VmRegression(0x7109709ECfa91a80626fF3989D68f67F5b1DD12D);
    address internal constant STRANGER = address(0xBAD);
    uint256 internal constant FEE = 0.002 ether;

    // PULL_AMOUNT split at 20% Hookr, 0.5% tip, 50/50
    uint256 internal constant HOOKR_PART = 200e6;
    uint256 internal constant TIP_PART = 4e6;
    uint256 internal constant HALF = 398e6;

    function _open(address subj, address q, uint24 fee, bytes memory data) internal returns (PoolId id) {
        PoolKey memory key;
        HookrTypes.PoolConfig memory pc;
        (key, pc, id) = _prepare(subj, q, fee);
        root.bind(key, pc, data);
    }

    function _prepare(address subj, address q, uint24 fee)
        internal
        returns (PoolKey memory key, HookrTypes.PoolConfig memory pc, PoolId id)
    {
        key = PoolKey(Currency.wrap(q), Currency.wrap(subj), fee, 60, IHooks(address(root)));
        id = key.toId();
        pc = _poolConfig(LAUNCHER);
        pc.subject = Currency.wrap(subj);
        pc.quote = Currency.wrap(q);
        root.setPoolConfig(id, pc);
    }

    function _split(address ops) internal pure returns (bytes memory) {
        return abi.encode(TAKE_PIPS, TAKE_PIPS, uint16(5_000), ops);
    }

    function _expectBindRevert(address subj, address q, bytes memory data, string memory reason) internal {
        (PoolKey memory key, HookrTypes.PoolConfig memory pc,) = _prepare(subj, q, 77);
        try root.bind(key, pc, data) {
            revert("bind accepted");
        } catch Error(string memory r) {
            require(keccak256(bytes(r)) == keccak256(bytes(reason)), r);
        }
    }

    // ---- one pool, one vault ----

    function test_noMethodTakesAVaultAddress() external {
        (bool ok,) = address(spigot).call(
            abi.encodeWithSignature("bindExistingVault(address,bytes32,address)", address(root), idA, address(1))
        );
        require(!ok, "bindExistingVault still answers");
    }

    function test_vaultCannotBeReplaced() external {
        address first = spigot.deployVaultForPool{value: FEE}(address(root), idA);
        VMR.deal(STRANGER, FEE);
        VMR.prank(STRANGER);
        try spigot.deployVaultForPool{value: FEE}(address(root), idA) {
            revert("vault replaced");
        } catch (bytes memory r) {
            require(bytes4(r) == LavHookrSpigot.VaultAlreadyDeployed.selector, "wrong error");
        }
        spigot.pull(address(root), idA);
        require(spigot.vaultOf(address(root), idA) == first, "vault changed");
        require(first != spigot.vaultOf(address(root), idD), "two pools share a vault");
    }

    // A stranger who deploys first gains nothing: same token pair, and the ops wallet owns the vault.
    function test_strangerDeployGivesTheSameVaultSetup() external {
        VMR.deal(STRANGER, FEE);
        VMR.prank(STRANGER);
        IBenchVault v = IBenchVault(spigot.deployVaultForPool{value: FEE}(address(root), idA));
        require(v.owner() == OPS_WALLET, "owner");
        require(v.stakingToken() == address(subject) && v.yieldToken() == address(quote), "tokens");
    }

    // ---- bind ----

    function test_bindQuoteDecimals() external {
        BenchToken q19 = new BenchToken("Q19", "Q19", 19);
        _expectBindRevert(address(subject), address(q19), _split(OPS_WALLET), "Yield decimals > 18");
        _expectBindRevert(address(subject), address(q19), "", "Yield decimals > 18");
        _open(address(subject), address(new BenchToken("Q18", "Q18", 18)), 78, _split(OPS_WALLET));
    }

    function test_bindOpsWalletTokens() external {
        _expectBindRevert(address(subject), address(quote), _split(address(quote)), "Invalid opsWallet");
        _expectBindRevert(address(subject), address(quote), _split(address(subject)), "Invalid opsWallet");
        _expectBindRevert(address(subject), address(0), _split(address(subject)), "Invalid opsWallet");
    }

    // Native quote: no decimals read, and an unset wallet is not mistaken for the zero-address quote.
    function test_bindNativeQuote() external {
        _open(address(subject), address(0), 79, "");
        _open(address(subject), address(0), 80, _split(OPS_WALLET));
    }

    // ---- the vault leg ----

    function _checkPaid(uint256 hookr0, uint256 tip0, uint256 ops0) internal view {
        require(quote.balanceOf(PROTOCOL_RECIPIENT) - hookr0 == HOOKR_PART, "hookr share");
        require(quote.balanceOf(address(this)) - tip0 == TIP_PART, "keeper tip");
        require(quote.balanceOf(OPS_WALLET) - ops0 == HALF, "ops share");
    }

    function _pullAndCheckPaid() internal {
        uint256 h = quote.balanceOf(PROTOCOL_RECIPIENT);
        uint256 t = quote.balanceOf(address(this));
        uint256 o = quote.balanceOf(OPS_WALLET);
        require(spigot.pull(address(root), idD) == PULL_AMOUNT, "pulled");
        _checkPaid(h, t, o);
    }

    function test_vaultTransferRefused_accruesAndIsSwept() external {
        address vault = spigot.vaultOf(address(root), idD);
        Currency q = Currency.wrap(address(quote));
        VMR.mockCallRevert(address(quote), abi.encodeWithSignature("transfer(address,uint256)", vault), "blocked");
        _pullAndCheckPaid();
        require(spigot.owed(q, vault) == HALF, "vault share not owed");
        require(quote.balanceOf(address(spigot)) == HALF, "owed not backed");

        VMR.prank(STRANGER);
        try spigot.sweepOwed(q, vault, STRANGER) {
            revert("stranger redirected the vault share");
        } catch {}

        VMR.clearMockedCalls();
        uint256 before = IBenchVault(vault).totalYieldDistributed();
        VMR.prank(STRANGER);
        require(spigot.sweepOwed(q, vault, vault) == HALF, "sweep");
        ISync(vault).syncYield();
        require(IBenchVault(vault).totalYieldDistributed() - before == HALF, "not streamed");
        require(quote.balanceOf(address(spigot)) == 0 && spigot.owed(q, vault) == 0, "residue");
    }

    function test_syncYieldReverts_yieldWaitsInVault() external {
        address vault = spigot.vaultOf(address(root), idD);
        VMR.mockCallRevert(vault, abi.encodeWithSignature("syncYield()"), "down");
        _pullAndCheckPaid();
        // delivered, so it must not be owed as well
        require(spigot.owed(Currency.wrap(address(quote)), vault) == 0, "paid twice");
        require(quote.balanceOf(address(spigot)) == 0, "residue");
        VMR.clearMockedCalls();
        uint256 before = IBenchVault(vault).totalYieldDistributed();
        ISync(vault).syncYield();
        require(IBenchVault(vault).totalYieldDistributed() - before == HALF, "not streamed");
    }

    function test_syncYieldBurnsAllGas_othersPaid() external {
        VMR.etch(spigot.vaultOf(address(root), idD), hex"5b5f56"); // JUMPDEST PUSH0 JUMP: loops until out of gas
        _pullAndCheckPaid();
    }

    function test_nativePool_wethRefused_accruesWeth() external {
        PoolId id = _open(address(subject), address(0), 81, _split(OPS_WALLET));
        address vault = spigot.deployVaultForPool{value: FEE}(address(root), id);
        VMR.deal(address(rules), 1 ether);
        rules.accrue(advisory.spigotOf(address(root), id), Currency.wrap(address(0)), 1 ether);
        VMR.mockCallRevert(address(weth), abi.encodeWithSignature("transfer(address,uint256)", vault), "blocked");
        uint256 float0 = spigot.creationFloat();
        spigot.pull(address(root), id);
        require(PROTOCOL_RECIPIENT.balance == 0.2 ether && OPS_WALLET.balance == 0.398 ether, "eth shares");
        require(spigot.owed(Currency.wrap(address(weth)), vault) == 0.398 ether, "weth not owed");
        require(weth.balanceOf(address(spigot)) == 0.398 ether, "weth not backed");
        require(address(spigot).balance == float0 && spigot.creationFloat() == float0, "float touched");
    }

    // A starved call reverts whole; it cannot push the vault share into the fallback.
    function testFuzz_starvedPullNeverDefers(uint256 gasLimit) external {
        gasLimit = 50_000 + gasLimit % 1_000_000;
        address vault = spigot.vaultOf(address(root), idD);
        uint256 before = IBenchVault(vault).totalYieldDistributed();
        (bool ok,) = address(spigot).call{gas: gasLimit}(abi.encodeCall(spigot.pull, (address(root), idD)));
        require(spigot.owed(Currency.wrap(address(quote)), vault) == 0, "forced into owed");
        require(IBenchVault(vault).totalYieldDistributed() - before == (ok ? HALF : 0), "forced deferral");
    }

    function testFuzz_conservation(uint96 a, bool refuse) external {
        uint256 extra = uint256(a);
        address vault = spigot.vaultOf(address(root), idD);
        quote.mint(address(rules), extra);
        rules.accrue(advisory.spigotOf(address(root), idD), Currency.wrap(address(quote)), extra);
        uint256 total = PULL_AMOUNT + extra;
        uint256 before = _sum(vault);
        if (refuse) {
            VMR.mockCallRevert(address(quote), abi.encodeWithSignature("transfer(address,uint256)", vault), "");
        }
        require(spigot.pull(address(root), idD) == total, "pulled");
        uint256 due = spigot.owed(Currency.wrap(address(quote)), vault);
        require(quote.balanceOf(address(spigot)) == due && (due != 0) == refuse, "owed backing");
        require(_sum(vault) + due - before == total, "not conserved");
    }

    function _sum(address vault) internal view returns (uint256) {
        return quote.balanceOf(PROTOCOL_RECIPIENT) + quote.balanceOf(address(this)) + quote.balanceOf(OPS_WALLET)
            + quote.balanceOf(vault) + quote.balanceOf(factory.protocolTreasury());
    }
}
