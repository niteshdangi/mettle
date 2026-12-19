import alloc.hash_map.{ Map, Set }
import alloc.vec.{ List }
import core.text.Text
import nylon_foundation.{ Span }
import nylon_frontend.{ CheckedModule, SourceModule, source_file }
import nylon_types.{ DataType, Scalar }
import nylon_types.store.records.{ TypeField, TypeId }
import super.borrow_lowering.program.{ enrich_async_coro_fields, lower_borrow_program_with_reused, restore_async_coro_fields }
import nylon_ir.borrow_effects.FunctionEffects
import nylon_ir.borrow_loans.{ check_program_with_summaries }
import super.{ BorrowGap, BorrowSummaryCache, LoweringError }
import super.function_lowering.{ lower_function }
import super.value_helpers.{ borrow_message }

internal fn private_error(error: DataType?): DataType? {
    // The unreachable failure arm still needs a representable private payload.
    if let present(value) = error, value.is_scalar(Scalar.Never) { present(DataType.from_scalar(Scalar.Unit)) } else { error }
}

internal fn static_array_ids(read checked: List<CheckedModule>): Map<usize, usize> {
    var ids = Map<usize, usize>()
    if !checked.is_empty() {
        let arrays = read checked[0usize].constant_arrays
        for index in 0usize..arrays.len() {
            let _ = ids.insert(arrays[index].declaration, index)
        }
    }
    take ids
}

pub fn check_initialization(read sources: List<SourceModule>, mut checked: List<CheckedModule>): Unit throws LoweringError {
    let empty_reused = Set<(usize, usize)>()
    let empty_specs = Map<(usize, usize), (usize, bool, usize, List<(usize, usize, usize)>)>()
    let empty_cache = BorrowSummaryCache.new()
    let _ = try check_initialization_with_queries(sources, mut checked, empty_reused, empty_specs, empty_cache, false)
}

// Records independent failures before throwing the first initialization failure, or the first borrow failure.
pub fn check_initialization_reporting(read sources: List<SourceModule>, mut checked: List<CheckedModule>,
    mut reported: List<LoweringError>): Unit throws LoweringError {
    let empty_reused = Set<(usize, usize)>()
    let empty_specs = Map<(usize, usize), (usize, bool, usize, List<(usize, usize, usize)>)>()
    let empty_cache = BorrowSummaryCache.new()
    let _ = try check_initialization_impl(sources, mut checked, empty_reused, empty_specs, empty_cache, false, true, mut reported)
}

pub fn check_initialization_with_queries(read sources: List<SourceModule>, mut checked: List<CheckedModule>,
    read reused_fns: Set<(usize, usize)>,
    read spec_keys_by_fn: Map<(usize, usize), (usize, bool, usize, List<(usize, usize, usize)>)>,
    read prev_summaries: BorrowSummaryCache, record_summaries: bool = true): BorrowSummaryCache throws LoweringError {
    var reported = List<LoweringError>()
    try check_initialization_impl(sources, mut checked, reused_fns, spec_keys_by_fn, prev_summaries, record_summaries, false, mut reported)
}

