// SPDX-License-Identifier: MIT
pragma solidity 0.8.37;

// Gas benchmark for the admission form: bind, beforeSwap, afterSwap on LavVaultAdvisory and pull on
// LavHookrSpigot, each measured with gasleft() in the caller frame of the mock HookrRoot. No forge-std:
// the archive vendors none, so the console is a staticcall to forge's console address and every mock is
// local to this file. The mocks are stand-ins; the numbers cover this set's code, not Hookr's own root or
// rules. The vault in the pull path is the real LiquidAccountVault, vendored under test/vendor/lav-vault
// and deployed by artifact path (see BenchFactory), so its syncYield is the deployed code, not a stub.

import {PoolKey} from "@uniswap/v4-core/src/types/PoolKey.sol";
import {PoolId, PoolIdLibrary} from "@uniswap/v4-core/src/types/PoolId.sol";
import {Currency} from "@uniswap/v4-core/src/types/Currency.sol";
import {IHooks} from "@uniswap/v4-core/src/interfaces/IHooks.sol";
import {IPoolManager} from "@uniswap/v4-core/src/interfaces/IPoolManager.sol";
import {HookrTypes} from "hookr/types/HookrTypes.sol";
import {IHookrAdvisory} from "hookr/interfaces/IHookrAdvisory.sol";
import {IHookrRegistry} from "hookr/interfaces/IHookrRegistry.sol";
import {LavVaultAdvisory} from "../src/LavVaultAdvisory.sol";
import {LavHookrSpigot, ILavFactory} from "../src/LavHookrSpigot.sol";

/// @dev forge intercepts staticcalls to this address in tests and prints `log(string,uint256)`.
library BenchConsole {
    address private constant CONSOLE = 0x000000000000000000636F6e736F6c652e6c6f67;

    function log(string memory key, uint256 value) internal view {
        (bool ok, ) = CONSOLE.staticcall(abi.encodeWithSignature("log(string,uint256)", key, value));
        ok;
    }
}

contract BenchToken {
    string public name;
    string public symbol;
    uint8 public decimals;
    mapping(address => uint256) public balanceOf;

    constructor(string memory name_, string memory symbol_, uint8 decimals_) {
        name = name_;
        symbol = symbol_;
        decimals = decimals_;
    }

    function mint(address to, uint256 amount) external {
        balanceOf[to] += amount;
    }

    function transfer(address to, uint256 amount) external returns (bool) {
        require(balanceOf[msg.sender] >= amount, "bench token: balance");
        balanceOf[msg.sender] -= amount;
        balanceOf[to] += amount;
        return true;
    }
}

contract BenchWeth {
    mapping(address => uint256) public balanceOf;

    receive() external payable {
        balanceOf[msg.sender] += msg.value;
    }

    function deposit() external payable {
        balanceOf[msg.sender] += msg.value;
    }

    function transfer(address to, uint256 value) external returns (bool) {
        require(balanceOf[msg.sender] >= value, "bench weth: balance");
        balanceOf[msg.sender] -= value;
        balanceOf[to] += value;
        return true;
    }
}

/// @dev Stand-in for HookrRules: the schema hash, one frozen RulesConfig, a zero minimum fee, a recapture
///      mode per pool, and a claim ledger that pays in the quote asset of the pool.
contract BenchRules {
    HookrTypes.RulesConfig internal _config;
    mapping(bytes32 => uint256) internal _recaptureMode;
    mapping(address => mapping(address => uint256)) internal _claims;
    address public protocolRecipient;
    IPoolManager public poolManager;

    constructor(address protocolRecipient_, IPoolManager poolManager_) {
        protocolRecipient = protocolRecipient_;
        poolManager = poolManager_;
    }

    function setConfig(HookrTypes.RulesConfig memory rc) external {
        _config = rc;
    }

    function setRecaptureMode(PoolId id, uint256 mode) external {
        _recaptureMode[PoolId.unwrap(id)] = mode;
    }

    function accrue(address beneficiary, Currency currency, uint256 amount) external {
        _claims[beneficiary][Currency.unwrap(currency)] += amount;
    }

    function configSchemaHash() external pure returns (bytes32) {
        return HookrTypes.RULES_CONFIG_SCHEMA;
    }

    function config(PoolId) external view returns (HookrTypes.RulesConfig memory) {
        return _config;
    }

    function minimumFee(PoolId) external pure returns (uint16) {
        return 0;
    }

    function protocolShareFloor() external pure returns (uint16) {
        return 2_000;
    }

    function recaptureMode(PoolId id) external view returns (uint256) {
        return _recaptureMode[PoolId.unwrap(id)];
    }

    function claimable(Currency currency, address beneficiary) external view returns (uint256) {
        return _claims[beneficiary][Currency.unwrap(currency)];
    }

    function claimTo(Currency currency, address to) external returns (uint256 amount) {
        address asset = Currency.unwrap(currency);
        amount = _claims[msg.sender][asset];
        _claims[msg.sender][asset] = 0;
        if (amount == 0) return 0;
        if (asset == address(0)) {
            (bool ok, ) = to.call{value: amount}("");
            require(ok, "bench rules: native transfer");
        } else {
            require(BenchToken(asset).transfer(to, amount), "bench rules: token transfer");
        }
    }

    receive() external payable {}
}

