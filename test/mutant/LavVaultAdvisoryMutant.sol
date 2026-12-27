// SPDX-License-Identifier: MIT
pragma solidity 0.8.37;
import {PoolKey} from "@uniswap/v4-core/src/types/PoolKey.sol";
import {PoolId, PoolIdLibrary} from "@uniswap/v4-core/src/types/PoolId.sol";
import {Currency} from "@uniswap/v4-core/src/types/Currency.sol";
import {HookrTypes} from "hookr/types/HookrTypes.sol";
import {IHookrAdvisory} from "hookr/interfaces/IHookrAdvisory.sol";
import {IHookrRegistry} from "hookr/interfaces/IHookrRegistry.sol";
import {IHookrRoot} from "hookr/interfaces/IHookrRoot.sol";
import {IHookrRules} from "hookr/interfaces/IHookrRules.sol";
import {IHookrRulesConfig} from "hookr/interfaces/IHookrRulesConfig.sol";
import {IHookrRecaptureRules} from "hookr/interfaces/IHookrRecaptureRules.sol";
import {IHookrLaneRules} from "hookr/interfaces/IHookrLaneRules.sol";
import {IHookrLanes} from "hookr/interfaces/IHookrLanes.sol";
interface ILavSpigotMetadata {
    function accountInitCodeHash() external view returns (bytes32);
    function weth() external view returns (address);
}
interface IERC20Metadata {
    function decimals() external view returns (uint8);
}
/// @title LavVaultAdvisoryMutant
/// @notice Hookr 1 ADVISORY block ("lav FeeStream") for hookr.fun/builder.
///         Quotes a bounded slice of each swap's quote leg across all four swap quadrants and credits it in
///         HookrRules to an isolated deterministic CREATE2 claim account per (root, PoolId). Off the swap path,
///         LavHookrSpigot pulls the accrued quote, pays Hookr's house share, forwards any configured operational
///         share (e.g. ERC-8004 agent x402/gas compute wallet), wraps native ETH into WETH if needed, and streams
///         staker yield over 24h via LiquidAccountVault.syncYield().
/// @dev Single storage slot read on every authenticated swap. Zero external calls on the swap path, no owner,
///      no upgrade path, no DELEGATECALL/CALLCODE/SELFDESTRUCT, and no embedded child creation code.
contract LavVaultAdvisoryMutant is IHookrAdvisory {
    using PoolIdLibrary for PoolKey;
    uint256 public constant PIPS = 1_000_000;
    uint256 public constant BPS = 10_000;
    /// @notice Both swap phases are required to charge all 4 swap quadrants without reverting HookrRoot.
    uint8 public constant PHASES = HookrTypes.BEFORE_SWAP | HookrTypes.AFTER_SWAP;
    /// @notice Maximum quote slice per swap side: 5.00% (50,000 pips).
    uint24 public constant MAX_QUOTE_TAKE_PIPS = 50_000;
    /// @notice Default 1-click quote slice when `data` is empty: 1.00% (10,000 pips).
    uint24 public constant DEFAULT_TAKE_PIPS = 10_000;
    /// @notice Minimum quote slice on any side that takes one: 0.20% (2,000 pips). A side may be zero (a
    ///         directional take); any nonzero side, and the larger side, are at least this.
    uint24 public constant MIN_TAKE_PIPS = 2_000;
    /// @notice Minimum share of net post-Hookr fees routed to LiquidAccountVault: 10.00% (1,000 bps).
    uint16 public constant MIN_VAULT_SHARE_BPS = 1_000;
    /// @notice Hookr house protocol floor on add-on quote slices: 20.00% (2,000 bps).
    uint16 public constant MIN_HOOKR_SHARE_BPS = 2_000;
    /// @notice Minimum pool advisory gas limit accepted at bind. HookrRoot forwards the pool's `advisoryGasLimit`
    ///         to `bind` as well as to every swap-path call (IHookrRegistry.Admission.gasLimit: "the gas the root
    ///         forwards to the module's calls"), so the floor has to cover the bind's reads *and* its storage writes.
    ///         Worst case is the 128-byte bind data on a pool that has both an opsWallet and an exemption: the
    ///         admission, the quote's `decimals`, the pool's frozen 16-word RulesConfig, the recapture minimum, a
    ///         `recaptureMode` staticcall and `activeLaneOf`, and then four cold slots (_bindings, _opsWallets, and the two addresses of
    ///         _exempt). The empty-data 1-click path skips _opsWallets and costs one cold slot less.
    uint32 public constant MIN_ADVISORY_GAS_LIMIT = 180_000;
    uint256 private constant RECAPTURE_READ_GAS = 50_000;
    uint256 private constant CALL_RESERVE = 10_000;
    /// @notice Packed into exactly 1 storage slot (248 / 256 bits) for hot-path swaps.
    struct Binding {
        address spigot;         // 160 bits: deterministic CREATE2 LavPoolClaimAccount for (root, id)
        uint24 buyTakePips;     // 24 bits:  quote slice on buys (0..50,000)
        uint24 sellTakePips;    // 24 bits:  quote slice on sells (0..50,000)
        uint16 vaultShareBps;   // 16 bits:  share of post-Hookr slice sent to LiquidAccountVault (1,000..10,000)
        uint16 hookrShareBps;   // 16 bits:  frozen share of the gross pull paid to Hookr: the pool's own frozen
                                //           RulesConfig.protocolShareBps, refused at bind outside 2,000..5,000
        bool hasExempt;         // 8 bits:   whether unauthenticated launcher/laneExecutor exemptions exist
    }
    struct Exempt {
        address launcher;
        address laneExecutor;
    }
    /// @notice Canonical Hookr admission registry.
    IHookrRegistry public immutable registry;
    /// @notice Paired LavHookrSpigot router & settlement contract.
    address public immutable spigotRouter;
    /// @notice Canonical WETH on Robinhood Chain (used to verify subject != yieldAsset at bind).
    address public immutable weth;
    /// @notice Init-code hash of LavPoolClaimAccount for pure CREATE2 derivation.
    bytes32 public immutable accountInitCodeHash;
    mapping(address root => mapping(PoolId id => Binding)) private _bindings;
    mapping(address root => mapping(PoolId id => address)) private _opsWallets;
    mapping(address root => mapping(PoolId id => Exempt)) private _exempt;
    error Unauthorized();
    error AlreadyBound(address root, PoolId id);
    error InvalidConfig();
    error IdenticalVaultTokens(address token);
    error TakeAboveAdmission(uint24 take, uint24 admitted);
    error AggregateCapTooLow(uint256 rulesCeiling, uint24 take, uint24 poolCap);
    error GasLimitTooLow(uint32 limit, uint32 minimum);
    error InsufficientGas();
    event LavPoolBound(
        address indexed root,
        PoolId indexed id,
        address indexed spigot,
        uint24 buyTakePips,
        uint24 sellTakePips,
        uint16 vaultShareBps,
        uint16 hookrShareBps,
        address opsWallet,
        address laneExecutor
    );
    constructor(IHookrRegistry registry_, address spigotRouter_) {
        if (address(registry_).code.length == 0 || spigotRouter_.code.length == 0) {
            revert InvalidConfig();
        }
        bytes32 initHash = ILavSpigotMetadata(spigotRouter_).accountInitCodeHash();
        address weth_ = ILavSpigotMetadata(spigotRouter_).weth();
        if (initHash == bytes32(0) || weth_.code.length == 0) revert InvalidConfig();
        registry = registry_;
        spigotRouter = spigotRouter_;
        weth = weth_;
        accountInitCodeHash = initHash;
    }
    /// @inheritdoc IHookrAdvisory
    function configSchemaHash() external pure returns (bytes32) {
        return keccak256(
            "LavVaultAdvisoryMutantConfig(uint24 buyTakePips,uint24 sellTakePips,uint16 vaultShareBps,address opsWallet)"
        );
    }
    /// @notice Deterministic CREATE2 address of the claim account for `(root, id)`.
    function spigotOf(address root, PoolId id) public view returns (address) {
        bytes32 salt = keccak256(abi.encode(root, id));
        return address(
            uint160(uint256(keccak256(abi.encodePacked(bytes1(0xff), spigotRouter, salt, accountInitCodeHash))))
        );
    }
    /// @notice Frozen binding of a pool on `root`. `spigot == address(0)` means unbound.
    function binding(address root, PoolId id) external view returns (Binding memory) {
        return _bindings[root][id];
    }
    /// @notice Frozen agent/team operational wallet for `(root, id)`, or zero when 100% goes to the vault.
    function opsWalletOf(address root, PoolId id) external view returns (address) {
        return _opsWallets[root][id];
    }
    /// @notice Frozen unauthenticated exempt callers (launcher dev-buy & arb recapture lane executor).
    function exemptOf(address root, PoolId id) external view returns (Exempt memory) {
        return _exempt[root][id];
    }
    /// @inheritdoc IHookrAdvisory
    /// @dev Accepts three canonical `data` encodings so `/builder`, `hookr_build_launch` MCP defaults, and custom
    ///      ERC-8004 agent splits all work natively:
    ///      1. `""` (0 bytes): 1% buy, 1% sell, 100% of net slice to Vault, opsWallet = 0.
    ///      2. `abi.encode(uint24 takePips)` (32 bytes): symmetric slice, 100% of net slice to Vault, opsWallet = 0.
    ///      3. `abi.encode(uint24 buyTakePips, uint24 sellTakePips, uint16 vaultShareBps, address opsWallet)` (128 bytes).
    ///      The pool's Rules must answer the 16-word RulesConfig schema: the bind reads the frozen configuration to
    ///      bound the native take and to freeze the protocol share, and refuses Rules it cannot read.
    function bind(PoolKey calldata key, HookrTypes.PoolConfig calldata config, bytes calldata data)
        external
        returns (bytes32 configHash)
    {
        PoolId id = key.toId();
        if (
            msg.sender != address(key.hooks)
            || !registry.isRoot(msg.sender)
            || PoolId.unwrap(IHookrRoot(msg.sender).bindingPool()) != PoolId.unwrap(id)
        ) revert Unauthorized();
        if (_bindings[msg.sender][id].spigot != address(0)) revert AlreadyBound(msg.sender, id);
        if (config.advisory != address(this) || config.advisoryPhases != PHASES || config.advisoryFailOpen) {
            revert InvalidConfig();
        }
        if (config.advisoryGasLimit < MIN_ADVISORY_GAS_LIMIT) {
            revert GasLimitTooLow(config.advisoryGasLimit, MIN_ADVISORY_GAS_LIMIT);
        }
        // Guarantee LavFactory.createVault(subject, yieldAsset) will never revert with "Identical tokens"
        address subjectToken = Currency.unwrap(config.subject);
        address yieldAsset = Currency.unwrap(config.quote) == address(0) ? weth : Currency.unwrap(config.quote);
        if (subjectToken == yieldAsset) revert IdenticalVaultTokens(subjectToken);
        // LiquidAccountVault's constructor refuses a yield token above 18 decimals. Without a vault no pull can settle,
        // so such a pool is refused here. Native ETH is wrapped into WETH and needs no read.
        address quote = Currency.unwrap(config.quote);
        if (quote != address(0)) {
            require(IERC20Metadata(quote).decimals() <= 18, "Yield decimals > 18");
        }
        (uint24 buyTake, uint24 sellTake, uint16 vaultShareBps, address opsWallet) = _decodeConfig(data, config);
        uint24 maxTake = buyTake > sellTake ? buyTake : sellTake;
        if (
            maxTake < MIN_TAKE_PIPS || (buyTake != 0 && buyTake < MIN_TAKE_PIPS)
                || (sellTake != 0 && sellTake < MIN_TAKE_PIPS) || buyTake > MAX_QUOTE_TAKE_PIPS
                || sellTake > MAX_QUOTE_TAKE_PIPS
        ) {
            revert InvalidConfig();
        }
        IHookrRegistry.Admission memory own = registry.admission(msg.sender, address(this));
        if (own.kind != IHookrRegistry.Kind.ADVISORY || own.implementation != address(this) || own.feeOnly) {
            revert InvalidConfig();
        }
        if (maxTake > own.caps.maxQuoteTakePips) {
            revert TakeAboveAdmission(maxTake, own.caps.maxQuoteTakePips);
        }
        if (IHookrRules(config.rules).configSchemaHash() != HookrTypes.RULES_CONFIG_SCHEMA) revert InvalidConfig();
        HookrTypes.RulesConfig memory rc = IHookrRulesConfig(config.rules).config(id);
        (uint256 buyCeiling, uint256 sellCeiling) =
            rulesQuoteCeilings(rc, config.baseLpFeePips, IHookrRecaptureRules(config.rules).minimumFee(id));
        if (buyTake != 0 && buyCeiling + buyTake > config.caps.maxQuoteTakePips) {
            revert AggregateCapTooLow(buyCeiling, buyTake, config.caps.maxQuoteTakePips);
        }
        if (sellTake != 0 && sellCeiling + sellTake > config.caps.maxQuoteTakePips) {
            revert AggregateCapTooLow(sellCeiling, sellTake, config.caps.maxQuoteTakePips);
        }
        // The spigot pays the pool's own frozen protocol share to Hookr and freezes it here, bounded by this module's
        // floor and Hookr's 50% ceiling. Reading the Rules' *floor* instead of the pool's share would underpay Hookr
        // on every pool bound above the floor, while `hookrShareBps` is what the settlement splits on for the life of
        // the pool.
        // MUTANT: keeps the whole take; the Hookr share is zeroed instead of the pool's frozen share.
        uint16 hookrShareBps = 0;
        rc;
        address executor = _frozenLaneExecutor(msg.sender, id, config.rules);
        bool hasExempt = config.liquidityOwner != address(0) || executor != address(0);
        if (hasExempt) {
            _exempt[msg.sender][id] = Exempt({launcher: config.liquidityOwner, laneExecutor: executor});
        }
        address spigot = spigotOf(msg.sender, id);
        // The ops share is pushed to this address on every pull. These addresses cannot return it: the advisory
        // and the claim account have no sweep; a native push to WETH mints the wrapper to this spigot, an ERC-20
        // push parks the token at the WETH contract, and neither can be swept; a 100% vault share pays ops nothing
        // while still handing the vault to that wallet.
        if (opsWallet != address(0)) {
            // A share sent to either token contract is lost. Only checked for a set wallet: on a native pool the
            // unset wallet and the quote are both the zero address.
            require(opsWallet != quote && opsWallet != subjectToken, "Invalid opsWallet");
            if (
                vaultShareBps == BPS || opsWallet == address(this) || opsWallet == spigotRouter || opsWallet == weth
                    || opsWallet == spigot
            ) revert InvalidConfig();
            _opsWallets[msg.sender][id] = opsWallet;
        }
        _bindings[msg.sender][id] = Binding({
            spigot: spigot,
            buyTakePips: buyTake,
            sellTakePips: sellTake,
            vaultShareBps: vaultShareBps,
            hookrShareBps: hookrShareBps,
            hasExempt: hasExempt
        });
        emit LavPoolBound(
            msg.sender, id, spigot, buyTake, sellTake, vaultShareBps, hookrShareBps, opsWallet, executor
        );
        return keccak256(data);
    }
    /// @inheritdoc IHookrAdvisory
    function beforeAddLiquidity(PoolId, address) external pure returns (bool) {
        return true;
    }
    /// @inheritdoc IHookrAdvisory
    /// @dev Charges exact-input buys and exact-output sells (where `isBuy == exactInput`).
    function beforeSwap(HookrTypes.SwapContext calldata x) external view returns (HookrTypes.Advice memory advice) {
        Binding memory b = _bindings[msg.sender][x.id];
        if (b.spigot == address(0) || x.isBuy != x.exactInput || _isExemptUnauthenticated(b, x)) {
            return advice;
        }
        if (x.isBuy) {
            if (x.amountSpecified >= 0 || b.buyTakePips == 0) return advice;
            advice.quoteTakePips = b.buyTakePips;
            advice.recipient = b.spigot;
        } else {
            if (x.amountSpecified <= 0 || b.sellTakePips == 0) return advice;
            advice.quoteTakePips = b.sellTakePips;
            advice.recipient = b.spigot;
        }
    }
    /// @inheritdoc IHookrAdvisory
    /// @dev Charges exact-output buys and exact-input sells (where `isBuy != exactInput`) on nonzero quote deltas.
    ///      Those two quadrants are exactly the after-phase quadrants IHookrAdvisory permits a take in, and they are
    ///      disjoint from the before-phase ones, so the two phases never take on the same swap and the after phase
    ///      never has to name a before-phase recipient.
    function afterSwap(HookrTypes.SwapContext calldata x, int128 amount0, int128 amount1)
        external
        view
        returns (HookrTypes.Advice memory advice)
    {
        Binding memory b = _bindings[msg.sender][x.id];
        if (b.spigot == address(0) || x.isBuy == x.exactInput || _isExemptUnauthenticated(b, x)) {
            return advice;
        }
        uint24 pips = x.isBuy ? b.buyTakePips : b.sellTakePips;
        if (pips == 0) return advice;
        int128 quoteDelta = x.zeroForOne == x.isBuy ? amount0 : amount1;
        if (quoteDelta == 0) return advice;
        advice.quoteTakePips = pips;
        advice.recipient = b.spigot;
    }
    /// @notice Upper bounds of the native HookrRules quote take, in pips, for buys and for exact-input sells, on a
    ///         pool whose frozen Hookr minimum is `minFeePips` (`IHookrRecaptureRules.minimumFee`, zero for none).
    /// @dev Mirrors HookrRules' own math the way HookrDirectionalTax.rulesQuoteCeilings does: the protocol's share of
    ///      the LP Rewards and Auto Burn slices in pips, rounded up, the royalty on what LP Rewards keep, and the
    ///      protocol share of the dynamic fee span and the Snipe, whose sum is clipped to the pool's LP-fee room
    ///      (600,000 pips). A buy takes at most `royalty + max(rule share, minimum)` and a sell
    ///      `max(dynamic fee share, minimum)`, so each ceiling is the larger of the rule-fee ceiling and its minimum
    ///      take - the same `max` the Rules' own cap bound uses. Rounding is bounded from above at every step.
    function rulesQuoteCeilings(HookrTypes.RulesConfig memory c, uint256 base, uint256 minFeePips)
        public
        pure
        returns (uint256 buyMax, uint256 sellMax)
    {
        uint256 share = c.protocolShareBps;
        uint256 lpSlice = (uint256(c.lpBps) * share + 99) / 100;
        uint256 lpNet = uint256(c.lpBps) * 100 - lpSlice;
        uint256 royaltyPips = (lpNet * c.royaltyBps) / BPS;
        uint256 burnSlice = (uint256(c.burnBps) * share + 99) / 100;
        uint256 lpReward = lpNet - royaltyPips;
        uint256 take = lpSlice + royaltyPips + burnSlice;
        uint256 span = c.maxFeePips > base ? uint256(c.maxFeePips) - base : 0;
        uint256 room = base + lpReward >= 600_000 ? 0 : 600_000 - base - lpReward;
        uint256 variable = span + c.snipeTaxPips;
        if (variable > room) variable = room;
        buyMax = take + (variable * share) / BPS;
        sellMax = (span * share) / BPS;
        if (royaltyPips + minFeePips > buyMax) buyMax = royaltyPips + minFeePips;
        if (minFeePips > sellMax) sellMax = minFeePips;
    }
    function _decodeConfig(bytes calldata data, HookrTypes.PoolConfig calldata config)
        private
        view
        returns (uint24 buyTake, uint24 sellTake, uint16 vaultShareBps, address opsWallet)
    {
        if (data.length == 0) {
            return (DEFAULT_TAKE_PIPS, DEFAULT_TAKE_PIPS, uint16(BPS), address(0));
        }
        if (data.length == 32) {
            uint256 word = abi.decode(data, (uint256));
            if (word > type(uint24).max) revert InvalidConfig();
            uint24 symmetric = uint24(word);
            return (symmetric, symmetric, uint16(BPS), address(0));
        }
        if (data.length == 128) {
            (buyTake, sellTake, vaultShareBps, opsWallet) = abi.decode(data, (uint24, uint24, uint16, address));
            if (vaultShareBps < MIN_VAULT_SHARE_BPS || vaultShareBps > BPS) {
                revert InvalidConfig();
            }
            if (vaultShareBps < BPS && opsWallet == address(0)) {
                revert InvalidConfig();
            }
            if (
                opsWallet != address(0)
                && (opsWallet == msg.sender || opsWallet == config.rules || opsWallet == config.liquidityOwner
                    || opsWallet == address(IHookrRoot(msg.sender).poolManager()))
            ) {
                revert InvalidConfig();
            }
            return (buyTake, sellTake, vaultShareBps, opsWallet);
        }
        revert InvalidConfig();
    }
    function _frozenLaneExecutor(address root, PoolId id, address rules) private view returns (address executor) {
        if (gasleft() < RECAPTURE_READ_GAS + RECAPTURE_READ_GAS / 63 + CALL_RESERVE) revert InsufficientGas();
        bytes memory input = abi.encodeCall(IHookrLaneRules.recaptureMode, (id));
        bool ok;
        uint256 mode;
        assembly ("memory-safe") {
            let out := mload(0x40)
            ok := staticcall(RECAPTURE_READ_GAS, rules, add(input, 32), mload(input), out, 32)
            ok := and(ok, eq(returndatasize(), 32))
            mode := mload(out)
        }
        if (!ok || mode == 0) return address(0);
        (executor,,,) = IHookrLanes(address(registry)).activeLaneOf(root);
    }
    function _isExemptUnauthenticated(Binding memory b, HookrTypes.SwapContext calldata x) private view returns (bool) {
        if (x.authenticated || !b.hasExempt) return false;
        Exempt memory e = _exempt[msg.sender][x.id];
        return x.sender == e.laneExecutor || x.sender == e.launcher;
    }
}
