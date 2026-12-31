# lav FeeStream - Hookr 1 Advisory Block

Liquid Account Vault fee streaming for Uniswap v4 pools, with an optional ERC-8004 agent split.

An immutable `IHookrAdvisory` Hook Block (`LavVaultAdvisory`) and settlement spigot (`LavHookrSpigot`) for **Hookr 1** on Robinhood Chain (`chainId: 4663`).

On every swap, the block quotes a bounded slice of the pool's quote leg (`0` or `0.20%-5%`, `1%` default) into an isolated deterministic `CREATE2` claim account (`LavPoolClaimAccount`). Off the swap path, permissionless `pull()` settles Hookr's `>= 20%` protocol share on-chain, rewards the keeper (`0.50%`), funds optional operational compute (`x402` / LLM / gas) for `ERC-8004` agents, and streams real-yield quote rewards (`USDG`, `WETH`, `$HOOKR`, or Stock Tokens) over 24 hours into a canonical **`lavFACTORY` `LiquidAccountVault`** where holders lock spot token supply behind an autonomous `95/5` ragequit burn.

---

## Why Use This Block in `hookr.fun/builder`

- **Spot Supply Sink (95/5 Burn Floor):** Removes circulating spot tokens from sell-side DEX pressure. Holders can exit anytime via `ragequit()`, burning `5%` of their principal permanently to `0x000000000000000000000000000000000000dEaD`.
- **Native `ERC-8004` Agent Split (Compute vs. Yield):** Splits post-Hookr swap revenue on-chain between an agent's operational wallet (liquid `ETH` / `USDG` for `x402` checks, gas, and inference) and the community staker vault, proving on-chain that the operator cannot rug holder yield.
- **One Vault per Pool, Deployed Explicitly:** Requires zero external contracts deployed prior to pool launch (one storage slot read on the hot swaps). The pool's canonical `LiquidAccountVault` is deployed through `LavHookrSpigot.deployVaultForPool` (0.002 ETH, paid by the creator, a keeper or the entry zap; anyone may call it) or `deployAndPull`. `pull()` never deploys anything: if the vault does not exist yet, it still pays Hookr, the keeper and `opsWallet`, and keeps the pool's vault share in `held[root][id][quote]` until the vault exists.

---

## Recommended Board (`hookr.fun/builder` & MCP Preset)

To prevent excessive cumulative swap fees and preserve optimal aggregator routing (`HookrRouter`, Universal Router, KyberSwap), creators attaching **`lav FeeStream`** should use the **Lean Vault Board** instead of stacking high `LP Rewards` + `Auto Burn` on top of the vault slice:

| Hookr Layer / Parameter | Recommended Setting | Rationale |
| :--- | :--- | :--- |
| **Base LP Fee** | `0.30%` (`3,000` pips) | Standard LPs earn full base swap spread + Arbitrage Recapture (`60%` LP share). |
| **Arbitrage Recapture** | `ON` (Default) | Every swap pays the slice, recapture executor legs included; only the launcher's `liquidityOwner` launch buy is exempt. |
| **Anti-Snipe Guard** | `ON` (Default decay) | Protects the opening block. The canonical launcher sets `liquidityOwner` to `HookrLauncher`, and the `launchWithBuy` dev-buy is sent by that launcher, so that buy is exempt (`0` take). |
| **Auto Burn (`burnBps`)** | `0%` | Redundant: `LiquidAccountVault` already enforces a `5.00%` supply burn to `0x...dEaD` on `ragequit`. |
| **LP Rewards (`lpBps`)** | `0% - 0.50%` | Keeps total trader cost low while directing fee flow to locked spot stakers. |
| **lav FeeStream (`buy` / `sell`)** | `1.00%` / `1.00%` (`10,000` pips) | **Total effective trader fee stays `~1.30%`**, maximizing daily volume and staker APR. |
| **lav FeeStream split (`vaultShareBps`)** | `5,000` (`50%` Vault / `50%` agent `opsWallet`) | **Recommended default** for vault + agent: an equal 50/50 split of the distributable net; bind `abi.encode(10,000, 10,000, 5,000, opsWallet)` (128 bytes). |

