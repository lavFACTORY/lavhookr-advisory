// SPDX-License-Identifier: MIT
pragma solidity 0.8.37;

// Hookr take-path proof on a fork of the NEW hook: pools opened through HookrLauncher with arb recapture on and
// two different protocolShareBps (the 2,000 floor and 3,000 above it), all four swap quadrants plus the launch
// dev buy, the advisory take summed from FeesAllocated events, the lane executor paying the normal take, the
// frozen Hookr share paid to rules.protocolRecipient() at pull time, a native-quote pool that holds its vault
// share before deployVaultForPool, and the mutant that keeps the take failing the same check.
//
// Run: forge test --match-contract TakePathFork -vv

import {PoolKey} from "@uniswap/v4-core/src/types/PoolKey.sol";
import {PoolId, PoolIdLibrary} from "@uniswap/v4-core/src/types/PoolId.sol";
import {Currency} from "@uniswap/v4-core/src/types/Currency.sol";
import {IHooks} from "@uniswap/v4-core/src/interfaces/IHooks.sol";
import {HookrTypes} from "hookr/types/HookrTypes.sol";
import {IHookrRegistry} from "hookr/interfaces/IHookrRegistry.sol";
import {IHookrProtocolClaims} from "hookr/interfaces/IHookrProtocolClaims.sol";
import {IHookrRulesConfig} from "hookr/interfaces/IHookrRulesConfig.sol";
import {LavVaultAdvisoryMutant} from "./mutant/LavVaultAdvisoryMutant.sol";
import {LavVaultAdvisory} from "../src/LavVaultAdvisory.sol";
import {LavHookrSpigot, ILavFactory} from "../src/LavHookrSpigot.sol";

struct VmLog {
    bytes32[] topics;
    bytes data;
    address emitter;
}

interface TakeVm {
    function createSelectFork(string calldata urlOrAlias, uint256 blockNumber) external returns (uint256);
    function prank(address msgSender) external;
    function warp(uint256 newTimestamp) external;
    function deal(address who, uint256 newBalance) external;
    function recordLogs() external;
    function getRecordedLogs() external returns (VmLog[] memory);
}

interface IRegistryAdminTake {
    function owner() external view returns (address);
    function delay() external view returns (uint48);
    function queue(bytes32 kind, bytes calldata arguments) external returns (bytes32 operation);
    function admit(address root, IHookrRegistry.Admission calldata a) external;
}

interface IERC20Take {
    function balanceOf(address) external view returns (uint256);
    function transfer(address to, uint256 amount) external returns (bool);
    function transferFrom(address from, address to, uint256 amount) external returns (bool);
    function approve(address spender, uint256 amount) external returns (bool);
    function mint(address to, uint256 amount) external;
    function deposit() external payable;
}

struct SwapParamsTake {
    bool zeroForOne;
    int256 amountSpecified;
    uint160 sqrtPriceLimitX96;
}

interface IPoolManagerTake {
    function unlock(bytes calldata data) external returns (bytes memory);
    function swap(PoolKey calldata key, SwapParamsTake calldata params, bytes calldata hookData)
        external
        returns (int256 delta);
    function sync(Currency currency) external;
    function settle() external payable returns (uint256 paid);
    function take(Currency currency, address to, uint256 amount) external;
}

library TakeTypes {
    struct DevBuy {
        uint8 member;
        uint128 quoteIn;
        uint128 minSubjectOut;
        uint32 lockBlocks;
    }

    struct Token {
        address existing;
        string name;
        string symbol;
        uint256 supply;
        bytes32 salt;
    }

    struct RecaptureConfig {
        bool on;
        uint16 traderBps;
        uint16 lpBps;
        uint32 period;
        uint16 maxPrizeBps;
        uint16 potReleaseBps;
        uint128 minBuyQuote;
        uint32 releaseBlocks;
    }

    struct Member {
        Currency quote;
        int24 tickSpacing;
        uint160 sqrtPriceX96;
        int24 tickLower;
        int24 tickUpper;
        uint128 liquidity;
        uint128 amount0Max;
        uint128 amount1Max;
        HookrTypes.PoolConfig config;
        HookrTypes.RulesConfig rules;
        RecaptureConfig recapture;
    }
}