fn check_initialization_impl(read sources: List<SourceModule>, mut checked: List<CheckedModule>,
    read reused_fns: Set<(usize, usize)>,
    read spec_keys_by_fn: Map<(usize, usize), (usize, bool, usize, List<(usize, usize, usize)>)>,
    read prev_summaries: BorrowSummaryCache, record_summaries: bool, report_gaps: bool,
    mut reported: List<LoweringError>): BorrowSummaryCache throws LoweringError {
    let arrays = static_array_ids(checked)
    var store = if checked.is_empty() { nylon_types.TypeStore.new() }
        else { core.mem.replace(mut checked[0usize].types, nylon_types.TypeStore.new()) }
    var first_error: LoweringError? = none
    let keep_going = report_gaps || std.env.var_os(std.ffi.os_str_from_text("NYLON_LOWERING_NOTES")).is_present()
    for index in 0usize..checked.len() {
        let facts = read checked[index]
        for function in 0usize..facts.bodies.len() {
            let body = read facts.bodies[function]
            if body.expression_count() == 0usize { continue }
            let signature = read facts.functions[function]
            let closure_env = if let present(eid) = facts.closure_envs.get(function) { present(*eid) } else { none }
            if signature.result_source.is_none(), let present(id) = store.mut_product_place(signature.result) {
                match take capture lower_function(sources, index, body, signature, checked, mut store, arrays, none, closure_env) {
                    success(lowered) => {
                        if let failure(error) = capture nylon_ir.verify_result_initialization(lowered, checked[id.module_index].products[id.index].fields.len()) {
                            report_lowering_error(sources, LoweringError.Invalid(error))
                            if report_gaps { reported.push(LoweringError.Invalid(error)) }
                            if first_error.is_none() { first_error = present(LoweringError.Invalid(error)) }
                            if !keep_going { break }
                        }
                    },
                    failure(error) => {
                        report_lowering_error(sources, error)
                        if report_gaps { let copied = error; reported.push(copied) }
                        if first_error.is_none() { first_error = present(error) }
                        if !keep_going { break }
                    }
                }
            } else if body.has_place_takes() {
                if let failure(error) = take capture lower_function(sources, index, body, signature, checked, mut store, arrays, none, closure_env) {
                    report_lowering_error(sources, error)
                    if report_gaps { let copied = error; reported.push(copied) }
                    if first_error.is_none() { first_error = present(error) }
                    if !keep_going { break }
                }
            }
        }
        if first_error.is_present() && !keep_going { break }
    }
    if !checked.is_empty() { checked[0usize].types = take store }
    if let present(error) = first_error {
        // Keep going into the borrow pass too, so its rejections show in the same run.
        if keep_going {
            if let failure(borrow) = take capture report_borrows_with_queries(sources, mut checked, reused_fns, spec_keys_by_fn, prev_summaries, false, report_gaps, mut reported) {
                report_lowering_error(sources, borrow)
            }
        }
        throw error
    }
    try report_borrows_with_queries(sources, mut checked, reused_fns, spec_keys_by_fn, prev_summaries, record_summaries, report_gaps, mut reported)
}

// Runs the borrow IR checker. Both `check` and `lower` invoke this so semantic
// acceptance and rejection are identical between checking and compilation.
internal fn report_borrows(read sources: List<SourceModule>, mut checked: List<CheckedModule>): Unit throws LoweringError {
    let empty_reused = Set<(usize, usize)>()
    let empty_specs = Map<(usize, usize), (usize, bool, usize, List<(usize, usize, usize)>)>()
    let empty_cache = BorrowSummaryCache.new()
    var reported = List<LoweringError>()
    let _ = try report_borrows_with_queries(sources, mut checked, empty_reused, empty_specs, empty_cache, false, false, mut reported)
}

// Hands the type store back to the first module after borrow analysis. Every exit of the analysis
// goes through here, so an early `throw` cannot forget to restore the async coroutine fields or to
// put the store back.
fn return_store(mut checked: List<CheckedModule>, take saved: List<(TypeId, List<TypeField>)>, take store: nylon_types.TypeStore): Unit {
    var owned = take store
    restore_async_coro_fields(take saved, mut owned)
    checked[0usize].types = take owned
}

