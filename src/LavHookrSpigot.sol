// SPDX-License-Identifier: MIT
pragma solidity 0.8.37;
import {PoolId} from "@uniswap/v4-core/src/types/PoolId.sol";
import {Currency} from "@uniswap/v4-core/src/types/Currency.sol";
import {HookrTypes} from "hookr/types/HookrTypes.sol";
import {IHookrRoot} from "hookr/interfaces/IHookrRoot.sol";
import {IHookrRules} from "hookr/interfaces/IHookrRules.sol";
import {IHookrProtocolClaims} from "hookr/interfaces/IHookrProtocolClaims.sol";
interface ILavFactory {
    function CREATION_FEE() external view returns (uint256);
    function protocolTreasury() external view returns (address);
    function createVault(address stakingToken, address yieldToken) external payable returns (address);
}
interface ILiquidAccountVaultHookr {
    function syncYield() external;
    function setDescriptor(address newDescriptor) external;
    function transferOwnership(address newOwner) external;
}
interface IWETH9 {
    function deposit() external payable;
    function transfer(address to, uint256 value) external returns (bool);
    function balanceOf(address account) external view returns (uint256);
}
interface IERC20Minimal {
    function transfer(address to, uint256 value) external returns (bool);
    function balanceOf(address account) external view returns (uint256);
}
interface ILavVaultAdvisoryView {
    struct Binding {
        address spigot;
        uint24 buyTakePips;
        uint24 sellTakePips;
        uint16 vaultShareBps;
        uint16 hookrShareBps;
        bool hasExempt;
    }
    function binding(address root, PoolId id) external view returns (Binding memory);
    function opsWalletOf(address root, PoolId id) external view returns (address);
    function spigotRouter() external view returns (address);
}
/// @title LavPoolClaimAccount
/// @notice Minimal zero-argument CREATE2 claim receiver per (root, PoolId).
///         Only the parent LavHookrSpigot router that deployed it can pull its HookrRules quote claims.
contract LavPoolClaimAccount {
    address public immutable router;
    error Unauthorized();
    constructor() {
        router = msg.sender;
    }
    function pull(address rules, Currency quote) external returns (uint256 amount) {
        if (msg.sender != router) revert Unauthorized();
        if (IHookrRules(rules).claimable(quote, address(this)) == 0) return 0;
        amount = IHookrRules(rules).claimTo(quote, msg.sender);
    }
}
/// @title LavHookrSpigot
/// @notice Non-custodial settlement router bridging Hookr 1 `LavVaultAdvisory` quote claims to canonical
///         `lavFACTORY` `LiquidAccountVault` instances on Robinhood Chain (4663).
/// @dev Features:
///      - Isolated per-pool claims via deterministic CREATE2 `LavPoolClaimAccount`.
///      - Pays Hookr's frozen house share (`hookrShareBps`, >= 20%) directly to `HookrRules.protocolRecipient()`.
///      - Pays a 0.50% (`CALLER_TIP_BPS = 50`) keeper incentive on post-Hookr net claims to `msg.sender`.
///      - The pool's vault is deployed explicitly through `deployVaultForPool`, paid by whoever calls it; `pull`
///        never deploys a vault. While the vault does not exist the vault share is kept in `held[root][id][quote]`.
///      - Splits remaining net quote between `opsWallet` (liquid ETH/USDG for ERC-8004 agent x402/compute or team)
///        and `LiquidAccountVault` (wrapping native ETH -> WETH if needed, then calling `syncYield()`).
contract LavHookrSpigot {
    uint256 public constant BPS = 10_000;
    /// @notice Keeper incentive: 0.50% (50 bps) of post-Hookr net quote paid to `pull()` caller.
    uint256 public constant CALLER_TIP_BPS = 50;
    uint256 internal constant PAYOUT_GAS_STIPEND = 100_000;
    /// @dev Gas for each of the two vault calls in `pull` (the yield transfer and `syncYield`). The same figure the
    ///      vault allows its own token transfers, so a token that burns all of it cannot block the other payouts.
    uint256 internal constant VAULT_CALL_GAS = 500_000;
    uint256 internal constant WRAP_GAS = 100_000;
    uint256 internal constant CALL_RESERVE = 10_000;
    uint256 private constant IDLE = 1;
    uint256 private constant BUSY = 2;
    uint256 private constant PULLING_NATIVE = 3;
    ILavFactory public immutable lavFactory;
    address public immutable weth;
    address public immutable defaultDescriptor;
    bytes32 public immutable accountInitCodeHash;
    address public advisory;
    address private _bootstrapDeployer;
    uint256 private _status = IDLE;
    /// @notice Vault share of `(root, id)` in `currency` that arrived before the pool's vault existed. Delivered to
    ///         the vault when it is created (`deployVaultForPool`, `deployAndPull`), on the next `pull`, or with
    ///         `deliverHeld`. Never moves anywhere but the pool's own vault.
    mapping(address root => mapping(PoolId id => mapping(Currency currency => uint256))) public held;
    /// @notice The one canonical LiquidAccountVault of `(root, id)`, created by this contract through `LavFactory`.
    ///         Set once, never replaced: no method accepts a vault address from a caller.
    mapping(address root => mapping(PoolId id => address)) public vaultOf;
    /// @notice Non-blocking fallback ledger if `opsWallet`, `protocolRecipient`, `msg.sender` or the pool's vault
    ///         refuses a push. Anyone can deliver a vault's entry with `sweepOwed(yieldAsset, vault, vault)`.
    mapping(Currency currency => mapping(address beneficiary => uint256)) public owed;
    error Unauthorized();
    error AdvisoryAlreadySet();
    error AdvisoryUnset();
    error InvalidAddress();
    error ProtocolRecipientUnset();
    error PoolNotBound(address root, PoolId id);
    error VaultAlreadyDeployed(address root, PoolId id);
    error VaultNotDeployed(address root, PoolId id);
    error WrongCreationFee(uint256 sent, uint256 expected);
    error NothingToPull(address root, PoolId id);
    error NothingOwed();
    error AccountMismatch(address expected, address deployed);
    error BalanceMismatch();
    error InsufficientGas();
    error VaultTransferFailed();
    error OwedTransferFailed();
    error Reentered();
    error UnexpectedNative();
    event AdvisoryPinned(address indexed advisory);
    event SpigotAccountCreated(address indexed root, PoolId indexed id, address indexed spigot);
    event VaultBound(address indexed root, PoolId indexed id, address indexed vault, bool newlyDeployed);
    /// @dev `vault` is deliberately not indexed: three indexed parameters is the limit for a non-anonymous event, the
    ///      pool is already identified by (root, id) and the vault is one-to-one with it and readable from `vaultOf`,
    ///      while the keeper that ran the pull is worth indexing.
    event PoolYieldPulled(
        address indexed root,
        PoolId indexed id,
        address vault,
        address indexed caller,
        Currency quote,
        uint256 totalPulled,
        uint256 hookrAmount,
        uint256 callerTip,
        uint256 opsAmount,
        uint256 vaultAmount
    );
    /// @dev The vault share arrived while the pool had no vault. It stays in `held` until the vault exists.
    event VaultShareHeld(
        address indexed root, PoolId indexed id, Currency indexed currency, uint256 amount, uint256 heldTotal
    );
    event OwedAccrued(Currency indexed currency, address indexed beneficiary, uint256 amount);
    /// @dev The yield reached the vault but `syncYield` failed. Nothing is owed: the vault counts the balance on its
    ///      next sync, which every deposit, claim, exit or direct `syncYield` call runs.
    event VaultSyncDeferred(address indexed root, PoolId indexed id, address indexed vault);
    event OwedSwept(Currency indexed currency, address indexed beneficiary, address indexed to, uint256 amount);
    constructor(ILavFactory lavFactory_, address weth_, address defaultDescriptor_) {
        if (
            address(lavFactory_).code.length == 0
            || weth_.code.length == 0
            || (defaultDescriptor_ != address(0) && defaultDescriptor_.code.length == 0)
        ) revert InvalidAddress();
        lavFactory = lavFactory_;
        weth = weth_;
        defaultDescriptor = defaultDescriptor_;
        accountInitCodeHash = keccak256(type(LavPoolClaimAccount).creationCode);
        _bootstrapDeployer = msg.sender;
    }
    /// @notice One-shot permanent pin of `LavVaultAdvisory` right after deployment.
    function setAdvisory(address advisory_) external {
        if (msg.sender != _bootstrapDeployer) revert Unauthorized();
        if (advisory != address(0)) revert AdvisoryAlreadySet();
        if (advisory_.code.length == 0) revert InvalidAddress();
        // A pin of any other contract would make `pull` read a foreign binding and settle the wrong account.
        if (ILavVaultAdvisoryView(advisory_).spigotRouter() != address(this)) revert InvalidAddress();
        advisory = advisory_;
        _bootstrapDeployer = address(0);
        emit AdvisoryPinned(advisory_);
    }
    /// @notice Deterministic CREATE2 address of the claim account for `(root, id)`.
    function spigotOf(address root, PoolId id) public view returns (address) {
        bytes32 salt = keccak256(abi.encode(root, id));
        return address(
            uint160(uint256(keccak256(abi.encodePacked(bytes1(0xff), address(this), salt, accountInitCodeHash))))
        );
    }
    /// @notice Quote fees currently claimable in HookrRules for `(root, id)`.
    function pendingQuote(address root, PoolId id) external view returns (Currency quote, uint256 amount) {
        if (advisory == address(0)) return (Currency.wrap(address(0)), 0);
        ILavVaultAdvisoryView.Binding memory b = ILavVaultAdvisoryView(advisory).binding(root, id);
        if (b.spigot == address(0)) return (Currency.wrap(address(0)), 0);
        HookrTypes.PoolConfig memory pc = IHookrRoot(root).poolConfig(id);
        quote = pc.quote;
        amount = IHookrRules(pc.rules).claimable(quote, b.spigot);
    }
    /// @notice Explicitly deploys the canonical `LiquidAccountVault` of `(root, id)` through `LavFactory` with the
    ///         caller's `CREATION_FEE()` ETH, then delivers the vault share held for the pool.
    function deployVaultForPool(address root, PoolId id) public payable returns (address vault) {
        _enter();
        uint256 fee = lavFactory.CREATION_FEE();
        if (msg.value != fee) revert WrongCreationFee(msg.value, fee);
        vault = _createCanonicalVault(root, id, fee);
        _deliverHeld(root, id, vault, IHookrRoot(root).poolConfig(id).quote);
        _status = IDLE;
    }
    /// @notice Convenience 1-tx call: deploys the vault with `msg.value == CREATION_FEE()` AND pulls if claims exist.
    function deployAndPull(address root, PoolId id) external payable returns (address vault, uint256 pulled) {
        _enter();
        uint256 fee = lavFactory.CREATION_FEE();
        if (msg.value != fee) revert WrongCreationFee(msg.value, fee);
        vault = _createCanonicalVault(root, id, fee);
        HookrTypes.PoolConfig memory pc = IHookrRoot(root).poolConfig(id);
        _deliverHeld(root, id, vault, pc.quote);
        _status = IDLE;
        address spigotAddr = spigotOf(root, id);
        if (IHookrRules(pc.rules).claimable(pc.quote, spigotAddr) > 0) {
            pulled = pull(root, id);
        }
    }
    /// @notice Delivers the vault share held for `(root, id)` once its vault exists.
    function deliverHeld(address root, PoolId id) external {
        _enter();
        address vault = vaultOf[root][id];
        if (vault == address(0)) revert VaultNotDeployed(root, id);
        _deliverHeld(root, id, vault, IHookrRoot(root).poolConfig(id).quote);
        _status = IDLE;
    }
    /// @notice Permissionlessly claims accrued quote fees from `HookrRules` for `(root, id)`:
    ///         1. Pays Hookr's `hookrShareBps` (>= 20%) to `HookrRules.protocolRecipient()`.
    ///         2. Pays 0.50% (`CALLER_TIP_BPS`) keeper reward to `msg.sender`.
    ///         3. Pays `opsWallet`'s share, when one is set.
    ///         4. Sends the vault share, plus anything held for this pool, to the pool's vault and calls `syncYield()`.
    ///         `pull` never deploys a vault and never blocks Hookr's share on the vault: while the vault does not
    ///         exist the vault share accrues in `held[root][id][quote]` (see `deployVaultForPool`, `deliverHeld`).
    function pull(address root, PoolId id) public returns (uint256 pulled) {
        if (_status != IDLE) revert Reentered();
        if (advisory == address(0)) revert AdvisoryUnset();
        ILavVaultAdvisoryView.Binding memory b = ILavVaultAdvisoryView(advisory).binding(root, id);
        if (b.spigot == address(0)) revert PoolNotBound(root, id);
        HookrTypes.PoolConfig memory pc = IHookrRoot(root).poolConfig(id);
        Currency quote = pc.quote;
        bool isNative = Currency.unwrap(quote) == address(0);
        _status = isNative ? PULLING_NATIVE : BUSY;
        address account = _ensureAccount(root, id, b.spigot);
        uint256 balBefore = _balanceOf(quote);
        pulled = LavPoolClaimAccount(account).pull(pc.rules, quote);
        if (pulled == 0) revert NothingToPull(root, id);
        uint256 balAfter = _balanceOf(quote);
        if (balAfter < balBefore || balAfter - balBefore != pulled) revert BalanceMismatch();
        _status = BUSY;

        // 1. Hookr house share on the full gross pull, rounded up so a small pull never pays Hookr zero
        uint256 hookrAmount = (pulled * b.hookrShareBps + (BPS - 1)) / BPS;
        uint256 remaining = pulled - hookrAmount;
        // 2. Keeper incentive (0.50% of post-Hookr net)
        uint256 callerTip = (remaining * CALLER_TIP_BPS) / BPS;
        uint256 distributable = remaining - callerTip;

        // 3. Split distributable between the Agent/Team opsWallet and the pool's vault
        address opsWallet = ILavVaultAdvisoryView(advisory).opsWalletOf(root, id);
        uint256 vaultAmount = opsWallet == address(0) ? distributable : (distributable * b.vaultShareBps) / BPS;
        uint256 opsAmount = distributable - vaultAmount;

        if (hookrAmount > 0) {
            address hookrTreasury = IHookrProtocolClaims(pc.rules).protocolRecipient();
            // A zero recipient would send native ETH to the zero address, which the low-level call reports as success:
            // the share would be burned, not accrued. Refuse before anything moves.
            if (hookrTreasury == address(0)) revert ProtocolRecipientUnset();
            _pushOrAccrue(quote, hookrTreasury, hookrAmount, PAYOUT_GAS_STIPEND);
        }
        if (callerTip > 0) {
            _pushOrAccrue(quote, msg.sender, callerTip, PAYOUT_GAS_STIPEND);
        }
        if (opsAmount > 0) {
            _pushOrAccrue(quote, opsWallet, opsAmount, PAYOUT_GAS_STIPEND);
        }

        // 4. The vault share: to the vault when it exists, otherwise kept for the pool in `held`
        address vault = vaultOf[root][id];
        if (vault == address(0)) {
            if (vaultAmount > 0) {
                uint256 newHeld = held[root][id][quote] + vaultAmount;
                held[root][id][quote] = newHeld;
                emit VaultShareHeld(root, id, quote, vaultAmount, newHeld);
            }
        } else {
            uint256 heldBefore = held[root][id][quote];
            uint256 toVault = heldBefore + vaultAmount;
            if (toVault > 0) {
                if (heldBefore != 0) held[root][id][quote] = 0;
                _sendToVault(root, id, vault, quote, toVault);
            }
        }

        emit PoolYieldPulled(
            root, id, vault, msg.sender, quote, pulled, hookrAmount, callerTip, opsAmount, vaultAmount
        );
        _status = IDLE;
    }
    /// @notice Settles any fallback `owed` balance if a recipient contract previously failed a push transfer.
    function sweepOwed(Currency quote, address beneficiary, address to) external returns (uint256 amount) {
        _enter();
        if (to == address(0) || to == address(this)) revert InvalidAddress();
        if (to != beneficiary && msg.sender != beneficiary) revert Unauthorized();
        amount = owed[quote][beneficiary];
        if (amount == 0) revert NothingOwed();
        owed[quote][beneficiary] = 0;
        if (Currency.unwrap(quote) == address(0)) {
            (bool ok,) = to.call{value: amount}("");
            if (!ok) revert OwedTransferFailed();
        } else {
            _safeTransferERC20(Currency.unwrap(quote), to, amount);
        }
        emit OwedSwept(quote, beneficiary, to, amount);
        _status = IDLE;
    }
    receive() external payable {
        if (_status != PULLING_NATIVE) revert UnexpectedNative();
    }
    function _createCanonicalVault(address root, PoolId id, uint256 fee) private returns (address vault) {
        if (advisory == address(0)) revert AdvisoryUnset();
        if (vaultOf[root][id] != address(0)) revert VaultAlreadyDeployed(root, id);
        ILavVaultAdvisoryView.Binding memory b = ILavVaultAdvisoryView(advisory).binding(root, id);
        if (b.spigot == address(0)) revert PoolNotBound(root, id);
        HookrTypes.PoolConfig memory pc = IHookrRoot(root).poolConfig(id);
        return _createCanonicalVaultFromResolved(root, id, pc, fee);
    }
    function _createCanonicalVaultFromResolved(
        address root,
        PoolId id,
        HookrTypes.PoolConfig memory pc,
        uint256 fee
    ) private returns (address vault) {
        address subjectToken = Currency.unwrap(pc.subject);
        address yieldAsset = Currency.unwrap(pc.quote) == address(0) ? weth : Currency.unwrap(pc.quote);
        vault = lavFactory.createVault{value: fee}(subjectToken, yieldAsset);
        if (defaultDescriptor != address(0)) {
            ILiquidAccountVaultHookr(vault).setDescriptor(defaultDescriptor);
        }
        address opsWallet = ILavVaultAdvisoryView(advisory).opsWalletOf(root, id);
        address targetOwner = opsWallet != address(0) ? opsWallet : lavFactory.protocolTreasury();
        ILiquidAccountVaultHookr(vault).transferOwnership(targetOwner);
        vaultOf[root][id] = vault;
        emit VaultBound(root, id, vault, true);
    }
    /// @dev Delivers `held[root][id][quote]` to the vault when there is one. Never reverts on a failed transfer:
    ///      `_pushOrAccrue` accrues to `owed[asset][vault]`, a failed WETH wrap returns the ETH to `held`.
    function _deliverHeld(address root, PoolId id, address vault, Currency quote) private {
        uint256 amount = held[root][id][quote];
        if (amount == 0) return;
        held[root][id][quote] = 0;
        _sendToVault(root, id, vault, quote, amount);
    }
    /// @dev Wraps native ETH into WETH and sends `amount` of the yield asset to the vault, then calls `syncYield()`.
    ///      Every failure is non-blocking: a failed wrap leaves the amount in `held`, a refused transfer accrues in
    ///      `owed[asset][vault]`, a failed `syncYield` is reported and the vault counts the balance on its next sync.
    function _sendToVault(address root, PoolId id, address vault, Currency quote, uint256 amount) private {
        Currency yieldAsset = quote;
        if (Currency.unwrap(quote) == address(0)) {
            if (!_wrapNative(amount)) {
                uint256 nowHeld = held[root][id][quote] + amount;
                held[root][id][quote] = nowHeld;
                emit VaultShareHeld(root, id, quote, amount, nowHeld);
                return;
            }
            yieldAsset = Currency.wrap(weth);
        }
        if (_pushOrAccrue(yieldAsset, vault, amount, VAULT_CALL_GAS) && !_trySyncYield(vault)) {
            emit VaultSyncDeferred(root, id, vault);
        }
    }
    /// @dev WETH9.deposit with a fixed gas cap. False when the call reverted or ran out of its gas.
    function _wrapNative(uint256 amount) private returns (bool ok) {
        _requireCallGas(WRAP_GAS);
        uint256 g = WRAP_GAS;
        bytes4 sel = IWETH9.deposit.selector;
        address w = weth;
        assembly ("memory-safe") {
            mstore(0, sel)
            ok := call(g, w, amount, 0, 4, 0, 0)
        }
    }
    function _ensureAccount(address root, PoolId id, address expected) private returns (address account) {
        account = expected;
        if (account.code.length == 0) {
            bytes32 salt = keccak256(abi.encode(root, id));
            address deployed = address(new LavPoolClaimAccount{salt: salt}());
            if (deployed != expected) revert AccountMismatch(expected, deployed);
            emit SpigotAccountCreated(root, id, deployed);
        }
    }
    /// @dev Pushes `amount` with `g` gas and returns true, or accrues it in `owed` and returns false. Refuses to start
    ///      with less gas than `g` needs, so a keeper cannot force the fallback by starving the call.
    function _pushOrAccrue(Currency quote, address recipient, uint256 amount, uint256 g) private returns (bool ok) {
        _requireCallGas(g);
        address asset = Currency.unwrap(quote);
        if (asset == address(0)) {
            assembly ("memory-safe") {
                ok := call(g, recipient, amount, 0, 0, 0, 0)
            }
        } else {
            bytes4 sel = IERC20Minimal.transfer.selector;
            assembly ("memory-safe") {
                let ptr := mload(0x40)
                mstore(ptr, sel)
                mstore(add(ptr, 4), recipient)
                mstore(add(ptr, 36), amount)
                let success := call(g, asset, 0, ptr, 68, ptr, 32)
                let rs := returndatasize()
                ok := and(success, or(iszero(rs), and(iszero(lt(rs, 32)), eq(mload(ptr), 1))))
            }
        }
        if (!ok) {
            owed[quote][recipient] += amount;
            emit OwedAccrued(quote, recipient, amount);
        }
    }
    /// @dev `syncYield` with a gas cap and no return data copied. False if it reverted or ran out of its gas.
    function _trySyncYield(address vault) private returns (bool ok) {
        _requireCallGas(VAULT_CALL_GAS);
        uint256 g = VAULT_CALL_GAS;
        bytes4 sel = ILiquidAccountVaultHookr.syncYield.selector;
        assembly ("memory-safe") {
            mstore(0, sel)
            ok := call(g, vault, 0, 0, 4, 0, 0)
        }
    }
    function _requireCallGas(uint256 g) private view {
        if (gasleft() < g + g / 63 + CALL_RESERVE) revert InsufficientGas();
    }
    function _safeTransferERC20(address token, address to, uint256 amount) private {
        (bool success, bytes memory data) = token.call(abi.encodeCall(IERC20Minimal.transfer, (to, amount)));
        if (!success || (data.length != 0 && !abi.decode(data, (bool)))) {
            revert VaultTransferFailed();
        }
    }
    function _balanceOf(Currency quote) private view returns (uint256) {
        address asset = Currency.unwrap(quote);
        return asset == address(0) ? address(this).balance : IERC20Minimal(asset).balanceOf(address(this));
    }
    function _enter() private {
        if (_status != IDLE) revert Reentered();
        _status = BUSY;
    }
}
