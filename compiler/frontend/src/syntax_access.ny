import alloc.vec.{ List, with_capacity }
import core.text.{ FromStr, from_utf8_unchecked }
import nylon_foundation.Span
import nylon_syntax.{ NodeId, NodeKind, Parsed, SyntaxNode }
import nylon_types.{ Scalar }
import super.{ CheckError, CheckPhase, CheckReason, ValueType }
import super.integers.{ integer_type }

internal fn unsupported(span: Span): CheckError {
    CheckError(CheckPhase.Feature, span, "native semantic checking does not support this construct yet", CheckReason.Unsupported)
}

internal fn unsupported_reason(span: Span, reason: CheckReason): CheckError {
    CheckError(CheckPhase.Feature, span, "native semantic checking does not support this construct yet", reason)
}

internal fn node(read parsed: Parsed, id: NodeId): SyntaxNode {
    parsed.nodes[id.index as usize]
}

internal fn child(read parsed: Parsed, parent: SyntaxNode, index: u32): NodeId {
    if index >= parent.children.end - parent.children.begin {
        panic("syntax child index out of range")
    }
    parsed.children[(parent.children.begin + index) as usize]
}

internal fn name(read bytes: [u8], read parsed: Parsed, item: SyntaxNode): List<u8> throws CheckError {
    let present(identifier) = parsed.tokens[item.tokens.begin as usize].identifier(bytes) else {
        throw unsupported_reason(item.span, CheckReason.SyntaxIdentifier)
    }
    identifier
}

internal fn root_node(read parsed: Parsed): SyntaxNode throws CheckError {
    let present(root_id) = parsed.root else {
        if !parsed.diagnostics.issues.is_empty() {
            let at = parsed.diagnostics.issues[0usize].span
            if at.has_source() { throw unsupported_reason(at, CheckReason.SyntaxRoot) }
        }
        if !parsed.tokens.is_empty() {
            let at = parsed.tokens[0usize].span
            if at.has_source() { throw unsupported_reason(at, CheckReason.SyntaxRoot) }
        }
        throw unsupported_reason(Span.no_source(), CheckReason.SyntaxRoot)
    }
    let root = node(parsed, root_id)
    if parsed.diagnostics.error_count != 0 { throw unsupported_reason(root.span, CheckReason.SyntaxErrors) }
    root
}

internal fn scalar_type(read bytes: [u8], annotation: SyntaxNode): Scalar throws CheckError {
    if !annotation.kind.is(NodeKind.TypeName) || annotation.children.end - annotation.children.begin != 1u32 {
        throw unsupported_reason(annotation.span, CheckReason.ScalarAnnotation)
    }
    try scalar_spelling(bytes, annotation.span)
}

internal fn scalar_spelling(read bytes: [u8], span: Span): Scalar throws CheckError {
    let present(scalar) = primitive_scalar(read bytes[span.begin as usize..span.end as usize]) else {
        throw unsupported_reason(span, CheckReason.ScalarSpelling)
    }
    scalar
}

internal fn primitive_scalar(read spelling: [u8]): Scalar? {
    if read spelling == b"bool" { present(Scalar.Bool) }
    else if read spelling == b"char" { present(Scalar.Char) }
    else if read spelling == b"Unit" { present(Scalar.Unit) }
    else if read spelling == b"f32" { present(Scalar.F32) }
    else if read spelling == b"f64" { present(Scalar.F64) }
    else { integer_type(spelling) }
}

internal fn floating_literal(read spelling: [u8], expected: ValueType?, span: Span): (Scalar, u64) throws CheckError {
    var end = spelling.len()
    var suffix: Scalar? = none
    if end >= 3usize && spelling[end - 3usize] == b'f' {
        if spelling[end - 2usize] == b'3' && spelling[end - 1usize] == b'2' {
            suffix = present(Scalar.F32)
            end -= 3usize
        } else if spelling[end - 2usize] == b'6' && spelling[end - 1usize] == b'4' {
            suffix = present(Scalar.F64)
            end -= 3usize
        }
    }
    let scalar = if let present(explicit) = suffix { explicit }
        else if let present(ValueType.Concrete(Scalar.F32)) = expected { Scalar.F32 }
        else { Scalar.F64 }
    var clean = with_capacity<u8>(end)
    for index in 0usize..end {
        let byte = spelling[index]
        if byte == b'_' { continue }
        clean.push(byte)
    }
    let text = unsafe { from_utf8_unchecked(clean.as_slice()) }
    if scalar.is(Scalar.F32) {
        let success(value) = capture f32.(FromStr).from_str(text) else {
            throw CheckError(CheckPhase.Lex, span, "invalid floating-point literal")
        }
        (Scalar.F32, value.to_bits() as u64)
    } else {
        let success(value) = capture f64.(FromStr).from_str(text) else {
            throw CheckError(CheckPhase.Lex, span, "invalid floating-point literal")
        }
        (Scalar.F64, value.to_bits())
    }
}
