# Handover: Nylon (mettle) native compiler, for Codex

Repo: github.com/niteshdangi/mettle (private), branch `main`. Language is being renamed Nylon (source files `.mt` today).
State as of Dec 15, 2026.

## Rules from the owner
- Push straight to `main` (no PR). `git fetch` + rebase before every push, never force-push.
- Push a batch only when it adds **no new test failures** against the baseline below. Don't wait for approval to push a clean batch.
- Never do one bug per rebuild. A dev build takes ~13-23 min, so: collect every failure first, prove each fix on a small repro, then rebuild once for the whole batch.
- Fix root causes. Use the C++ seed compiler as the reference for correct behaviour.

## Goal of this stage
The native (self-hosted) compiler must:
1. Pass the native self-check of `compiler/driver` (DONE, batch 27: 0 rejections, 0 skips).
2. Build itself in 3 stages (B = dev compiler builds the driver, C = B builds the driver, binaries compare equal) plus native-gaps (`tools/native/verify.sh`).
3. Pass `tools/native/tests.sh` and the std / alloc / fail suites with the native compiler.
4. Pass the targeted handover tests: serve cache (`--no-cache` / cached), `--explain`, LSP incremental diagnostics, `sort_by` / `sort_by_key`, `@align(32/64)` spills.

## Toolchain and build
- Linux x86-64 needed (WSL works). `python3 tools/bootstrap.py` installs the pinned LLVM 22.1.3, CMake 3.31.6, Ninja 1.12.1 into `.tools/linux-x86_64`. CMake requires exactly clang/LLVM 22.1.3.
- Scripts in `tools/native/` assume `$HOME/mettle-wsl/.tools/linux-x86_64`, the seed at `$HOME/mettle-wsl/build/fast-seed/{mettle,libmettle_runtime.a}` and `$HOME/ref/libmettle_runtime.a`. Adjust `env.sh` (SRC) if your paths differ.
- Build the C++ seed with CMake (Release) into `~/mettle-wsl/build/fast-seed`, then `tools/native/dev.sh` builds the dev (native) compiler. ~13.5 min; most of it is LLVM codegen; one crate can't be built alone.
- `libmettle_runtime.a` must sit next to the compiler binary being tested, or you get ~22 false "cannot link native executable" failures.
- Seed front-end check of the compiler sources (~3.3 min, refreshes `lock.mettle` checksums): run it before every rebuild to catch type errors cheaply.
- Quirks seen on Ubuntu 24.04 (local only, not committed): libstdc++ 13/14 needed `type_graph.cpp:638` static_assert relaxed; mimalloc fetch was blocked so it was stubbed. You may not hit these.
- The seed leaves orphan `check` processes after a timeout: kill them.
- Debug env vars in the native compiler: `METTLE_LOWERING_NOTES` (prints gap codes, lists every lowering failure), `METTLE_BORROW_TRACE` (per-function timing), `METTLE_BORROW_DUMP=f1,f2` (IR dump for named functions).
- Gotcha: an if-expression yielding an unsized value (e.g. `if c { b"x" } else { b"y" }` passed to a read param) fails only at the very end of the build with "invalid CFG ... unsized owned SSA value". Avoid it.

## Baseline (build 31, on main)
642 failing with the native compiler, none new vs before: **alloc 51, std 127, fail 464**. Use this as the "no new failures" gate.

### The 642 grouped by cause
1. **Unsupported construct in the native checker: 305** (fail 191, std 77, alloc 37). One message raised from ~1,200 places; ~200 distinct constructs (async/await, spawn, map entry, unions, VaList, macros, ...). Split by the exact checker spot that rejects each test, then port from the C++ seed.
2. **Fail tests with the wrong error: 197.** 108 right kind but wrong message/position, 89 a different kind.
3. **Valid std/alloc code rejected (type, name or ownership error): 55** (std 45, alloc 10). 13 are an unresolved module.
4. **Invalid code accepted: 52.** Checks the native checker is missing.
5. **Compiler crashes (invalid IR or LLVM): 33** (fail 24, std 5, alloc 4).

Plus driver features missing from the native driver (the seed has them): serve cache, `build --no-cache`, `--explain`, two LSP diagnostic cases.

## Batch 32 (on branches, NOT on main; untested)
All batch 32 work is pushed as-is. It compiles against the C++ seed but never went through a full build or the suites.
- `batch-32-wip` (0dc653d): shared changes, including the crash fixes below. Start here.
- Unfinished per-area fixes from parallel workers, kept apart because they clash in shared files:
  - `batch-32-wip-fail-machine` (a920faa)
  - `batch-32-wip-fail-types` (1071fee)
  - `batch-32-wip-fail-library` (cba7c77)
  - `batch-32-wip-fail-ownership` (a00dc59)
  - `batch-32-wip-std-alloc` (ceaa83d)
  - `batch-32-wip-driver-serve-lsp` (6a831e6)
  - `batch-32-wip-crashes` (dc0b50b)

Crash fixes in batch-32-wip, covering ~8 of the 33 crashes:
- `main.mt` leave_scope: skip drop for an aliased read binding.
- `patterns.mt` Work.Bind: root unrooted owned values bound by `let` (Rc try_unwrap / weak, `let x = capture f(); if .. { return }`, `i13_path_bytes`).
- ir `layout.mt` plain_field: accept text/slice/pointer/place/region-product fields; region_field no longer blocks plain_storage (fixes `to_lowercase` / LowercaseChars).
- `places.mt` Work.Project final else: spill + ProjectStorage for an array field indexed on a copy value.
- sort on a `mut` slice local.
Open, cause not pinned: `BorrowedFd<region r>` with a `Phantom<read u8 from r>` marker (`i13_fd_borrow_transfer`). The verifier sees the result as a plain product (product() rejects region_field), likely because the frontend signature path doesn't produce region_product for Phantom-only region products.

## Suggested order
1. Review batch-32-wip and the per-area branches, merge what holds up, and rebuild batch 32's crash fixes together with as many group 5 crashes as you can prove on repros.
2. Run the 3-stage self-build (verify.sh) early; it was still running when work stopped, so its result is unknown.
3. Port groups 1, 3, 4 area by area against the seed, then group 2 (messages), batching each area into one rebuild.
4. Port the driver features and run the handover tests.
5. When everything passes, delete any HANDOVER file from the repo.