The only unauthenticated exemption is the frozen `liquidityOwner`, for the life of the pool: the canonical launcher sets it to `HookrLauncher`, so the `launchWithBuy` dev-buy sent by that launcher pays `0` take. Every other unauthenticated swap, the lane executor's arb legs included, pays the slice; router swaps stay authenticated and pay it as well. A launcher that names some other address as `liquidityOwner` exempts that address's direct unauthenticated `PoolManager` swaps.

---

## Fee Waterfall & On-Chain Settlement (`pull`)

For every `100` units of quote currency accrued in `HookrRules` by a bound pool's `LavPoolClaimAccount`:

1. **Hookr Protocol Share (`20.00%` floor, Route B):** the pool's own frozen `RulesConfig.protocolShareBps`, refused at bind below `2,000` bps and above Hookr's `5,000` bps ceiling = **`20.00`** paid directly on-chain to `HookrRules.protocolRecipient()`. It is rounded up (`ceil(pulled * hookrShareBps / 10_000)`), so a small pull never rounds Hookr's share to zero.
2. **Keeper Bounty (`0.50%` of net):** `50 bps` of remaining `80.00` = **`0.40`** paid in liquid quote to `msg.sender` calling `pull()`.
3. **Distributable Net (`79.60`):** Split immutably according to the pool's frozen `vaultShareBps`:
   - **1-Click Community Mode (`vaultShareBps = 10,000`, no `opsWallet`):** `100%` (`79.60`) wraps `ETH -> WETH` if native and streams over `24h` via `LiquidAccountVault.syncYield()` (`90%` to `lavNFT` stakers, `10%` `lavFACTORY` protocol fee).
   - **ERC-8004 Agent Split (`vaultShareBps = 5,000`, recommended default for vault + agent):** `39.80` routed to `LiquidAccountVault.syncYield()` + `39.80` pushed in raw liquid `ETH` / `USDG` to `opsWallet` (for `x402` & gas). A `1%` slice (`10,000` pips buy and sell) on that split is the recommended default configuration.

Payouts to `protocolRecipient`, `msg.sender`, and `opsWallet` use gas-bounded calls (`100,000` gas); a refused one accrues in `owed[quote][recipient]` instead of reverting the pull.

The vault leg is isolated the same way (`500,000` gas for each of its two calls). If the vault cannot receive the yield token, its share accrues in `owed[yieldAsset][vault]` and anyone can deliver it later with `sweepOwed(yieldAsset, vault, vault)`. If the transfer lands but `syncYield()` fails, nothing is owed: the vault counts the balance on its next sync. Hookr, the keeper and `opsWallet` are paid in the same pull either way. A pull that would start one of these calls short of gas reverts whole, so a keeper sends a gas limit of about `640,000` or more on a steady pull; `eth_estimateGas` accounts for it.

**No vault yet.** `pull()` does not deploy a vault. While a pool has none, the pull pays Hookr, the keeper and `opsWallet` exactly as above and keeps the vault share in `held[root][id][quote]` (native ETH or the quote token). `deployVaultForPool(root, id)` and `deployAndPull(root, id)` deliver `held` to the new vault and call `syncYield()`; a later `pull()` or `deliverHeld(root, id)` delivers it too. A failed WETH wrap returns the amount to `held`; a refused transfer accrues in `owed[asset][vault]`; `syncYield()` failure is only reported.

**One pool, one vault.** Each pool has its own `LiquidAccountVault`, deployed through `LavFactory` by `deployVaultForPool` or `deployAndPull` (never by `pull`). It is set once and no method accepts a vault address from a caller. Whoever pays the 0.002 ETH `CREATION_FEE()` (forwarded by `LavFactory` to `protocolTreasury()`), the token pair and the owner (`opsWallet`, or the `lavFACTORY` treasury without one) come from the pool's frozen binding; the payer does not become the owner.