internal fn report_borrows_with_queries(read sources: List<SourceModule>, mut checked: List<CheckedModule>,
    read reused_fns: Set<(usize, usize)>,
    read spec_keys_by_fn: Map<(usize, usize), (usize, bool, usize, List<(usize, usize, usize)>)>,
    read prev_summaries: BorrowSummaryCache, record_summaries: bool, report_gaps: bool,
    mut reported: List<LoweringError>): BorrowSummaryCache throws LoweringError {
    if checked.is_empty() { return BorrowSummaryCache.new() }
    var store = core.mem.replace(mut checked[0usize].types, nylon_types.TypeStore.new())
    let coro_saved = enrich_async_coro_fields(sources, checked, mut store)
    var gaps = List<BorrowGap>()
    var offsets = List<usize>()
    var program = lower_borrow_program_with_reused(sources, checked, mut store, mut gaps, reused_fns, mut offsets)
    var cached_summaries = List<FunctionEffects?>()
    var remap_failure: Span? = none
    var remap_failed = false
    if !reused_fns.is_empty() {
        for _ in 0usize..program.functions.len() { cached_summaries.push(none) }
        for m in 0usize..checked.len() {
            for f in 0usize..checked[m].functions.len() {
                if !reused_fns.contains((m + 0usize, f + 0usize)) { continue }
                let idx = offsets[m] + f
                if idx >= cached_summaries.len() { continue }
                var remapped: FunctionEffects? = none
                if let present(sk) = spec_keys_by_fn.get((m + 0usize, f + 0usize)) {
                    if let present(eff) = prev_summaries.spec_effects.get(sk) {
                        remapped = eff.remap_types(prev_summaries.store, mut store)
                    }
                } else if let present(eff) = prev_summaries.fn_effects.get((m + 0usize, f + 0usize)) {
                    remapped = eff.remap_types(prev_summaries.store, mut store)
                }
                match take remapped {
                    present(eff) => {
                        cached_summaries[idx] = present(take eff)
                    },
                    none => {
                        if !remap_failed { remap_failure = function_span(sources, m, checked[m].functions[f].declaration.index as usize) }
                        remap_failed = true
                    }
                }
            }
        }
    }
    if remap_failed {
        return_store(mut checked, take coro_saved, take store)
        if report_gaps { reported.push(LoweringError.SummaryRemapMiss(remap_failure)) }
        throw LoweringError.SummaryRemapMiss(remap_failure)
    }
    var out_summaries = List<FunctionEffects>()
    let errors = check_program_with_summaries(mut program, store, cached_summaries, mut out_summaries)
    for index in 0usize..gaps.len() {
        report_lowering_issue(sources, "borrow checker cannot translate this yet", gaps[index].code(), gaps[index].span)
        if report_gaps { record_gap(mut reported, gaps[index]) }
    }
    if !errors.is_empty() {
        return_store(mut checked, take coro_saved, take store)
        if report_gaps {
            for index in 0usize..errors.len() {
                reported.push(LoweringError.Borrow(errors[index].span, errors[index].violation, errors[index].origin))
            }
        }
        // The legacy notes list the other rejections; the first is still the error thrown.
        if std.env.var_os(std.ffi.os_str_from_text("NYLON_LOWERING_NOTES")).is_present() {
            for index in 1usize..errors.len() {
                report_lowering_error(sources, LoweringError.Borrow(errors[index].span, errors[index].violation, errors[index].origin))
            }
        }
        throw LoweringError.Borrow(errors[0usize].span, errors[0usize].violation, errors[0usize].origin)
    }
    if !gaps.is_empty() {
        return_store(mut checked, take coro_saved, take store)
        throw LoweringError.BorrowGap(gaps[0usize])
    }
    var next_cache = BorrowSummaryCache.new()
    if record_summaries {
        next_cache.store = take store
        for m in 0usize..checked.len() {
            for f in 0usize..checked[m].functions.len() {
                let idx = offsets[m] + f
                if idx >= out_summaries.len() { continue }
                if let present(sk) = spec_keys_by_fn.get((m + 0usize, f + 0usize)) {
                    let sk_copy = (sk.0, sk.1, sk.2, sk.3.as_slice().to_vec())
                    let _ = next_cache.spec_effects.insert(take sk_copy, out_summaries[idx].duplicate())
                } else {
                    let _ = next_cache.fn_effects.insert((m + 0usize, f + 0usize), out_summaries[idx].duplicate())
                }
            }
        }
    } else {
        return_store(mut checked, take coro_saved, take store)
    }
    take next_cache
}

