# Handover: native compiler gap-closing

Written for the next session (Claude or human). Branch work was merged into `main`.

## Goal
User wants every gap in the self-hosted ("native") compiler found and closed quickly, as real features not workarounds. Priority one is getting the native compiler to build itself. Do not report test-pass counts as progress; report gaps closed.

## State at handover
- Native `check` of `compiler/driver` by the native compiler now passes with no errors (needed: `region_arguments` bounds guard, TrackedSlice Anonymous-backing leniency, ownership.mt rewrites). This was verified with a debug build that had the `METTLE_FIX_ANON` env toggle; the committed code has the fix unconditional, but **no build of the committed code has been run yet**.
- A seed build of the committed tree was in progress (scratch dir, may be lost): `mettle build compiler/driver --standalone --target x86_64-unknown-linux-gnu --profile debug --library-dir library --cc <clang++> -o dev/mettle` (~50 min). First thing to do: run it, then smoke test.
- Uncommitted-then-committed batch has only passed seed `check`, never run: integer methods (`checked/wrapping/saturating/strict_sub_signed`, `bit_width`, `unbounded_shl/shr`, `lowest_one/highest_one`, `checked_signed_diff`, `overflowing_sub_signed`, `carrying_add`, `borrowing_sub`, `carrying_mul`, `unchecked_*`, float `algebraic_*`). Frontend: `compiler/frontend/src/checking/receiver_calls.mt`; lowering: `compiler/middle/src/intrinsics.mt`. Not done: `carrying_mul_add` (needs a 3-arg `Binding.ScalarMethod`).
- Verify with `tests/source/run/library/numeric/i13-integer-*.mt`.

## Known open issues
1. Native frontend marks a named scalar passed to a `take` parameter as moved (`move_taken_copies` in `frontend/src/checking/calls.mt` -> `Binding.TakeLocal`), so later use errors "binding may have been moved". The seed accepts this for pattern-bound scalars. I worked around it in `ir/src/ownership.mt` only. Real fix: do not move Copy integer scalars. Check tests in `tests/source/fail` that expect moves first.
2. `read l[..]` on `List<P>` types as a byte slice (not investigated).
3. Gap list with example tests: `native-gaps-report.md`. Top sites: `receiver_calls.mt:3504` (catch-all, long tail of single methods: iter adapters, `windows`, `chunk_by`, `split`, `then<T>`, `MaybeUninit.new`, atomics `fetch_*`), `nominal_types.mt:128/177`, `receiver_calls.mt:2152/2167`, `materialization.mt:1316` (`T: unsized`), `name_lookup.mt:112/370`, `interfaces.mt:1336`, `main.mt:1710` (`Never` array element), `obligations.mt:1104`. Also item-macro limits, `@link`, `VaList`, `@layout(C,u8)`, array repetition of non-Copy, `[u8; width()]`.
4. Measured before fixes: `source/run` 1604/2113 units failing; `source/fail` 271/863; `std`/`alloc` 208/232 files. 476 of 477 aborts were the `region_arguments` panic (fixed). Re-measure with the new build.

## How to work
- Env: `export METTLE_RUNTIME=<repo>/build/seed2/libmettle_runtime.a PATH=<repo>/.tools/linux-x86_64/llvm/bin:<wrapper dir>:$PATH`; the wrapper `cxx` runs `clang++ -fuse-ld=lld`. If `libxml2.so.2` is missing, shim it and set `LD_LIBRARY_PATH`. `tools/cloud/setup-vm.sh` does all of this on a fresh Ubuntu VM and writes `env.sh`.
- Seed build: cmake Release, targets `mettle mettle_runtime`. Do not use `--frozen`: `lock.mettle` files are stale and `check`/`build` rewrite them; build in a scratch copy or `git checkout` the lock files before committing.
- Fast loops: seed `check` of one file; native self-`check` of `compiler/driver` (~9 min); full self-build ~50 min. Batch many fixes per build.
- Harnesses: `tests/source.py run|fail COMPILER OUT -j N`, `tests/std.py`, `tests/alloc.py`. Wrapper adds `--library-dir library`.
- Unsupported constructs surface as `error[feature]` from `unsupported(span)` in `compiler/frontend/src`; the span in the message points at the callee, which identifies the missing method.
- Long builds: run with `setsid nohup ... & disown` and write the exit code to a log; a build once vanished silently.
- Quirk: the seed rejected two ownership false positives in compiler source; they were fixed by hoisting `let` bindings (`value_checks.mt`, `receiver_calls.mt`).

## Process notes
- Develop on the branch given by the session; the user said to merge into `main` when they were ready and has now done so. Do not open PRs unless asked.
- Commit trailers: `Co-Authored-By` and `Claude-Session` lines from the session reminder. Never name the model in artifacts.
- The user has an Azure VM (Standard_F16ams_v6, 16 vCPU, 128 GiB, Ubuntu 24.04, x64) for faster builds; connect via Remote Control (`request_computer_folder`), not SSH (the cloud sandbox cannot SSH out).
