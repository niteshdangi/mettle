# Handover: Native Compiler Self-Check, Build & Verification (`main`)

## Current State

- **Branch**: `main` (all self-check fixes committed and pushed)
- **Fast-seed typecheck**: **PASSES** (`$HOME/mettle-wsl/build/fast-seed/mettle check "$W/compiler/driver" --library-dir "$W/library"`).
- **WSL native dev binary**: `/root/wt/mettle/dev/mettle` is already built with every fix below **except** the final 3 edits (`interfaces.mt`, `type_resolution.mt:1024`, `store_support.mt:572`), which fix the last two native self-check blockers (`library/std/io.mt:380` and `library/std/process.mt:580`).
- **WSL temp files**: `/tmp/bt*`, `/tmp/t_smoke.mt`, `/tmp/*_probe_bak.mt` cleaned up; `/root/wt/mettle` synced to clean sources.

## Summary of Fixes Committed in This Pass

### 1. Frontend — Types, Generics & Interfaces
- **`compiler/frontend/src/types/type_registry.mt`** (`register_application_product`): Guarded `id.index < declarations[id.module_index].products.len()` to prevent a `SIGABRT` out-of-bounds panic when `intern_product_application` registers a pending `ProductId`.
- **`compiler/frontend/src/types/type_resolution.mt`**:
  - Unwrapped `TypeSources` -> `TypeBorrow` -> `TypeGroup`, read `view.operation` for mutability, and mapped unsized borrow targets (`Text`, `[T]`, `any Trait`, or substituted unsized type params) to `registry.store.byte_slice_pointer(access).id()` (fixes `library/core/text.mt:834`).
  - `fill_erased_shapes`: Replaced `table.some_instance(index)` with `table.some_witness_method(index, shape.name)` so `ErasedMethod` parameter signatures are not lost when `some_instance` picks a `register_generic_witness` entry with an empty `methods` map (fixes `library/std/io.mt:380`).
- **`compiler/frontend/src/interface_solving/interfaces.mt`**: Added `some_witness_method(interface_index, method_name)` scanning `ordinary` and `fallbacks` for an instance that actually defines `method_name`.
- **`compiler/types/src/native.mt`** (`text_backing_of`): Fixed native text backing detection (`core/char.mt:254`).
- **`compiler/frontend/src/generics/applications.mt`**: Generic application instantiation/substitution fixes for native self-check (`graph.mt:358`, `lock.mt:187`, `constants.mt:1504`, `expansion.mt:346`, `vec.mt:940`).
- **`compiler/frontend/src/main.mt`**: Supporting frontend declarations/wiring for the self-check fixes.

### 2. Frontend — Body & Call Checking
- **`compiler/frontend/src/checking/erasure.mt`**: Added `erased_method_in` to resolve erased witness methods on a target interface or its parents.
- **`compiler/frontend/src/checking/calls.mt`**:
  - Handled `E.(I).method(...)` dispatch on erased type parameters via `interface_application` + `erased_method_in` (`library/std/io.mt:380`).
  - Fixed `hdr_idx` lookup for `DoublePointer` return upgrade to resolve via `target_scope.definition_ids` rather than assuming `parameter_owners[target.index]` is a `function_headers` index (`library/std/process.mt:578`).
- **`compiler/frontend/src/checking/store_support.mt`**: Accepted `vp.payload.same(TypeId.usize())` for `ValueType.DoublePointer` in `store_matches_legacy`, matching `main.mt:1771` and `nominal_types.mt:1200` which encodes nested `ptr<read ptr<T>>` parameters as `ThinPointer(access, Scalar.Usize)` (`library/std/process.mt:580`).
- **`compiler/frontend/src/checking/statement_checks.mt`**, **`places.mt`**, **`body_checking.mt`**, **`receiver_calls.mt`**, **`value_checks.mt`**:
  - Allowed field-by-field initialization of delayed-init owned product locals (`library/alloc/vec.mt:99-100`).
  - Fixed receiver-call, value-check, and body-check `TypeStore` mismatches uncovered during self-check.

