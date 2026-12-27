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
| `test/Regression.t.sol` | the regression tests of the 2026-12-27 audit: one vault per pool, the quote's decimals, the ops wallet, and the isolated vault leg |
| `test/TakePathFork.t.sol` | the Hookr take-path proof on a fork of the new hook: launcher pools, all four swap quadrants, the lane executor's exempt swap, the frozen share, the pull rounding invariant, and the mutant that keeps the take |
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

State of 2026-12-27. Every number here is measured. Both contracts compile with solc 0.8.37 and all suites
are green: `Smoke` 1 passed, `GasBenchmark` 11 passed, `Regression` 12 passed and `TakePathFork` 2 passed,
26 in total.

| contract | deploy gas | runtime, bytes | initcode, bytes |
| --- | --- | --- | --- |
| `LavVaultAdvisory` | 1,858,356 | 8,280 | 8,827 |
| `LavHookrSpigot` | 2,101,812 | 9,184 | 10,325 |

Initcode is without constructor arguments. `advisory.spigotOf` measured 1,232 gas against the spigot's 1,202,
and the test asserts the two return the same address for the same (root, id).

The callbacks against the local mocks, caller frame:

| call | gas |
| --- | --- |
| `bind`, widest 128-byte path | 148,237 |
| `bind`, 1-click path | 76,276 |
| `beforeSwap`, exact-input buy / exact-output sell | 7,693 / 7,697 |
| `afterSwap`, exact-output buy / exact-input sell | 7,771 / 7,786 |
| `pull`, first call, deploys the vault | 4,107,444 |
| `pull`, steady | 197,153 |

A steady `pull` spends 197,153 but needs about 637,000 gas available in the call, and a first one about
4,442,000: the vault leg refuses to start short of its 500,000 gas cap. On the fork, against the real
`HookrRoot`, `HookrRules` and `HookrRegistry`, the widest `bind` frame is 128,427 gas, 51,573 under the 180,000
floor. `MIN_TAKE_PIPS = 2,000` (0.20%): every nonzero buy/sell side, and the larger side, must be at least it,
while one side may stay zero (a directional take).

`test/TakePathFork.t.sol` is the take-path proof on a fork of the new hook (`HookrRoot` `0x00004004...7ffF`,
`HookrRules` `0x9A6Eb6b0...46CD`, `HookrRegistry` `0x90f222e7...88Ea`, `HookrLauncher` `0xf5987762...3435`),
pinned to L2 block 147,636,921. The advisory is admitted through the registry, two pools open through the
launcher with recapture on and `protocolShareBps` 2,000 and 3,000, the launch dev buy and all four swap
quadrants with pseudo-random sizes run, the lane executor's own swap is exempt (take 0), the frozen share is
paid to `rules.protocolRecipient()` rounded down once per `pull()`, and the mutant that keeps the take fails
the same check. The output of `forge test --match-contract TakePathFork -vvvv` is `FORK-REPORT.txt`, with the
tree-drawing characters and arrows replaced by ASCII and trailing spaces cut.

It forks through the `robinhood` endpoint in `foundry.toml` (`https://rpc.mainnet.chain.robinhood.com`, chain
id 4663). That public endpoint keeps historical state for a short window only, so the pin ages out; re-pin
`FORK_BLOCK`, or use an archive RPC. The other suites do not need the network.

## Code hash

The registry pins the runtime hash of the exact deployment. `registry`, `spigotRouter`, `weth` and
`accountInitCodeHash` are immutable and baked into the runtime, so another spigot address gives another hash.

| what | keccak256 of the runtime |
| --- | --- |
| `LavVaultAdvisory`, the fork test's deployment from this archive | `0x4957def38039dc7740783b0b5b053c7f2912c8dbac7d856cb5439d4100ccf3d3` |
| `LavVaultAdvisory`, immutables zero, `bytecode_hash = "none"` | `0x53c0e5cd95c15cfd777a17af79c27cb4de0160a219ed9c169e85bed0a1959bb2` |
| `LavHookrSpigot`, immutables zero, `bytecode_hash = "none"` | `0x81f9f7b77d15e0fb97e2a93bf7c5b50bf3460dac5a85189f0be413d0a0fea7e1` |

The last two are the same from this archive and from the full trees, so they are the ones to compare a build
by. None of the three is the value for the registry: that one is read from the deployed address.