---

## Canonical `bind` Configurations

`LavVaultAdvisory.bind(key, config, data)` accepts three canonical encodings:

1. **Zero-Config Default (`data = ""`, 0 bytes):**
   `buyTakePips = 10,000` (`1%`), `sellTakePips = 10,000` (`1%`), `vaultShareBps = 10,000` (`100%` to Vault), `opsWallet = address(0)`.
2. **Symmetric Slider (`data = abi.encode(uint24 takePips)`, 32 bytes):**
   `buyTakePips = takePips`, `sellTakePips = takePips`, `vaultShareBps = 10,000`, `opsWallet = address(0)`;
   `takePips` in `[2,000, 50,000]`.
3. **Agent / Team Split (`data = abi.encode(uint24 buyTakePips, uint24 sellTakePips, uint16 vaultShareBps, address opsWallet)`, 128 bytes):**
   Custom buy/sell slices: each side is `0` (no slice on that side, a directional take) or in `[2,000, 50,000]` pips (`0.20%` to `5.00%`), and at least one side is nonzero; `vaultShareBps` in `[1_000, 10_000]`, and `opsWallet` receiving the liquid operational share. A nonzero `opsWallet` requires `vaultShareBps < 10,000`, and the wallet cannot be the advisory, the spigot, WETH, the quote token, the subject token, or the pool's claim account.

**Recommended default for vault + agent:** `buyTakePips = sellTakePips = 10,000` (`1.00%`), `vaultShareBps = 5,000` (`50%` Vault / `50%` agent `opsWallet`), i.e. `abi.encode(uint24(10_000), uint24(10_000), uint16(5_000), opsWallet)`.

`bind` also refuses an ERC-20 quote whose `HookrRegistry.badgeForQuote` is not `CATALOG` or `CLASS` (`UNREVIEWED` is rejected; native ETH is not checked), and a spigot whose `advisory()` is not this advisory.

`bind` refuses an ERC-20 quote whose `decimals()` is above 18 or does not answer: `LiquidAccountVault` cannot be created for a yield token above 18 decimals. Native ETH is settled as WETH and is not read.

---

## Fees, vault ownership and known limitations