internal fn record_gap(mut reported: List<LoweringError>, gap: BorrowGap): Unit {
    for index in 0usize..reported.len() {
        if let LoweringError.BorrowGap(previous) = reported[index],
            previous.span.source == gap.span.source && previous.span.begin == gap.span.begin && previous.span.end == gap.span.end &&
            previous.kind.is(gap.kind) && previous.module_index == gap.module_index && previous.function_index == gap.function_index { return }
    }
    reported.push(LoweringError.BorrowGap(gap))
}

// Prints one lowering failure with its line and source text, so a run can list them all.
internal fn report_lowering_issue(read sources: List<SourceModule>, read kind: Text, code: u32, span: Span): Unit {
    // Opt-in, so ordinary diagnostics stay unchanged: set NYLON_LOWERING_NOTES.
    if std.env.var_os(std.ffi.os_str_from_text("NYLON_LOWERING_NOTES")).is_none() { return }
    print_issue(sources, kind, code, span)
}

internal fn print_issue(read sources: List<SourceModule>, read kind: Text, code: u32, span: Span): Unit {
    if !span.has_source() {
        std.io.eprint(f"nylon: note: {kind} ({code})\n")
        return
    }
    let index = span.source as usize
    if index >= sources.len() || sources[index].content.is_none() {
        std.io.eprint(f"nylon: note: {kind} ({code}) at source {span.source}:{span.begin}\n")
        return
    }
    let bytes = source_file(sources, index).bytes.as_slice()
    let begin = (span.begin as usize).min(bytes.len())
    var end = (span.end as usize).min(bytes.len())
    if end > begin + 100usize { end = begin + 100usize }
    var line = 1usize
    for position in 0usize..begin { if bytes[position] == b'\n' { line += 1usize } }
    let text = match core.text.from_utf8(bytes.split_at(end).0.split_at(begin).1) {
        success(valid) => valid,
        failure(_) => ""
    }
    std.io.eprint(f"nylon: note: {kind} ({code}) at source {span.source} line {line}: {text}\n")
}

internal fn function_span(read sources: List<SourceModule>, module_index: usize, declaration: usize): Span? {
    if module_index >= sources.len() { return none }
    let file = sources[module_index].file
    if file >= sources.len() { return none }
    let present(source) = sources[file].content.as_view() else { return none }
    if declaration < source.syntax.nodes.len() {
        let at = source.syntax.nodes[declaration].span
        if at.has_source() { return present(at) }
    }
    none
}

internal fn report_lowering_error(read sources: List<SourceModule>, error: LoweringError): Unit {
    match error {
        LoweringError.Inconsistent(span) => report_lowering_issue(sources, "inconsistent lowering facts", 0u32, span),
        LoweringError.Unsupported(span, reason) => report_lowering_issue(sources, reason.message(), 0u32, span),
        LoweringError.Invalid(issue) => report_lowering_issue(sources, "invalid IR", issue.violation as u32, issue.span),
        LoweringError.Borrow(span, violation, _) => report_lowering_issue(sources, borrow_message(violation), 0u32, span),
        LoweringError.BorrowGap(gap) => report_lowering_issue(sources, "borrow checker gap", gap.code(), gap.span),
        LoweringError.SummaryRemapMiss(at) => {
            if let present(span) = at { print_issue(sources, "cached borrow summaries no longer match the program", 0u32, span) }
            else { print_issue(sources, "cached borrow summaries no longer match the program", 0u32, Span.no_source()) }
        },
        LoweringError.DelayedBinding(span, _, _) => report_lowering_issue(sources, "invalid delayed initialization", 0u32, span),
        LoweringError.Uninitialized(span, _) => report_lowering_issue(sources, "uninitialized value", 0u32, span)
    }
}