interface ILauncherTake {
    function launchWithBuy(
        TakeTypes.Token calldata token,
        address rootAddress,
        TakeTypes.Member[] calldata members,
        bytes[] calldata advisoryConfigs,
        TakeTypes.DevBuy calldata buy,
        uint256 deadline
    ) external payable returns (bytes32 familyId, address subject, uint256 subjectOut);

    function launchAdvised(
        TakeTypes.Token calldata token,
        address rootAddress,
        TakeTypes.Member[] calldata members,
        bytes[] calldata advisoryConfigs,
        uint256 deadline
    ) external payable returns (bytes32 familyId, address subject);
}

contract TakeToken {
    string public name = "Take Subject";
    string public symbol = "TSUBJ";
    uint8 public decimals = 18;
    mapping(address => uint256) public balanceOf;
    mapping(address => mapping(address => uint256)) public allowance;

    function mint(address to, uint256 amount) external {
        balanceOf[to] += amount;
    }

    function approve(address spender, uint256 amount) external returns (bool) {
        allowance[msg.sender][spender] = amount;
        return true;
    }

    function transfer(address to, uint256 amount) external returns (bool) {
        require(balanceOf[msg.sender] >= amount, "balance");
        balanceOf[msg.sender] -= amount;
        balanceOf[to] += amount;
        return true;
    }

    function transferFrom(address from, address to, uint256 amount) external returns (bool) {
        require(balanceOf[from] >= amount, "balance");
        require(allowance[from][msg.sender] >= amount, "allowance");
        allowance[from][msg.sender] -= amount;
        balanceOf[from] -= amount;
        balanceOf[to] += amount;
        return true;
    }
}