contract BenchRegistry {
    address public root;
    address public advisory;
    address public laneExecutor;

    function setRoot(address root_) external {
        root = root_;
    }

    function setAdvisory(address advisory_) external {
        advisory = advisory_;
    }

    function setLaneExecutor(address executor_) external {
        laneExecutor = executor_;
    }

    function isRoot(address who) external view returns (bool) {
        return who == root;
    }

    function admission(address, address) external view returns (IHookrRegistry.Admission memory a) {
        a.kind = IHookrRegistry.Kind.ADVISORY;
        a.implementation = advisory;
        a.codeHash = keccak256(advisory.code);
        a.schemaHash = IHookrAdvisory(advisory).configSchemaHash();
        a.caps = HookrTypes.Caps({maxLpFeePips: 0, maxQuoteTakePips: 50_000, maxSubjectTakeBps: 0});
        a.gasLimit = 180_000;
        a.phaseMask = 3;
        a.feeOnly = false;
        a.failOpen = false;
    }

    mapping(address => IHookrRegistry.QuoteBadge) private _badge;

    function setBadge(address asset, IHookrRegistry.QuoteBadge badge) external {
        _badge[asset] = badge;
    }

    function badgeForQuote(address asset) external view returns (IHookrRegistry.QuoteBadge) {
        IHookrRegistry.QuoteBadge b = _badge[asset];
        return b == IHookrRegistry.QuoteBadge.NONE ? IHookrRegistry.QuoteBadge.CATALOG : b;
    }

    function activeLaneOf(address) external view returns (address, bytes32, uint32, uint16) {
        return (laneExecutor, bytes32(0), uint32(0), uint16(0));
    }
}

/// @dev The address that plays HookrRoot: it is key.hooks, it is what the advisory keys its binding by,
///      and it brackets each advisory call with gasleft() so the reported gas is the call's own.
contract BenchRoot {
    using PoolIdLibrary for PoolKey;

    IHookrRegistry public immutable registry;
    IPoolManager public immutable poolManager;
    address public immutable advisory;
    PoolId public bindingPool;

    mapping(bytes32 => HookrTypes.PoolConfig) private _configs;

    constructor(IHookrRegistry registry_, IPoolManager poolManager_, address advisory_) {
        registry = registry_;
        poolManager = poolManager_;
        advisory = advisory_;
    }

    function setPoolConfig(PoolId id, HookrTypes.PoolConfig calldata pc) external {
        _configs[PoolId.unwrap(id)] = pc;
    }

    function poolConfig(PoolId id) external view returns (HookrTypes.PoolConfig memory) {
        return _configs[PoolId.unwrap(id)];
    }

    function bind(PoolKey calldata key, HookrTypes.PoolConfig calldata pc, bytes calldata data)
        external
        returns (bytes32 configHash, uint256 gasUsed)
    {
        PoolId id = key.toId();
        bindingPool = id;
        uint256 g0 = gasleft();
        configHash = IHookrAdvisory(advisory).bind(key, pc, data);
        gasUsed = g0 - gasleft();
    }

    function beforeSwap(HookrTypes.SwapContext calldata x)
        external
        view
        returns (HookrTypes.Advice memory advice, uint256 gasUsed)
    {
        uint256 g0 = gasleft();
        advice = IHookrAdvisory(advisory).beforeSwap(x);
        gasUsed = g0 - gasleft();
    }

    function afterSwap(HookrTypes.SwapContext calldata x, int128 amount0, int128 amount1)
        external
        view
        returns (HookrTypes.Advice memory advice, uint256 gasUsed)
    {
        uint256 g0 = gasleft();
        advice = IHookrAdvisory(advisory).afterSwap(x, amount0, amount1);
        gasUsed = g0 - gasleft();
    }
}

