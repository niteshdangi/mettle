import alloc.hash_map.Map
import alloc.vec.List
import nylon_ir.VerifiedProgram
import nylon_ir.borrow_check.LoanViolation
import nylon_frontend as frontend
import nylon_middle.{ BorrowSummaryCache, borrow_message, check_initialization, check_initialization_reporting, check_initialization_with_queries, lower }

pub import nylon_frontend.{ CheckError, CheckPhase, CheckReason, ReportedError, is_several_errors, LibraryRoot, ModuleLink, ModuleVisibility, QueryStats, SourceFile, SourceModule, TestFunction, source_file, active_items, expand_modules, imported_module_candidates, module_declarations, library_references, prepare_test_functions, refresh_inline_items, shadows_library }
pub import nylon_middle.{ BorrowGap, BorrowGapKind, LoweringError }

pub type QueryCache {
    frontend: frontend.QueryCache
    borrows: BorrowSummaryCache
}

extend QueryCache {
    pub static fn new(): QueryCache {
        QueryCache(frontend.QueryCache.new(), BorrowSummaryCache.new())
    }
}

pub copy enum CompileError { Check(CheckError), Lower(LoweringError) }

pub fn borrow_error(span: nylon_foundation.Span, violation: LoanViolation, origin: nylon_foundation.Span?): CheckError {
    let reason = match violation {
        LoanViolation.ReadConflict => CheckReason.ReadConflict,
        LoanViolation.ExclusiveConflict => CheckReason.ExclusiveConflict,
        _ => CheckReason.Ownership
    }
    CheckError(CheckPhase.Ownership, span, borrow_message(violation), reason).with_related(origin)
}

fn lowering_error(error: LoweringError): CompileError {
    if let LoweringError.Invalid(invalid) = error, let nylon_ir.Violation.UninitializedResult = invalid.violation {
        return CompileError.Check(CheckError(CheckPhase.Type, invalid.span, "constructor field may be uninitialized"))
    }
    if let LoweringError.Borrow(span, violation, origin) = error {
        return CompileError.Check(borrow_error(span, violation, origin))
    }
    if let LoweringError.BorrowGap(_) = error {
        return CompileError.Lower(error)
    }
    if let LoweringError.SummaryRemapMiss(_) = error {
        return CompileError.Lower(error)
    }
    if let LoweringError.DelayedBinding(span, repeated, path) = error {
        if repeated {
            return CompileError.Check(CheckError(CheckPhase.Type, span, "cannot assign immutable binding more than once", CheckReason.ImmutableReassignment))
        }
        return CompileError.Check(CheckError(CheckPhase.Type, span, "binding may be uninitialized", CheckReason.UninitializedBinding).with_related(path))
    }
    if let LoweringError.Uninitialized(span, at) = error {
        CompileError.Check(CheckError(CheckPhase.Ownership, span, "binding may have been moved", CheckReason.MovedBinding).with_related(present(at)))
    } else { CompileError.Lower(error) }
}

fn lowering_report(error: LoweringError): ReportedError {
    let check = match lowering_error(error) {
        CompileError.Check(check) => check,
        CompileError.Lower(LoweringError.BorrowGap(gap)) => CheckError(CheckPhase.Feature, gap.span, "borrow checker cannot translate this construct yet"),
        CompileError.Lower(LoweringError.Unsupported(span, reason)) => CheckError(CheckPhase.Feature, span, reason.message()),
        CompileError.Lower(LoweringError.Inconsistent(span)) => CheckError(CheckPhase.Feature, span, "internal compiler error: inconsistent lowering facts"),
        CompileError.Lower(LoweringError.Invalid(issue)) => CheckError(CheckPhase.Feature, issue.span, "internal compiler error: invalid IR"),
        CompileError.Lower(LoweringError.SummaryRemapMiss(at)) => CheckError(CheckPhase.Feature, at.or(nylon_foundation.Span.no_source()),
            "internal compiler error: cached borrow summaries no longer match the program; clear the query cache and retry"),
        CompileError.Lower(LoweringError.Borrow(span, violation, origin)) => borrow_error(span, violation, origin),
        CompileError.Lower(LoweringError.DelayedBinding(span, repeated, path)) => {
            if repeated { CheckError(CheckPhase.Type, span, "cannot assign immutable binding more than once", CheckReason.ImmutableReassignment) }
            else { CheckError(CheckPhase.Type, span, "binding may be uninitialized", CheckReason.UninitializedBinding).with_related(path) }
        },
        CompileError.Lower(LoweringError.Uninitialized(span, at)) => CheckError(CheckPhase.Ownership, span, "binding may have been moved", CheckReason.MovedBinding).with_related(present(at))
    }
    ReportedError(check, alloc.string.from_text(""))
}