contract TakePathFork {
    using PoolIdLibrary for PoolKey;

    TakeVm internal constant VM = TakeVm(0x7109709ECfa91a80626fF3989D68f67F5b1DD12D);

    address internal constant REGISTRY = 0x90f222e7D3b96f19b9aF8e6e7f0Fbd7Be3E988Ea;
    address internal constant ROOT = 0x00004004AaA5c629D5Db816C0F82a150d8B37ffF;
    address internal constant RULES = 0x9A6Eb6b062a04DF4D2Ae75e43Caf1D32691046CD;
    address internal constant LAUNCHER = 0xf5987762da0bd735716fbC71Ec3fC16F9FF33435;
    address internal constant LAV_FACTORY = 0x262d4d478eFe72Eb1731310a4f7A252644aA4B5F;
    address internal constant WETH = 0x0Bd7D308f8E1639FAb988df18A8011f41EAcAD73;
    address internal constant POOL_MANAGER = 0x8366a39CC670B4001A1121B8F6A443A643e40951;

    uint256 internal constant FORK_BLOCK = 150742120;
    uint160 internal constant SQRT_1 = 79228162514264337593543950336;
    uint160 internal constant MIN_LIMIT = 4295128740;
    uint160 internal constant MAX_LIMIT = 1461446703485210103287273052203988822378723970341;

    bytes32 internal constant FEES_ALLOCATED_TOPIC =
        keccak256("FeesAllocated(bytes32,address,uint256,uint256,uint256,address,uint256)");

    address internal constant OPS = address(0xA0F5);
    address internal constant EXECUTOR = 0xBc7254072e5aCf85F5fe47CD85c890b769A3335f;
    address internal constant PROTOCOL_RECIPIENT = 0x2242F7FC75606500503075f29ea8cDA684EfB4a9;

    LavHookrSpigot internal spigot;
    LavVaultAdvisory internal advisory;
    TakeToken internal subject;

    function setUp() public {
        VM.createSelectFork("robinhood", FORK_BLOCK);

        spigot = new LavHookrSpigot(ILavFactory(LAV_FACTORY), WETH, address(0));
        advisory = new LavVaultAdvisory(IHookrRegistry(REGISTRY), address(spigot));
        spigot.setAdvisory(address(advisory));
        _admit(address(advisory));

        subject = new TakeToken();
        subject.mint(address(this), 1e27);
        IERC20Take(address(subject)).approve(LAUNCHER, type(uint256).max);
        IERC20Take(WETH).approve(LAUNCHER, type(uint256).max);

        VM.deal(address(this), 5e24);
        IERC20Take(WETH).deposit{value: 3e24}();
    }

    function _admit(address a) internal {
        IRegistryAdminTake reg = IRegistryAdminTake(REGISTRY);
        address owner = reg.owner();
        uint48 delay = reg.delay();
        IHookrRegistry.Admission memory adm = IHookrRegistry.Admission({
            kind: IHookrRegistry.Kind.ADVISORY,
            implementation: a,
            codeHash: a.codehash,
            schemaHash: LavVaultAdvisory(a).configSchemaHash(),
            caps: HookrTypes.Caps({maxLpFeePips: 0, maxQuoteTakePips: 50_000, maxSubjectTakeBps: 0}),
            gasLimit: 180_000,
            phaseMask: 3,
            feeOnly: false,
            failOpen: false
        });
        VM.prank(owner);
        reg.queue(keccak256("ADMIT"), abi.encode(ROOT, adm));
        VM.warp(block.timestamp + delay + 1);
        VM.prank(owner);
        reg.admit(ROOT, adm);
    }

    /// @dev Sums the advisory share credited to `recipient` from the FeesAllocated logs (event in HookrRules).
    function _ceilShare(uint256 pulled, uint256 bps) internal pure returns (uint256) {
        return (pulled * bps + 9_999) / 10_000;
    }

    function _advisoryFees(VmLog[] memory logs, address recipient) internal pure returns (uint256 sum) {
        for (uint256 i; i < logs.length; ++i) {
            if (logs[i].topics.length < 3 || logs[i].topics[0] != FEES_ALLOCATED_TOPIC) continue;
            (,,, address rec, uint256 fee) = abi.decode(logs[i].data, (uint256, uint256, uint256, address, uint256));
            if (rec == recipient) sum += fee;
        }
    }

    function _member(address adv, uint16 shareBps, int24 tickSpacing, address subj)
        internal
        view
        returns (TakeTypes.Member memory m)
    {
        m.quote = Currency.wrap(WETH);
        m.tickSpacing = tickSpacing;
        m.sqrtPriceX96 = SQRT_1;
        m.tickLower = -6000;
        m.tickUpper = 6000;
        m.liquidity = 3.7e24;
        m.amount0Max = 1e24;
        m.amount1Max = 1e24;

        m.config = HookrTypes.PoolConfig({
            subject: Currency.wrap(subj),
            quote: Currency.wrap(WETH),
            rules: RULES,
            advisory: adv,
            liquidityOwner: address(0),
            baseLpFeePips: 3_000,
            caps: HookrTypes.Caps({maxLpFeePips: 3_000, maxQuoteTakePips: 50_000, maxSubjectTakeBps: 0}),
            rulesGasLimit: 2_300_000,
            advisoryGasLimit: 180_000,
            advisoryPhases: 3,
            advisoryFailOpen: false,
            policyId: bytes32(0)
        });

        m.rules.maxFeePips = 3_000;
        m.rules.protocolShareBps = shareBps;

        m.recapture.on = true;
        m.recapture.traderBps = 1_000;
        m.recapture.lpBps = 9_000;
        m.recapture.releaseBlocks = 36_000;
    }

    function _launchNew(
        address adv,
        uint16 shareBps,
        int24 tickSpacing,
        bytes32 salt,
        bool devBuy,
        uint128 quoteIn
    ) internal returns (address subj) {
        TakeTypes.Member[] memory ms = new TakeTypes.Member[](1);
        ms[0] = _member(adv, shareBps, tickSpacing, address(0));

        bytes[] memory cfgs = new bytes[](1);
        cfgs[0] = abi.encode(uint24(10_000), uint24(10_000), uint16(5_000), OPS);

        TakeTypes.Token memory tok = TakeTypes.Token({
            existing: address(0),
            name: "Take Subject",
            symbol: "TSUBJ",
            supply: 1e24,
            salt: salt
        });

        if (devBuy) {
            (, subj,) = ILauncherTake(LAUNCHER).launchWithBuy(
                tok,
                ROOT,
                ms,
                cfgs,
                TakeTypes.DevBuy({member: 0, quoteIn: quoteIn, minSubjectOut: 1, lockBlocks: 0}),
                block.timestamp + 1 days
            );
        } else {
            (, subj) = ILauncherTake(LAUNCHER).launchAdvised(tok, ROOT, ms, cfgs, block.timestamp + 1 days);
        }
    }

    function _memberNative(address adv, uint16 shareBps, int24 tickSpacing)
        internal
        view
        returns (TakeTypes.Member memory m)
    {
        m = _member(adv, shareBps, tickSpacing, address(0));
        m.quote = Currency.wrap(address(0));
        m.config.quote = Currency.wrap(address(0));
        m.amount0Max = 1e24;
        m.amount1Max = 1e24;
    }

    function _launchNative(address adv, uint16 shareBps, int24 tickSpacing, bytes32 salt)
        internal
        returns (address subj)
    {
        TakeTypes.Member[] memory ms = new TakeTypes.Member[](1);
        ms[0] = _memberNative(adv, shareBps, tickSpacing);
        bytes[] memory cfgs = new bytes[](1);
        cfgs[0] = abi.encode(uint24(10_000), uint24(10_000), uint16(5_000), OPS);
        TakeTypes.Token memory tok = TakeTypes.Token({
            existing: address(0),
            name: "Take Native",
            symbol: "TNAT",
            supply: 1e24,
            salt: salt
        });
        (, subj) = ILauncherTake(LAUNCHER).launchAdvised{value: 1e24}(
            tok, ROOT, ms, cfgs, block.timestamp + 1 days
        );
    }

    function _keyNative(address subj, int24 tickSpacing) internal view returns (PoolKey memory) {
        return PoolKey({
            currency0: Currency.wrap(address(0)),
            currency1: Currency.wrap(subj),
            fee: 0x800000,
            tickSpacing: tickSpacing,
            hooks: IHooks(ROOT)
        });
    }

    function _key(address subj, int24 tickSpacing) internal view returns (PoolKey memory) {
        bool subjectFirst = uint160(subj) < uint160(WETH);
        return PoolKey({
            currency0: subjectFirst ? Currency.wrap(subj) : Currency.wrap(WETH),
            currency1: subjectFirst ? Currency.wrap(WETH) : Currency.wrap(subj),
            fee: 0x800000,
            tickSpacing: tickSpacing,
            hooks: IHooks(ROOT)
        });
    }

    // ---- swap plumbing ----

    function _swap(PoolKey memory key, bool zeroForOne, int256 amountSpecified) internal returns (int256 delta) {
        return _swapFrom(key, zeroForOne, amountSpecified, address(0));
    }

    // The same swap with `who` as the PoolManager caller (msg.sender), for the lane executor's exempt path.
    function _swapAs(PoolKey memory key, bool zeroForOne, int256 amountSpecified, address who)
        internal
        returns (int256 delta)
    {
        return _swapFrom(key, zeroForOne, amountSpecified, who);
    }

    function _swapFrom(PoolKey memory key, bool zeroForOne, int256 amountSpecified, address who)
        internal
        returns (int256 delta)
    {
        _lastKey = key;
        _lastZero = zeroForOne;
        _lastAmount = amountSpecified;
        _lastFrom = who;
        bytes memory res = IPoolManagerTake(POOL_MANAGER).unlock(abi.encode(uint256(1)));
        _lastFrom = address(0);
        delta = abi.decode(res, (int256));
    }

    PoolKey internal _lastKey;
    bool internal _lastZero;
    int256 internal _lastAmount;
    address internal _lastFrom;

    function unlockCallback(bytes calldata) external returns (bytes memory) {
        require(msg.sender == POOL_MANAGER, "only pm");
        PoolKey memory k = _lastKey;
        bool z = _lastZero;
        uint160 limit = z ? MIN_LIMIT : MAX_LIMIT;
        address from = _lastFrom;
        int256 d;
        if (from == address(0)) {
            d = IPoolManagerTake(POOL_MANAGER).swap(
                k, SwapParamsTake({zeroForOne: z, amountSpecified: _lastAmount, sqrtPriceLimitX96: limit}), ""
            );
        } else {
            VM.prank(from);
            d = IPoolManagerTake(POOL_MANAGER).swap(
                k, SwapParamsTake({zeroForOne: z, amountSpecified: _lastAmount, sqrtPriceLimitX96: limit}), ""
            );
        }
        // v4 BalanceDelta packs amount0 in the high 128 bits and amount1 in the low 128
        int128 a0 = int128(d >> 128);
        int128 a1 = int128(d);
        if (a0 < 0) {
            if (Currency.unwrap(k.currency0) == address(0)) {
                if (from != address(0)) VM.prank(from);
                IPoolManagerTake(POOL_MANAGER).settle{value: uint256(int256(-a0))}();
            } else {
                if (from != address(0)) VM.prank(from);
                IPoolManagerTake(POOL_MANAGER).sync(k.currency0);
                IERC20Take(Currency.unwrap(k.currency0)).transfer(POOL_MANAGER, uint256(int256(-a0)));
                if (from != address(0)) VM.prank(from);
                IPoolManagerTake(POOL_MANAGER).settle();
            }
        } else if (a0 > 0) {
            if (from != address(0)) VM.prank(from);
            IPoolManagerTake(POOL_MANAGER).take(k.currency0, address(this), uint256(int256(a0)));
        }
        if (a1 < 0) {
            if (Currency.unwrap(k.currency1) == address(0)) {
                if (from != address(0)) VM.prank(from);
                IPoolManagerTake(POOL_MANAGER).settle{value: uint256(int256(-a1))}();
            } else {
                if (from != address(0)) VM.prank(from);
                IPoolManagerTake(POOL_MANAGER).sync(k.currency1);
                IERC20Take(Currency.unwrap(k.currency1)).transfer(POOL_MANAGER, uint256(int256(-a1)));
                if (from != address(0)) VM.prank(from);
                IPoolManagerTake(POOL_MANAGER).settle();
            }
        } else if (a1 > 0) {
            if (from != address(0)) VM.prank(from);
            IPoolManagerTake(POOL_MANAGER).take(k.currency1, address(this), uint256(int256(a1)));
        }
        return abi.encode(d);
    }

    // ---- the take path ----

    function test_takePath() external {
        VM.recordLogs();
        address tA = _launchNew(address(advisory), 2_000, 60, bytes32(uint256(1)), true, 1e18);
        VmLog[] memory launchLogs = VM.getRecordedLogs();

        PoolId idA = _key(tA, 60).toId();
        address acctA = advisory.spigotOf(ROOT, idA);
        // the launcher's dev buy is the one exempt unauthenticated swap: it paid no take
        require(IERC20Take(tA).balanceOf(address(this)) > 0, "launch dev buy did not deliver subject");
        require(_advisoryFees(launchLogs, acctA) == 0, "launch dev buy paid a take");

        address tB = _launchNew(address(advisory), 3_000, 10, bytes32(uint256(2)), false, 0);
        PoolId idB = _key(tB, 10).toId();
        address acctB = advisory.spigotOf(ROOT, idB);

        require(advisory.binding(ROOT, idA).hookrShareBps == 2_000, "floor share not frozen");
        require(advisory.binding(ROOT, idB).hookrShareBps == 3_000, "high share not frozen");

        PoolKey memory kA = _key(tA, 60);
        PoolKey memory kB = _key(tB, 10);

        VM.recordLogs();
        _quadrants(kA, tA, 1);
        _quadrants(kB, tB, 2);
        VmLog[] memory logs = VM.getRecordedLogs();
        uint256 accA = _advisoryFees(logs, acctA);
        uint256 accB = _advisoryFees(logs, acctB);
        require(accA > 0 && accB > 0, "no advisory fee credited");

        // the lane executor is not exempt: its swap pays the normal 1% take
        bool s0A = Currency.unwrap(kA.currency0) == tA;
        VM.recordLogs();
        _swapAs(kA, !s0A, -int256(1e15), EXECUTOR);
        VmLog[] memory exLogs = VM.getRecordedLogs();
        uint256 exFee = _advisoryFees(exLogs, acctA);
        require(exFee == 1e13, "lane executor paid no or wrong take");
        accA += exFee;

        spigot.deployVaultForPool{value: 0.002 ether}(ROOT, idA);
        spigot.deployVaultForPool{value: 0.002 ether}(ROOT, idB);

        uint256 b0 = IERC20Take(WETH).balanceOf(PROTOCOL_RECIPIENT);
        uint256 pulledA = spigot.pull(ROOT, idA);
        uint256 gotA = IERC20Take(WETH).balanceOf(PROTOCOL_RECIPIENT) - b0;
        require(pulledA == accA, "pull A != FeesAllocated sum");
        require(gotA == _ceilShare(pulledA, 2_000), "hookr share A");

        uint256 b1 = IERC20Take(WETH).balanceOf(PROTOCOL_RECIPIENT);
        uint256 pulledB = spigot.pull(ROOT, idB);
        uint256 gotB = IERC20Take(WETH).balanceOf(PROTOCOL_RECIPIENT) - b1;
        require(pulledB == accB, "pull B != FeesAllocated sum");
        require(gotB == _ceilShare(pulledB, 3_000), "hookr share B");

        // the frozen share is the Rules' own protocolShareBps, and the recipient is the Rules' one
        require(IHookrProtocolClaims(RULES).protocolRecipient() == PROTOCOL_RECIPIENT, "recipient");
        require(IHookrRulesConfig(RULES).config(idA).protocolShareBps == 2_000, "rules share A");
        require(IHookrRulesConfig(RULES).config(idB).protocolShareBps == 3_000, "rules share B");
        require(advisory.binding(ROOT, idA).hookrShareBps == 2_000, "binding A");
        require(advisory.binding(ROOT, idB).hookrShareBps == 3_000, "binding B");

        // a second round: the floor again happens once per pull, not once per take
        VM.recordLogs();
        _quadrants(kA, tA, 3);
        VmLog[] memory logs2 = VM.getRecordedLogs();
        uint256 accA2 = _advisoryFees(logs2, acctA);
        require(accA2 > 0, "no second advisory fee");
        uint256 b2 = IERC20Take(WETH).balanceOf(PROTOCOL_RECIPIENT);
        uint256 pulledA2 = spigot.pull(ROOT, idA);
        uint256 gotA2 = IERC20Take(WETH).balanceOf(PROTOCOL_RECIPIENT) - b2;
        require(pulledA2 == accA2, "pull A2 != FeesAllocated sum");
        require(gotA2 == _ceilShare(pulledA2, 2_000), "hookr share A2");
    }

    // The negative control: a copy of the block that keeps the whole take fails the same check.
    function test_takePath_mutantKeepsTake() external {
        LavHookrSpigot mspigot = new LavHookrSpigot(ILavFactory(LAV_FACTORY), WETH, address(0));
        LavVaultAdvisoryMutant madv = new LavVaultAdvisoryMutant(IHookrRegistry(REGISTRY), address(mspigot));
        mspigot.setAdvisory(address(madv));
        _admit(address(madv));

        address tC = _launchNew(address(madv), 3_000, 20, bytes32(uint256(3)), false, 0);
        PoolKey memory kC = _key(tC, 20);
        PoolId idC = kC.toId();
        require(madv.binding(ROOT, idC).hookrShareBps == 0, "mutant should carry a zero share");

        VM.recordLogs();
        _quadrants(kC, tC, 4);
        VmLog[] memory logs = VM.getRecordedLogs();
        address acct = madv.spigotOf(ROOT, idC);
        uint256 acc = _advisoryFees(logs, acct);
        require(acc > 0, "no mutant fee credited");

        mspigot.deployVaultForPool{value: 0.002 ether}(ROOT, idC);
        uint256 b0 = IERC20Take(WETH).balanceOf(PROTOCOL_RECIPIENT);
        uint256 pulled = mspigot.pull(ROOT, idC);
        uint256 got = IERC20Take(WETH).balanceOf(PROTOCOL_RECIPIENT) - b0;
        require(pulled == acc, "mutant pull != FeesAllocated sum");
        uint256 want = _ceilShare(pulled, 3_000);
        require(want > 0, "no share expected");
        // the same check the real block passes fails here: the take was kept, nothing went to Hookr
        require(got < want, "mutant should fail the share check");
        require(got == 0, "mutant paid nothing");
    }

    // A native-ETH pool: launch -> swaps -> pull holds the vault share in ETH -> deployVaultForPool wraps it to
    // WETH and delivers it to the new vault.
    function test_nativePool_holdsEthThenDeployDelivers() external {
        VM.recordLogs();
        address tN = _launchNative(address(advisory), 2_000, 60, bytes32(uint256(5)));
        VmLog[] memory launchLogs = VM.getRecordedLogs();
        PoolKey memory kN = _keyNative(tN, 60);
        PoolId idN = kN.toId();
        address acct = advisory.spigotOf(ROOT, idN);
        require(advisory.binding(ROOT, idN).hookrShareBps == 2_000, "native binding");
        require(_advisoryFees(launchLogs, acct) == 0, "native launch dev buy paid a take");

        VM.recordLogs();
        _quadrants(kN, tN, 7);
        VmLog[] memory logs = VM.getRecordedLogs();
        uint256 acc = _advisoryFees(logs, acct);
        require(acc > 0, "no native advisory fee");

        uint256 b0 = PROTOCOL_RECIPIENT.balance;
        uint256 pulled = spigot.pull(ROOT, idN);
        require(pulled == acc, "native pull != FeesAllocated sum");
        require(PROTOCOL_RECIPIENT.balance - b0 == _ceilShare(pulled, 2_000), "native hookr share");
        require(spigot.vaultOf(ROOT, idN) == address(0), "pull deployed a vault");
        uint256 remaining = pulled - _ceilShare(pulled, 2_000);
        uint256 distributable = remaining - (remaining * 50 / 10_000);
        uint256 vaultAmount = distributable * 5_000 / 10_000;
        require(spigot.held(ROOT, idN, Currency.wrap(address(0))) == vaultAmount, "native share not held");
        require(address(spigot).balance == vaultAmount, "held not backed by ETH");

        address vault = spigot.deployVaultForPool{value: 0.002 ether}(ROOT, idN);
        require(vault != address(0), "vault not deployed");
        require(spigot.held(ROOT, idN, Currency.wrap(address(0))) == 0, "held not cleared");
        require(address(spigot).balance == 0, "ETH left in spigot");
        require(IERC20Take(WETH).balanceOf(vault) == vaultAmount - (vaultAmount * 1_000 / 10_000), "vault WETH amount");
    }

    // all four quadrants on one pool: exact-in buy, exact-out buy, exact-in sell, exact-out sell,
    // with pseudo-random sizes derived from `seed`
    function _quadrants(PoolKey memory k, address subj, uint256 seed) internal {
        bool s0 = Currency.unwrap(k.currency0) == subj;
        uint256 h = uint256(keccak256(abi.encode(seed, subj)));
        uint256 buyIn = 1e18 + (h % 3e18); // 1 .. 4 WETH in
        uint256 buyOut = 1e15 + ((h >> 64) % 2e16); // subject out
        uint256 sellIn = 1e15 + ((h >> 128) % 2e16); // subject in
        uint256 sellOut = 1e15 + ((h >> 192) % 2e16); // quote out
        // exact-in buy: quote in
        _swap(k, !s0, -int256(buyIn));
        // exact-out buy: exact subject out
        _swap(k, !s0, int256(buyOut));
        // exact-in sell: subject in
        _swap(k, s0, -int256(sellIn));
        // exact-out sell: exact quote out
        _swap(k, s0, int256(sellOut));
    }
    receive() external payable {}
}