### 3. Middle Lowering & Driver
- **`compiler/middle/src/match_arms.mt`**: Added lowering for owned-enum `NodeKind.PatternOr` arms via `lower_nested_pattern` (fixes `compiler/frontend/src/main.mt:2720`).
- **`compiler/middle/src/main.mt`** (`eval_simple_index`): Added `NodeKind.Index` alongside `NodeKind.Field` via `storage_place(..., idx_id, false)` (fixes `compiler/ir/src/borrow_origins.mt:1849`).
- **`compiler/middle/src/expressions.mt`**: Guarded delayed-init `LocalEvent.Declare` emission with `builder.types.product_of(decl_ty).is_none()` so product locals keep zero-init + `Work.Bind` for field-by-field initialization (`library/alloc/vec.mt:100`).
- **`compiler/driver/src/main.mt`** & **`compiler/driver/lock.mettle`**: Driver fix + refreshed lockfile checksums.

## Remaining Work (Step-by-Step)

### 1. Rebuild `/root/wt/mettle/dev/mettle` & Run Native Self-Check
Use `fast-seed` to build `/root/wt/mettle/dev/mettle` with the final 3 edits included (~6–10 min):
```bash
wsl -e bash -lc 'cd /mnt/d/mettle && METTLE_REF="$HOME/mettle-wsl/build/fast-seed/mettle" bash tools/native/dev.sh'
```
*(Optional faster ~2 min 2-step bootstrap: temporarily stub `io.mt:380` (`return`) and `process.mt:580` (`.cast<usize>()`) in `$W` only (with `trap` restore), build `/tmp/mettle-stage1` using existing `$W/dev/mettle`, restore `$W`, verify `/tmp/mettle-stage1 check` on unmodified sources, then run `METTLE_REF=/tmp/mettle-stage1 bash tools/native/dev.sh`.)*

Then verify full native self-check passes on unmodified sources:
```bash
wsl -e bash -lc 'cd /mnt/d/mettle && source tools/native/env.sh && "$W/dev/mettle" check "$W/compiler/driver" --library-dir "$W/library"'
```
Once self-check passes, cache the native binary for fast ~50s rebuilds:
```bash
wsl -e bash -lc 'source /mnt/d/mettle/tools/native/env.sh && cp "$W/dev/mettle" /tmp/mettle-ref'
```

### 2. Run Full Test Suites & 3-Stage Self-Host Verification
```bash
# Test suites (source-run, source-fail, std, alloc)
wsl -e bash -lc 'cd /mnt/d/mettle && bash tools/native/tests.sh'

# 3-stage self-host & native-gaps sweep
wsl -e bash -lc 'cd /mnt/d/mettle && METTLE_REF=/tmp/mettle-ref bash tools/native/verify.sh'
```

### 3. Run Targeted Tests for Recent Changes
- Resident `serve` cached + `--no-cache`
- LSP incremental diagnostics
- `sort_by` / `sort_by_key`
- Over-aligned `@align(32)` / `@align(64)` spills

### 4. Cleanup
- Remove `/tmp/mettle-ref` (and `/tmp/mettle-stage1` if used) and delete this `HANDOVER.md` once all suites and 3-stage verification pass.

## Environment & Quirks Reminder
- `/root/ref/mettle` does not exist; use `METTLE_REF="$HOME/mettle-wsl/build/fast-seed/mettle"` (or cached `/tmp/mettle-ref` once self-check passes).
- Strip `\r` when piping PowerShell here-strings into `wsl -e bash -s`.
- Ref-compiler quirks: no destructuring enum payloads inside tuple patterns; no `let _ = borrowed_param`; no trailing `|` at end of match-arm line; crate root uses `internal fn`; interface impls use `extend Type implements Interface { ... }`.