- **Vault protocol fee:** `LiquidAccountVault` takes `10%` of every yield it receives (`YIELD_PROTOCOL_FEE_BPS = 1_000`) and sends it to `LavFactory.protocolTreasury()` `0xeDbc87E40491b9edF65940acF63A5c0E81d8a4f1`; the other `90%` streams to the vault's position holders over `24h`.
- **Vault owner:** when the pool was bound without `opsWallet`, the vault's `owner()` is the same `lavFACTORY` treasury. Ownership is cosmetic only (`setDescriptor`, `setBaseURI`, `setContractURI`, `setPalette`, `transferOwnership`); the owner cannot touch fees, yield or principal.
- **Vault creation fee:** `LavFactory.createVault` requires `0.002 ETH` (`CREATION_FEE()`), paid by whoever calls `deployVaultForPool`, and forwards it to the same treasury.
- **Blacklisting and fee-on-transfer quote tokens:** `bind` refuses `UNREVIEWED` quotes, but a `CATALOG` or `CLASS` issuer can still blacklist. If a quote token issuer blacklists the spigot address, `HookrRules.claimTo` cannot deliver the quote: the claims stay in `HookrRules` and `pull` reverts for every pool of that quote that settles through this spigot, until the block is lifted. A blacklisted vault, `protocolRecipient` or `opsWallet` is non-blocking: the refused transfer accrues in `owed[asset][beneficiary]` and `pull` completes; only that beneficiary (and, for a vault, that pool's vault share) is delayed. Fee-on-transfer quotes are not supported: `HookrRules.claimTo` requires the exact amount to arrive; `bind` rejects `UNREVIEWED` quotes, but the registry badge is the only gate on our side: a `CATALOG` or `CLASS` fee-on-transfer token would still bind, and `claimTo` would revert on the exact-amount check, stopping `pull` for every pool with that quote, as with a blocklist.
- **No stakers yet:** while the vault has no position, the 24-hour stream is frozen (`STREAM_DURATION = 1 days`; `periodFinish` rolls forward by the elapsed time, nothing accrues and there is no retroactive accrual). The first deposit starts the 24-hour stream and there is no minimum deposit; the first depositor holds all shares until someone else deposits. When new yield is processed (`_processYield` via `syncYield()` after a transfer, or via `depositTo` / `claimYield` / `ragequit`, which sync first), the still-unstreamed remainder (`rewardRate * (periodFinish - now)`) is merged with the new amount and `periodFinish` becomes `now + 24h`; a `syncYield()` with no new balance leaves the schedule untouched.

---

## Hookr Registry Admission Parameters

| Field | Value |
| :--- | :--- |
| `kind` | `IHookrRegistry.Kind.ADVISORY` |
| `implementation` | the deployed `LavVaultAdvisory` |
| `codeHash` | runtime code hash of that deployment, built with `bytecode_hash = "ipfs"` |
| `schemaHash` | `keccak256("LavVaultAdvisoryConfig(uint24 buyTakePips,uint24 sellTakePips,uint16 vaultShareBps,address opsWallet)")` |
| `caps.maxLpFeePips` | `0` |
| `caps.maxQuoteTakePips` | `50_000` (`5.00%`) |
| `caps.maxSubjectTakeBps` | `0` |
| `gasLimit` | `180_000` |
| `phaseMask` | `3` (`BEFORE_SWAP \| AFTER_SWAP`) |
| `feeOnly` | `false` |
| `failOpen` | `false` |

---

## Robinhood Chain (`4663`) Canonical Dependencies

| Contract | Address |
| :--- | :--- |
| `HookrRoot` | `0x00004004AaA5c629D5Db816C0F82a150d8B37ffF` |
| `HookrRules` | `0x9A6Eb6b062a04DF4D2Ae75e43Caf1D32691046CD` |
| `HookrRegistry` | `0x90f222e7D3b96f19b9aF8e6e7f0Fbd7Be3E988Ea` |
| `HookrLauncher` | `0xf5987762da0bd735716fbC71Ec3fC16F9FF33435` |
| `LavFactory` | `0x262d4d478eFe72Eb1731310a4f7A252644aA4B5F` |
| `LavDescriptor` | `0x061Fa7d89728C36b1B0f1928e1F8Eb6cd88A1F68` |
| `WETH` | `0x0Bd7D308f8E1639FAb988df18A8011f41EAcAD73` |

## License

MIT, except `test/vendor/lav-vault/`, which holds UNLICENSED copies of the `lavFACTORY-protocol` sources for the gas benchmark and the regression tests. Only comment characters outside ASCII were replaced; the compiled bytecode is identical.

## Build & Test

Requires Foundry with the release's own compiler settings: `solc 0.8.37`, `via_ir = true`,
`evm_version = "prague"`, `bytecode_hash = "ipfs"`, which are the ones in `hookr-1/foundry.toml`:

```bash
forge build
forge test -vvv
```

The registry pins the runtime code hash of the deployed contract, metadata hash included. The metadata hash
covers every source file, so deploy from the full `v4-core` and `hookr-1` trees and pin the hash read from
the deployed address; see `VERIFY.md`.

`forge test --match-contract TakePathFork` needs the Robinhood RPC and the historical state of the
pinned block. The public endpoint keeps that state for a short window only and then answers
`historical state is not available`; set `FORK_BLOCK` to a recent block to repeat the run. Local suites do
not need the network.