/// @dev The one cheatcode the benchmark needs: deployCode loads a compiled artifact by path, so this
///      file never imports the vault and the vault keeps its own compiler profile.
interface VmDeployCode {
    function deployCode(string calldata artifactPath, bytes calldata constructorArgs) external returns (address);
}

/// @dev Reads the real vault without importing its type.
interface IBenchVault {
    function stakingToken() external view returns (address);
    function yieldToken() external view returns (address);
    function owner() external view returns (address);
    function accountedYieldBalance() external view returns (uint256);
    function totalYieldDistributed() external view returns (uint256);
    function totalYieldToProtocol() external view returns (uint256);
}

contract BenchFactory {
    address public constant protocolTreasury = address(0xFEE);
    uint256 public constant CREATION_FEE = 0.002 ether;
    address public constant ERC6551_REGISTRY = address(0x6551);
    address public constant ERC6551_IMPLEMENTATION = address(0x6552);
    mapping(address => bool) public isVault;
    address[] public vaults;

    /// @dev Deploys the real LiquidAccountVault from test/vendor/lav-vault, built with the protocol
    ///      repo's own settings (solc 0.8.24, optimizer 200, shanghai, no via_ir, no metadata hash).
    ///      The creator is the caller (the spigot), so the owner is the spigot at first, as with
    ///      LavFactory, and its transferOwnership to the opsWallet follows in the same pull.
    function createVault(address stakingToken, address yieldToken) external payable returns (address vault) {
        require(msg.value == CREATION_FEE, "bench factory: fee");
        vault = VmDeployCode(0x7109709ECfa91a80626fF3989D68f67F5b1DD12D).deployCode(
            "test/vendor/lav-vault/LiquidAccountVault.sol:LiquidAccountVault",
            abi.encode(
                stakingToken,
                yieldToken,
                "Lav Bench Vault",
                "LAVB",
                msg.sender,
                protocolTreasury,
                ERC6551_REGISTRY,
                ERC6551_IMPLEMENTATION
            )
        );
        vaults.push(vault);
        isVault[vault] = true;
    }
}