pub fn check_modules(read sources: List<SourceModule>, read mounts: List<Map<List<u8>, usize>>,
    executable: bool, read libraries: Map<List<u8>, usize>): Unit throws CompileError {
    var detail = alloc.string.from_text("")
    try check_modules_with_detail(sources, mounts, executable, mut detail, libraries)
}

pub fn check_modules_with_detail(read sources: List<SourceModule>, read mounts: List<Map<List<u8>, usize>>,
    executable: bool, mut detail: alloc.string.String, read libraries: Map<List<u8>, usize>): Unit throws CompileError {
    var checked = match take capture frontend.check_modules_with_detail(sources, mounts, executable, mut detail, libraries) {
        success(checked) => checked,
        failure(error) => throw CompileError.Check(error)
    }
    if let failure(error) = take capture check_initialization(sources, mut checked) { throw lowering_error(error) }
}

// As check_modules_with_detail, going on past independent semantic errors. `report_gaps` also
// continues through independent lowering and borrow failures; each report is left in `extra`.
pub fn check_modules_reporting(read sources: List<SourceModule>, read mounts: List<Map<List<u8>, usize>>,
    executable: bool, mut detail: alloc.string.String, mut extra: List<ReportedError>,
    read libraries: Map<List<u8>, usize>, report_gaps: bool = false): Unit throws CompileError {
    var checked = match take capture frontend.check_modules_reporting(sources, mounts, executable, mut detail, mut extra, libraries) {
        success(checked) => checked,
        failure(error) => throw CompileError.Check(error)
    }
    if report_gaps {
        var reported = List<LoweringError>()
        if let failure(error) = take capture check_initialization_reporting(sources, mut checked, mut reported) {
            if reported.is_empty() { throw lowering_error(error) }
            let start = extra.len()
            for index in 0usize..reported.len() { extra.push(lowering_report(reported[index])) }
            throw CompileError.Check(frontend.several_errors(extra[start].error.span))
        }
    } else if let failure(error) = take capture check_initialization(sources, mut checked) { throw lowering_error(error) }
}

