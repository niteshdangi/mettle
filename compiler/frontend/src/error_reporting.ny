import alloc.string.String
import alloc.vec.{ List }
import core.text.{ Text }
import nylon_foundation.Span
import nylon_syntax.{ NodeKind }
import nylon_types.{ Pointee }
import super.{ Body, CheckError, CheckPhase, CheckReason, Declarations, ReportedError, SourceModule, TypeMismatch, ValueType, source_file }
import super.syntax_access.{ node }

// Migration bridge for remaining sites. New decisions must use a reason, not a message; remove
// entries here as their producers migrate to explicit reasons (including all spellings they emit).
internal fn legacy_reason(phase: CheckPhase, read message: Text): CheckReason {
    match phase {
        CheckPhase.Feature => {
            if message.as_bytes() == b"native semantic checking does not support this construct yet" { CheckReason.Unsupported }
            else if message.as_bytes() == b"several errors were reported" { CheckReason.SeveralErrors }
            else if message.as_bytes() == b"unsupported expression in native required constant" { CheckReason.UnsupportedConstantExpression }
            else if message.as_bytes() == b"unsupported operator in native required constant" { CheckReason.UnsupportedFeature }
            else if message.as_bytes() == b"native generic calls require explicit scalar type arguments" { CheckReason.UnsupportedFeature }
            else if message.as_bytes() == b"generic nominal associated constant requires a concrete owner type"[..] { CheckReason.GenericPrecheck }
            else { CheckReason.Legacy }
        },
        CheckPhase.Constant => {
            if message.as_bytes() == b"non-const function cannot be called in a constant expression" { CheckReason.NonConstCall }
            else if message.as_bytes() == b"integer overflow in constant expression" { CheckReason.ConstantOverflow }
            else if message.as_bytes() == b"required integer constant overflows" { CheckReason.RequiredConstantOverflow }
            else if message.as_bytes() == b"integer overflow in required constant" { CheckReason.RequiredConstantOverflow }
            else { CheckReason.Legacy }
        },
        CheckPhase.Name => {
            if message.as_bytes() == b"ambiguous import" { CheckReason.AmbiguousImport } else { CheckReason.Legacy }
        },
        CheckPhase.Type => {
            if message.as_bytes() == b"unsatisfied interface obligation: type does not implement this interface"[..] { CheckReason.UnsatisfiedInterface }
            else if message.as_bytes() == b"array size exceeds target address space" { CheckReason.ArraySize }
            else if message.as_bytes() == b"unsized value requires a view or a metadata-supporting owner" { CheckReason.UnsizedValue }
            else if message.as_bytes() == b"scalar type does not match the expected type" { CheckReason.ScalarMismatch }
            else if message.as_bytes() == b"required integer constant overflows" { CheckReason.RequiredConstantOverflow }
            else { CheckReason.Legacy }
        },
        CheckPhase.Limit => {
            if message.as_bytes() == b"array size exceeds target address space" { CheckReason.ArraySize } else { CheckReason.Legacy }
        },
        _ => CheckReason.Legacy
    }
}

internal fn same_error(first: CheckError, second: CheckError): bool {
    (first.phase as u32) == (second.phase as u32) && first.span.source == second.span.source && first.span.begin == second.span.begin &&
        first.span.end == second.span.end && first.reason.is(second.reason) && first.message == second.message
}

// Records an error of one item with the detail its check left, clearing that detail for the next
// item. A repeat of an error already recorded (the same failure reached again) is dropped.
internal fn record_error(mut reported: List<ReportedError>, error: CheckError, mut detail: String): Unit {
    let text = core.mem.replace(mut detail, alloc.string.from_text(""))
    for index in 0usize..reported.len() {
        if same_error(reported[index].error, error) { return }
    }
    reported.push(ReportedError(error, take text))
}

// The error thrown once checking stops after recording errors. Every recorded error travels in the
// caller's `extra` list with its own detail; the seed compiler tracks a recorded error as a view of
// the list, so a recorded error is never itself returned or thrown.
pub fn several_errors(span: Span): CheckError {
    CheckError(CheckPhase.Feature, span, "several errors were reported", CheckReason.SeveralErrors)
}

// Errors that make a required-constant evaluation give up without failing the whole check: the
// constant is then evaluated again by a later, more capable pass. Producer and matcher live here
// so this sentinel stays distinct from a true unsupported feature.
pub fn unsupported_constant_expression(span: Span): CheckError {
    CheckError(CheckPhase.Feature, span, "unsupported expression in native required constant", CheckReason.UnsupportedConstantExpression)
}

pub fn non_const_call_in_constant(span: Span): CheckError {
    CheckError(CheckPhase.Constant, span, "non-const function cannot be called in a constant expression", CheckReason.NonConstCall)
}

pub fn is_constant_fallback(error: CheckError): bool {
    error.reason.is(CheckReason.UnsupportedConstantExpression) || error.reason.is(CheckReason.NonConstCall)
}

pub fn is_several_errors(error: CheckError): bool {
    error.reason.is(CheckReason.SeveralErrors)
}

// Moves every recorded error, with its detail, to the end of `extra`, in the order recorded. The
// records are moved whole: an error copied out of the list would be tracked as a view of it.
internal fn move_reported(mut reported: List<ReportedError>, mut extra: List<ReportedError>): Unit {
    extra.append(mut reported)
}

// The report of a specialization nested past the limit, naming the generic function instantiated.
internal fn specialization_limit_detail(read sources: List<SourceModule>, read declarations: List<Declarations>,
    module_index: usize, index: usize, read reason: Text): String {
    var out = alloc.string.from_text(reason)
    out.push_str(" while instantiating '")
    let source = source_file(sources, module_index)
    let parsed = read source.syntax
    let bytes = source.bytes.as_slice()
    let item = node(parsed, declarations[module_index].function_headers[index].declaration)
    for position in item.children.begin..item.children.end {
        let part = node(parsed, parsed.children[position as usize])
        if part.kind.is(NodeKind.Name) {
            let spelled = bytes[part.span.begin as usize..part.span.end as usize].to_vec()
            out.push_str(String.from_utf8_lossy(spelled.as_slice()).as_text())
            break
        }
    }
    out.push_str("'")
    out
}

// Whether a place's pointee is a slice: a `[T]` view stays a view, not a thin pointer.
internal fn is_slice_pointee(read store: nylon_types.TypeStore, pointee: Pointee): bool {
    if let Pointee.Store(placed) = pointee { return store.is_slice(placed) }
    false
}

internal fn record_type_mismatch(mut body: Body, expected: ValueType, actual: ValueType, span: Span): Unit {
    body.mismatch = present(TypeMismatch(span, expected, actual))
}