/// @dev The mock pools, the real vault and the pull state shared by GasBenchmark and Regression. No tests here.
abstract contract BenchBase {
    using PoolIdLibrary for PoolKey;

    address internal constant PROTOCOL_RECIPIENT = address(0xBEEF);
    address internal constant OPS_WALLET = address(0xA0F5);
    address internal constant LAUNCHER = address(0x1A0C);
    address internal constant LANE_EXECUTOR = address(0x1A1E);
    address internal constant POOL_MANAGER = address(0xF00D);
    address internal constant TRADER = address(0xB0B);

    uint256 internal constant PULL_AMOUNT = 1_000e6;
    uint24 internal constant TAKE_PIPS = 10_000;

    BenchWeth internal weth;
    BenchRules internal rules;
    BenchRegistry internal registry;
    BenchRoot internal root;
    BenchFactory internal factory;
    LavHookrSpigot internal spigot;
    LavVaultAdvisory internal advisory;
    BenchToken internal subject;
    BenchToken internal quote;

    PoolKey internal keyA;
    PoolId internal idA;
    PoolKey internal keyB;
    PoolId internal idB;
    PoolKey internal keyC;
    PoolId internal idC;
    PoolKey internal keyD;
    PoolId internal idD;

    function setUp() public {
        weth = new BenchWeth();
        rules = new BenchRules(PROTOCOL_RECIPIENT, IPoolManager(POOL_MANAGER));
        factory = new BenchFactory();
        spigot = new LavHookrSpigot(ILavFactory(address(factory)), address(weth), address(0));
        registry = new BenchRegistry();
        advisory = new LavVaultAdvisory(IHookrRegistry(address(registry)), address(spigot));
        root = new BenchRoot(IHookrRegistry(address(registry)), IPoolManager(POOL_MANAGER), address(advisory));

        registry.setRoot(address(root));
        registry.setAdvisory(address(advisory));
        registry.setLaneExecutor(LANE_EXECUTOR);
        spigot.setAdvisory(address(advisory));

        subject = new BenchToken("Bench Subject", "SUBJ", 18);
        quote = new BenchToken("Bench USDG", "USDG", 6);
        quote.mint(address(rules), 10 * PULL_AMOUNT);

        rules.setConfig(_recommendedRules());

        (keyA, idA) = _pool(3_000);
        (keyB, idB) = _pool(1_000);
        (keyC, idC) = _pool(500);
        (keyD, idD) = _pool(2_500);

        rules.setRecaptureMode(idA, 1);
        rules.setRecaptureMode(idB, 1);
        root.setPoolConfig(idA, _poolConfig(LAUNCHER));
        root.setPoolConfig(idB, _poolConfig(LAUNCHER));
        root.setPoolConfig(idC, _poolConfig(address(0)));
        root.setPoolConfig(idD, _poolConfig(LAUNCHER));

        // Pool A: the widest bind, 128 bytes with an opsWallet, plus a launcher exemption.
        root.bind(keyA, _poolConfig(LAUNCHER), abi.encode(TAKE_PIPS, TAKE_PIPS, uint16(5_000), OPS_WALLET));
        // Pool D: bound for the steady pull below; its first pull runs in setUp, off the meter.
        rules.setRecaptureMode(idD, 1);
        root.bind(keyD, _poolConfig(LAUNCHER), abi.encode(TAKE_PIPS, TAKE_PIPS, uint16(5_000), OPS_WALLET));

        // Vaults are created explicitly (by a keeper, the creator or a zap) with the 0.002 ETH fee.
        spigot.deployVaultForPool{value: 0.002 ether}(address(root), idA);
        spigot.deployVaultForPool{value: 0.002 ether}(address(root), idD);

        // Claims for the first pull on A, accrued before the measured transaction.
        rules.accrue(advisory.spigotOf(address(root), idA), Currency.wrap(address(quote)), PULL_AMOUNT);

        // Pool D: runs in setUp, off the meter; the second claim is what gets measured on the steady path.
        rules.accrue(advisory.spigotOf(address(root), idD), Currency.wrap(address(quote)), PULL_AMOUNT);
        spigot.pull(address(root), idD);
        rules.accrue(advisory.spigotOf(address(root), idD), Currency.wrap(address(quote)), PULL_AMOUNT);
    }

    function _recommendedRules() internal pure returns (HookrTypes.RulesConfig memory rc) {
        rc.maxFeePips = 3_000;
        rc.protocolShareBps = 2_000;
    }

    function _pool(uint24 fee) internal view returns (PoolKey memory key, PoolId id) {
        key = PoolKey({
            currency0: Currency.wrap(address(subject)),
            currency1: Currency.wrap(address(quote)),
            fee: fee,
            tickSpacing: 60,
            hooks: IHooks(address(root))
        });
        id = key.toId();
    }

    function _poolConfig(address liquidityOwner) internal view returns (HookrTypes.PoolConfig memory pc) {
        pc.subject = Currency.wrap(address(subject));
        pc.quote = Currency.wrap(address(quote));
        pc.rules = address(rules);
        pc.advisory = address(advisory);
        pc.liquidityOwner = liquidityOwner;
        pc.baseLpFeePips = 3_000;
        pc.caps = HookrTypes.Caps({maxLpFeePips: 0, maxQuoteTakePips: 50_000, maxSubjectTakeBps: 0});
        pc.rulesGasLimit = 100_000;
        pc.advisoryGasLimit = 180_000;
        pc.advisoryPhases = 3;
        pc.advisoryFailOpen = false;
        pc.policyId = bytes32(0);
    }

    function _context(PoolId id) internal view returns (HookrTypes.SwapContext memory x) {
        x.id = id;
        x.sender = TRADER;
        x.payer = TRADER;
        x.beneficiary = TRADER;
        x.subject = Currency.wrap(address(subject));
        x.quote = Currency.wrap(address(quote));
        x.authenticated = true;
        x.isBuy = true;
        x.exactInput = true;
        x.zeroForOne = true;
        x.amountSpecified = -1e18;
        x.sqrtPriceLimitX96 = 0;
        x.baseLpFeePips = 3_000;
    }

    receive() external payable {}
}