pub fn check_modules_with_queries(read sources: List<SourceModule>, read mounts: List<Map<List<u8>, usize>>,
    executable: bool, mut detail: alloc.string.String, read libraries: Map<List<u8>, usize>,
    config_fingerprint: u64, mut queries: QueryCache): QueryStats throws CompileError {
    let (checked_raw, next_snapshot_raw, stats, reused_fns, spec_keys_by_fn) = match take capture frontend.check_modules_with_queries(
        sources, mounts, executable, mut detail, libraries, config_fingerprint, queries.frontend) {
        success(tuple) => take tuple,
        failure(error) => throw CompileError.Check(error)
    }
    var checked = take checked_raw
    var next_snapshot = take next_snapshot_raw
    var next_borrows = match take capture check_initialization_with_queries(
        sources, mut checked, reused_fns, spec_keys_by_fn, queries.borrows, true) {
        success(summaries) => take summaries,
        failure(error) => throw lowering_error(error)
    }
    // Validate canonicalizable borrow summaries and remap carried-forward entries into next_borrows.store.
    let kept_fns = next_snapshot.function_keys()
    for fn_k in kept_fns.as_slice() {
        let m = fn_k.0
        let f = fn_k.1
        let has_new = next_borrows.fn_effects.contains_key((m + 0usize, f + 0usize))
        if has_new {
            let valid = if let present(eff) = next_borrows.fn_effects.get((m + 0usize, f + 0usize)) {
                eff.can_canonicalize_types(next_borrows.store)
            } else { false }
            if !valid {
                let _ = next_borrows.fn_effects.remove((m + 0usize, f + 0usize))
                next_snapshot.remove_function(m, f)
            }
        } else {
            let remapped = if let present(eff) = queries.borrows.fn_effects.get((m + 0usize, f + 0usize)) {
                eff.remap_types(queries.borrows.store, mut next_borrows.store)
            } else { none }
            match take remapped {
                present(eff) => {
                    let _ = next_borrows.fn_effects.insert((m + 0usize, f + 0usize), take eff)
                },
                none => {
                    next_snapshot.remove_function(m, f)
                }
            }
        }
    }
    let kept_specs = next_snapshot.instance_keys()
    for sp_k in kept_specs.as_slice() {
        let has_new = next_borrows.spec_effects.contains_key(sp_k)
        if has_new {
            let valid = if let present(eff) = next_borrows.spec_effects.get(sp_k) {
                eff.can_canonicalize_types(next_borrows.store)
            } else { false }
            if !valid {
                let _ = next_borrows.spec_effects.remove(sp_k)
                next_snapshot.remove_instance(sp_k)
            }
        } else {
            let remapped = if let present(eff) = queries.borrows.spec_effects.get(sp_k) {
                eff.remap_types(queries.borrows.store, mut next_borrows.store)
            } else { none }
            match take remapped {
                present(eff) => {
                    let sk_copy = (sp_k.0, sp_k.1, sp_k.2, sp_k.3.as_slice().to_vec())
                    let _ = next_borrows.spec_effects.insert(take sk_copy, take eff)
                },
                none => {
                    next_snapshot.remove_instance(sp_k)
                }
            }
        }
    }
    queries.frontend.commit(take next_snapshot)
    queries.borrows = take next_borrows
    stats
}

pub fn compile_modules(read sources: List<SourceModule>, read mounts: List<Map<List<u8>, usize>>,
    executable: bool, read libraries: Map<List<u8>, usize>): VerifiedProgram throws CompileError {
    var detail = alloc.string.from_text("")
    try compile_modules_with_detail(sources, mounts, executable, mut detail, libraries)
}

pub fn compile_modules_with_detail(read sources: List<SourceModule>, read mounts: List<Map<List<u8>, usize>>,
    executable: bool, mut detail: alloc.string.String, read libraries: Map<List<u8>, usize>): VerifiedProgram throws CompileError {
    var checked = match take capture frontend.check_modules_with_detail(sources, mounts, executable, mut detail, libraries) {
        success(checked) => checked,
        failure(error) => throw CompileError.Check(error)
    }
    match take capture lower(sources, mut checked) {
        success(verified) => verified,
        failure(error) => throw lowering_error(error)
    }
}

// As compile_modules_with_detail, going on past independent semantic errors: when several were found,
// CompileError.Check(several_errors()) is thrown and each error, with its detail, is left in `extra`.
pub fn compile_modules_reporting(read sources: List<SourceModule>, read mounts: List<Map<List<u8>, usize>>,
    executable: bool, mut detail: alloc.string.String, mut extra: List<ReportedError>,
    read libraries: Map<List<u8>, usize>): VerifiedProgram throws CompileError {
    var checked = match take capture frontend.check_modules_reporting(sources, mounts, executable, mut detail, mut extra, libraries) {
        success(checked) => checked,
        failure(error) => throw CompileError.Check(error)
    }
    match take capture lower(sources, mut checked) {
        success(verified) => verified,
        failure(error) => throw lowering_error(error)
    }
}
