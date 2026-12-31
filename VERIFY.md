# VERIFY

How to check the two contracts in `src/`, and what the rest of this archive is.

## One command

```
forge test -vv
```

Run it from the extracted folder. `forge test` compiles the whole project first, so this is the compile check
and the smoke test in one run: the contracts are checked even when the test file is not.

The first run downloads solc 0.8.37. On a Foundry older than Prague, change `evm_version = "prague"` to
`"cancun"` in `foundry.toml`; the same sources compile and only the bytecode hash changes.

## What is in the archive

| path | what it is |
| --- | --- |
| `src/LavVaultAdvisory.sol`, `src/LavHookrSpigot.sol` | the reviewed contracts. This is the only copy in the archive |
| `test/Smoke.t.sol` | the smoke test, written without forge-std so nothing here can drift from what was reviewed |
| `test/GasBenchmark.t.sol` | the gas benchmark: `bind`, `beforeSwap`, `afterSwap` and `pull`; the pull path runs the real vault |
| `test/Regression.t.sol` | the regression tests: one vault per pool, the quote's decimals and registry badge, the ops wallet, the spigot pin, the isolated vault leg, and the held vault share |
| `test/TakePathFork.t.sol` | the Hookr take-path proof on a fork of the new hook: launcher pools, the launch dev buy, all four swap quadrants, the lane executor paying the take, totals summed from `FeesAllocated`, a native-quote pool that holds its vault share before `deployVaultForPool`, the frozen share, the pull rounding invariant, and the mutant that keeps the take |
| `test/vendor/lav-vault/` | the real `LiquidAccountVault` and `ILiquidAccountVault`, built as the protocol repo builds them. Only comment characters outside ASCII were replaced; the compiled bytecode is identical to the original's |
| `lib/v4-core/src/types/PoolId.sol` | the original file of `Uniswap/v4-core` at `46c6834698c48bc4a463a86d8420f4eb1d7f3b75`, the commit `hookr-contracts` pins |
| `lib/v4-core/src/...`, the rest | local stubs of the other v4-core units the contracts import |
| `lib/hookr/...` | local stub of `HookrTypes` and the eight Hookr interfaces they import |
| `foundry.toml`, `remappings.txt` | the release's own compiler settings and the release's remapping shape |
| `README.md` | the submission README for `/builder` |
| `selectors.txt` | the function selectors used for the on-chain checks, with the Keccak test vectors they were validated against |
| `CHECKSUMS.md` | bytes, md5 and sha256 of every file here except itself |

## What the stubs are, and what they are not

The archive carries stand-ins instead of the full `v4-core` and `hookr-1` trees, except `PoolId.sol`, which is
the original: its `toId` is code the advisory compiles in, and the earlier stand-in changed the bytecode. Every member the two contracts actually call is copied verbatim from
the published interface at `Hookr-fun/hookr-contracts`, which is what makes the compile meaningful:
`IHookrAdvisory` and `IHookrRulesConfig` are complete, and the other interfaces keep the exact signatures the
contracts name. What a stub does not carry is the part nobody calls, so it cannot catch an error in the
unpublished remainder.

Checked on 2026-12-27 against the full trees (`v4-core` at the commit above, `hookr-1/src` of
`hookr-contracts` at `d455921`): with `bytecode_hash = "none"` both contracts compile to the same bytecode
as in this archive. With `"ipfs"` only the metadata hash at the end differs, because it covers the text of
every source file, stand-ins included. For a byte-exact build, metadata included, replace the two trees and
keep the remappings: `lib/v4-core` becomes the pinned v4-core checkout, `lib/hookr` becomes `hookr-1/src`.

## What the smoke test covers

It deploys both contracts against mocks and checks the constructors, the public constants
(`MIN_ADVISORY_GAS_LIMIT` 180000, `PHASES` 3, `MAX_QUOTE_TAKE_PIPS` 50000, `MIN_HOOKR_SHARE_BPS` 2000,
`CALLER_TIP_BPS` 50), `configSchemaHash`, the spigot's initial state, and the invariant that matters most:
`advisory.spigotOf(root, id)` and `spigot.spigotOf(root, id)` return the same address. If they diverge, a
quote take accrues at an address nothing can deploy and no one can claim.

It does not cover `bind`, `beforeSwap`, `afterSwap` or `pull`; `test/GasBenchmark.t.sol`
does, against local mocks with the real `LiquidAccountVault` in the pull path, and the conformance kit is what
measures them on a real PoolManager.