contract GasBenchmark is BenchBase {
    using PoolIdLibrary for PoolKey;

    // 1. bind, worst case: 128-byte data with an opsWallet and a launcher exemption.
    //    Writes three cold slots (_bindings, _opsWallets, _exemptLaunchers).
    function test_bindGas_worstCase() external {
        (bytes32 h, uint256 gasUsed) =
            root.bind(keyB, _poolConfig(LAUNCHER), abi.encode(TAKE_PIPS, TAKE_PIPS, uint16(5_000), OPS_WALLET));
        require(h == keccak256(abi.encode(TAKE_PIPS, TAKE_PIPS, uint16(5_000), OPS_WALLET)), "bind hash");
        require(gasUsed < 180_000, "bind exceeds MIN_ADVISORY_GAS_LIMIT");
        BenchConsole.log("bind worst case (128-byte data, opsWallet + launcher), gas", gasUsed);
    }

    // 1b. bind, 1-click: empty data, no opsWallet, no exemptions. Writes one cold slot (_bindings).
    function test_bindGas_oneClick() external {
        (, uint256 gasUsed) = root.bind(keyC, _poolConfig(address(0)), "");
        require(gasUsed < 180_000, "bind exceeds MIN_ADVISORY_GAS_LIMIT");
        BenchConsole.log("bind one-click (empty data, no exemptions), gas", gasUsed);
    }

    // 2. beforeSwap, exact-input buy: isBuy == exactInput, amountSpecified negative.
    function test_beforeSwapGas_buy() external view {
        HookrTypes.SwapContext memory x = _context(idA);
        (HookrTypes.Advice memory adv, uint256 gasUsed) = root.beforeSwap(x);
        require(adv.quoteTakePips == TAKE_PIPS && adv.recipient == advisory.spigotOf(address(root), idA), "buy");
        BenchConsole.log("beforeSwap exact-input buy, gas", gasUsed);
    }

    // 2. beforeSwap, exact-output sell: isBuy == exactInput (both false), amountSpecified positive.
    function test_beforeSwapGas_sell() external view {
        HookrTypes.SwapContext memory x = _context(idA);
        x.isBuy = false;
        x.exactInput = false;
        x.amountSpecified = 1e18;
        x.zeroForOne = false;
        (HookrTypes.Advice memory adv, uint256 gasUsed) = root.beforeSwap(x);
        require(adv.quoteTakePips == TAKE_PIPS && adv.recipient == advisory.spigotOf(address(root), idA), "sell");
        BenchConsole.log("beforeSwap exact-output sell, gas", gasUsed);
    }

    // 3. afterSwap, exact-output buy: isBuy != exactInput, nonzero quote delta.
    function test_afterSwapGas_buy() external view {
        HookrTypes.SwapContext memory x = _context(idA);
        x.isBuy = true;
        x.exactInput = false;
        x.zeroForOne = true;
        x.amountSpecified = 1e18;
        (HookrTypes.Advice memory adv, uint256 gasUsed) = root.afterSwap(x, 1e18, -1e18);
        require(adv.quoteTakePips == TAKE_PIPS && adv.recipient == advisory.spigotOf(address(root), idA), "buy");
        BenchConsole.log("afterSwap exact-output buy, gas", gasUsed);
    }

    // 3. afterSwap, exact-input sell: isBuy != exactInput, nonzero quote delta.
    function test_afterSwapGas_sell() external view {
        HookrTypes.SwapContext memory x = _context(idA);
        x.isBuy = false;
        x.exactInput = true;
        x.zeroForOne = false;
        x.amountSpecified = -1e18;
        (HookrTypes.Advice memory adv, uint256 gasUsed) = root.afterSwap(x, -1e18, 1e18);
        require(adv.quoteTakePips == TAKE_PIPS && adv.recipient == advisory.spigotOf(address(root), idA), "sell");
        BenchConsole.log("afterSwap exact-input sell, gas", gasUsed);
    }

    // 4a. pull, first time for the pool: deploys the claim account, pays Hookr, the keeper and the opsWallet,
    //     transfers to the already deployed vault and calls syncYield.
    function test_pullGas_firstPull() external {
        uint256 g0 = gasleft();
        uint256 pulled = spigot.pull(address(root), idA);
        uint256 gasUsed = g0 - gasleft();
        require(pulled == PULL_AMOUNT, "first pull amount");
        address vault = spigot.vaultOf(address(root), idA);
        require(vault != address(0), "vault not bound");
        require(IBenchVault(vault).stakingToken() == address(subject), "vault staking token");
        require(IBenchVault(vault).yieldToken() == address(quote), "vault yield token");
        require(IBenchVault(vault).owner() == OPS_WALLET, "vault owner");
        require(IBenchVault(vault).accountedYieldBalance() > 0, "vault did not take the yield");
        BenchConsole.log("pull first (claim account created, real vault bound), gas", gasUsed);
    }

    // 4b. pull, steady: claim account and vault exist, no creation fee, no vault deploy.
    function test_pullGas_steady() external {
        address vault = spigot.vaultOf(address(root), idD);
        uint256 g0 = gasleft();
        uint256 pulled = spigot.pull(address(root), idD);
        uint256 gasUsed = g0 - gasleft();
        require(pulled == PULL_AMOUNT, "steady pull amount");
        require(spigot.vaultOf(address(root), idD) == vault, "vault changed");
        require(IBenchVault(vault).accountedYieldBalance() > 0, "vault did not take the yield");
        BenchConsole.log("pull steady (real vault bound, no deploy), gas", gasUsed);
    }

    // Bind refuses an ops wallet that cannot return a later payout, and a 100% vault share with a wallet set.
    function test_bindRejectsUnrecoverableOpsWallet() external {
        bytes memory wethWallet = abi.encode(TAKE_PIPS, TAKE_PIPS, uint16(5_000), address(weth));
        try root.bind(keyB, _poolConfig(LAUNCHER), wethWallet) {
            revert("weth ops wallet accepted");
        } catch {}
        bytes memory fullVault = abi.encode(TAKE_PIPS, TAKE_PIPS, uint16(10_000), OPS_WALLET);
        try root.bind(keyB, _poolConfig(LAUNCHER), fullVault) {
            revert("ops wallet accepted at 100% vault share");
        } catch {}
        (bytes32 h,) =
            root.bind(keyB, _poolConfig(LAUNCHER), abi.encode(TAKE_PIPS, TAKE_PIPS, uint16(5_000), OPS_WALLET));
        require(h != bytes32(0), "valid ops wallet rejected");
    }

    // The bootstrap pin accepts only the advisory deployed against this spigot.
    function test_setAdvisoryRejectsForeignRouter() external {
        LavHookrSpigot other = new LavHookrSpigot(ILavFactory(address(factory)), address(weth), address(0));
        try other.setAdvisory(address(advisory)) {
            revert("foreign advisory pinned");
        } catch {}
        other.setAdvisory(address(new LavVaultAdvisory(IHookrRegistry(address(registry)), address(other))));
        require(other.advisory() != address(0), "paired advisory rejected");
    }

    // MIN_TAKE_PIPS: any nonzero side below 2,000 pips is refused; one zero side (a directional take) is
    // allowed as long as the larger side is at least 2,000; zero on both sides is refused.
    function test_bindMinTake() external {
        bytes memory dustBuy = abi.encode(uint24(1), TAKE_PIPS, uint16(5_000), OPS_WALLET);
        try root.bind(keyB, _poolConfig(LAUNCHER), dustBuy) {
            revert("buy take of 1 pip accepted");
        } catch {}
        bytes memory dustSell = abi.encode(TAKE_PIPS, uint24(1_999), uint16(5_000), OPS_WALLET);
        try root.bind(keyB, _poolConfig(LAUNCHER), dustSell) {
            revert("sell take of 1,999 pips accepted");
        } catch {}
        bytes memory none = abi.encode(uint24(0), uint24(0), uint16(5_000), OPS_WALLET);
        try root.bind(keyB, _poolConfig(LAUNCHER), none) {
            revert("zero take on both sides accepted");
        } catch {}
        bytes memory oneSided = abi.encode(uint24(0), uint24(2_000), uint16(5_000), OPS_WALLET);
        (bytes32 h,) = root.bind(keyB, _poolConfig(LAUNCHER), oneSided);
        require(h != bytes32(0), "directional 0 / 2,000 take rejected");
    }
}