## Status

State of 2026-12-31. Every number here is measured. Both contracts compile with solc 0.8.37 and all suites
are green: `Smoke` 1 passed, `GasBenchmark` 11 passed, `Regression` 16 passed and `TakePathFork` 3 passed,
31 in total.

| contract | deploy gas | runtime, bytes | initcode, bytes |
| --- | --- | --- | --- |
| `LavVaultAdvisory` | 1,803,148 | 8,025 | 8,572 |
| `LavHookrSpigot` | 2,026,398 | 8,837 | 9,904 |

Initcode is without constructor arguments. `advisory.spigotOf` measured 1,232 gas against the spigot's 1,180,
and the test asserts the two return the same address for the same (root, id).

The callbacks against the local mocks, caller frame:

| call | gas |
| --- | --- |
| `bind`, widest 128-byte path | 128,129 |
| `bind`, 1-click path | 81,729 |
| `beforeSwap`, exact-input buy / exact-output sell | 7,693 / 7,697 |
| `afterSwap`, exact-output buy / exact-input sell | 7,771 / 7,786 |
| `pull`, first call (claim account created, vault already deployed) | 488,668 |
| `pull`, steady | 199,402 |

A steady `pull` spends 199,402 but needs 638,672 gas available in the call, and a first one 813,565: the vault leg refuses to start short of its 500,000 gas cap. `pull` no longer deploys a vault; the
vault is created by `deployVaultForPool` (0.002 ETH from the caller) and a missing vault only sends the vault
share to `held[root][id][quote]`. On the fork, against the real
`HookrRoot`, `HookrRules` and `HookrRegistry`, the widest `bind` frame is 108,345 gas, 71,655 under the 180,000
bound. `MIN_TAKE_PIPS = 2,000` (0.20%): every nonzero buy/sell side, and the larger side, must be at least it,
while one side may stay zero (a directional take).

`test/TakePathFork.t.sol` is the take-path proof on a fork of the new hook (`HookrRoot` `0x00004004...7ffF`,
`HookrRules` `0x9A6Eb6b0...46CD`, `HookrRegistry` `0x90f222e7...88Ea`, `HookrLauncher` `0xf5987762...3435`),
pinned to L2 block 150,742,120. The advisory is admitted through the registry, two WETH pools and one native
ETH pool open through the launcher with recapture on and `protocolShareBps` 2,000 and 3,000, the launch dev
buy (exempt, 0 take) and all four swap quadrants with pseudo-random sizes run, the lane executor's own swap
pays the normal 1% take, totals are summed from `FeesAllocated` events, the native pool's pull keeps its
vault share in `held` until `deployVaultForPool` wraps it into WETH and delivers it, the frozen share is paid
to `rules.protocolRecipient()` rounded down once per `pull()`, and the mutant that keeps the take fails the
same check. The output of `forge test --match-contract TakePathFork -vvvv` is `FORK-REPORT.txt`, with the
tree-drawing characters and arrows replaced by ASCII and trailing spaces cut.

It forks through the `robinhood` endpoint in `foundry.toml` (`https://rpc.mainnet.chain.robinhood.com`, chain
id 4663). That public endpoint keeps historical state for a short window only, so the pin ages out; re-pin
`FORK_BLOCK`, or use an archive RPC. The other suites do not need the network.

## Code hash

The registry pins the runtime hash of the exact deployment. `registry`, `spigotRouter`, `weth` and
`accountInitCodeHash` are immutable and baked into the runtime, so another spigot address gives another hash.

| what | keccak256 of the runtime |
| --- | --- |
| `LavVaultAdvisory`, the fork test's deployment from this archive | `0x70e8824dc12bfd291cfb524d257c3ea25e8396c9ae02c6d09bd6ec0b76f5f497` |
| `LavVaultAdvisory`, immutables zero, `bytecode_hash = "none"` | `0xd9132d52d32158876d3c4511ff5edbd0719f98fa15dea6ca15f60f013b8e5678` |
| `LavHookrSpigot`, immutables zero, `bytecode_hash = "none"` | `0xdefe9526d000a6187018890f3a3895f3811e5854921c70b0f8238ee1d1098a63` |

The last two are the same from this archive and from the full trees, so they are the ones to compare a build
by. None of the three is the value for the registry: that one is read from the deployed address.
