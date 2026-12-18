import alloc.hash_map.Set
import alloc.vec.{ List, with_capacity }
import core.text.Text
import nylon_foundation.{ Diagnostics, Span }
import nylon_syntax.{ Kind, NodeId, NodeKind, Parsed, SyntaxNode, byte_string, character_value, text_literal }
import nylon_types.{ EnumId, Scalar, TypeIdentity }
import super.super.{ source_file, Binding, BodyFacts, CheckError, CheckPhase, Constant, ConstantType, IntegerMethod, SourceFile, SourceModule, ValueType, child, floating_literal, integer, integer_type, name, node, operator_span, primitive_scalar, scalar_type, unsupported }
import super.super.types.nominal_types.layout_representation
import super.declaration_syntax.enum_discriminant

pub fn supports(kind: NodeKind): bool {
    match kind {
        NodeKind.Integer | NodeKind.Floating | NodeKind.Boolean | NodeKind.Character | NodeKind.Byte => true,
        NodeKind.Text | NodeKind.Name | NodeKind.Field | NodeKind.Unit => true,
        NodeKind.Group | NodeKind.Cast | NodeKind.Unary | NodeKind.Binary | NodeKind.Index | NodeKind.Capture => true,
        NodeKind.Call | NodeKind.Tuple | NodeKind.Array | NodeKind.Repeat | NodeKind.If | NodeKind.Match => true,
        NodeKind.Block | NodeKind.Binding | NodeKind.Assign | NodeKind.Return | NodeKind.Present => true,
        NodeKind.Throw | NodeKind.Try | NodeKind.Success | NodeKind.Failure => true,
        NodeKind.While | NodeKind.Loop | NodeKind.For | NodeKind.Break => true,
        NodeKind.None | NodeKind.Unsafe | NodeKind.Condition | NodeKind.Conditions | NodeKind.DefaultValue => true,
        _ => false
    }
}

fn signed_number(scalar: Scalar, bits: u128): i128 {
    let shift = 128u32 - scalar.integer_width()
    ((bits << shift) as i128) >> shift
}

fn overflow(span: Span): CheckError {
    CheckError(CheckPhase.Constant, span, "required integer constant overflows")
}

// Inside a const fn body the seed reports overflow as a constant-expression failure.
fn evaluated_binary(read spelling: [u8], left_type: Scalar, right_type: Scalar,
    left: u128, right: u128, span: Span, depth: usize): u128 throws CheckError {
    match capture binary(spelling, left_type, right_type, left, right, span) {
        success(bits) => bits,
        failure(error) => {
            if depth > 0usize && error.message == "required integer constant overflows" {
                throw CheckError(CheckPhase.Constant, error.span, "integer overflow in constant expression")
            }
            throw error
        }
    }
}

fn checked_signed_bits(scalar: Scalar, result: i128?, span: Span): u128 throws CheckError {
    let present(value) = result else { throw overflow(span) }
    let bits = value as u128 & scalar.integer_mask()
    if signed_number(scalar, bits) != value { throw overflow(span) }
    bits
}

internal fn binary(read spelling: [u8], left_type: Scalar, right_type: Scalar,
    left: u128, right: u128, span: Span): u128 throws CheckError {
    let operator = read spelling[..]
    if left_type.is_float() {
        if left_type.is(Scalar.F32) {
            let a = f32.from_bits(left as u32)
            let b = f32.from_bits(right as u32)
            if operator == b"+" { return (a + b).to_bits() as u128 }
            if operator == b"-" { return (a - b).to_bits() as u128 }
            if operator == b"*" { return (a * b).to_bits() as u128 }
            if operator == b"/" { return (a / b).to_bits() as u128 }
            if operator == b"%" { return (a % b).to_bits() as u128 }
            if operator == b"==" { return (a == b) as u128 }
            if operator == b"!=" { return (a != b) as u128 }
            if operator == b"<" { return (a < b) as u128 }
            if operator == b"<=" { return (a <= b) as u128 }
            if operator == b">" { return (a > b) as u128 }
            if operator == b">=" { return (a >= b) as u128 }
        } else {
            let a = f64.from_bits(left as u64)
            let b = f64.from_bits(right as u64)
            if operator == b"+" { return (a + b).to_bits() as u128 }
            if operator == b"-" { return (a - b).to_bits() as u128 }
            if operator == b"*" { return (a * b).to_bits() as u128 }
            if operator == b"/" { return (a / b).to_bits() as u128 }
            if operator == b"%" { return (a % b).to_bits() as u128 }
            if operator == b"==" { return (a == b) as u128 }
            if operator == b"!=" { return (a != b) as u128 }
            if operator == b"<" { return (a < b) as u128 }
            if operator == b"<=" { return (a <= b) as u128 }
            if operator == b">" { return (a > b) as u128 }
            if operator == b">=" { return (a >= b) as u128 }
        }
        throw CheckError(CheckPhase.Feature, span, "unsupported operator in native required constant")
    }
    if operator == b"&&" || operator == b"||" { return right }
    if operator == b"==" { return (left == right) as u128 }
    if operator == b"!=" { return (left != right) as u128 }
    if operator == b"&" { return left & right }
    if operator == b"|" { return left | right }
    if operator == b"^" { return left ^ right }
    if left_type.is(Scalar.Char) {
        if operator == b"<" { return (left < right) as u128 }
        if operator == b"<=" { return (left <= right) as u128 }
        if operator == b">" { return (left > right) as u128 }
        if operator == b">=" { return (left >= right) as u128 }
    }
    let width = left_type.integer_width()
    if operator == b"<" || operator == b"<=" || operator == b">" || operator == b">=" {
        if left_type.is(Scalar.Bool) || width == 0u32 {
            throw CheckError(CheckPhase.Constant, span, "ordering operator does not apply to bool")
        }
        let sign = if left_type.is_signed() { 1u128 << (width - 1u32) } else { 0u128 }
        let a = left ^ sign
        let b = right ^ sign
        if operator == b"<" { return (a < b) as u128 }
        if operator == b"<=" { return (a <= b) as u128 }
        if operator == b">" { return (a > b) as u128 }
        return (a >= b) as u128
    }
    if width == 0u32 {
        throw CheckError(CheckPhase.Feature, span, "unsupported operator in native required constant")
    }
    if operator == b"<<" || operator == b">>" {
        if right >= width as u128 || (right_type.is_signed() && signed_number(right_type, right) < 0i128) {
            throw CheckError(CheckPhase.Constant, span, "invalid shift in constant expression")
        }
        let count = right as u32
        let value = if operator == b"<<" { left << count }
            else if left_type.is_signed() { (signed_number(left_type, left) >> count) as u128 }
            else { left >> count }
        return value & left_type.integer_mask()
    }
    let division = operator == b"/" || operator == b"%"
    if division && right == 0u128 {
        throw CheckError(CheckPhase.Constant, span, "division by zero in constant expression")
    }
    if left_type.is_signed() {
        let a = signed_number(left_type, left)
        let b = signed_number(left_type, right)
        if operator == b"+" { return try checked_signed_bits(left_type, a.checked_add(b), span) }
        if operator == b"-" { return try checked_signed_bits(left_type, a.checked_sub(b), span) }
        if operator == b"*" { return try checked_signed_bits(left_type, a.checked_mul(b), span) }
        if division {
            if b == -1i128 && left == 1u128 << (width - 1u32) { throw overflow(span) }
            return (if operator == b"/" { a / b } else { a % b }) as u128 & left_type.integer_mask()
        }
    } else {
        if operator == b"/" { return left / right }
        if operator == b"%" { return left % right }
        if operator == b"+" || operator == b"-" || operator == b"*" {
            let result = if operator == b"+" { left.checked_add(right) }
                else if operator == b"-" { left.checked_sub(right) }
                else { left.checked_mul(right) }
            let present(bits) = result else { throw overflow(span) }
            if bits > left_type.integer_mask() { throw overflow(span) }
            return bits
        }
    }
    throw CheckError(CheckPhase.Feature, span, "unsupported operator in native required constant")
}

pub copy enum Value { Bits(u128), Identity(TypeIdentity), Text(usize, Span) }

enum EvalValue {
    Bits(Scalar, u128),
    OpenInt(u128),
    Identity(TypeIdentity),
    Text(usize, Span),
    Bytes(List<u8>),
    Unit,
    Enum(usize, List<u8>, u128, List<EvalValue>),
    NamedEnum(usize, List<u8>, u128, List<List<u8>>, List<EvalValue>),
    Product(List<List<u8>>, List<EvalValue>, (usize, NodeId)?),
    Tuple(List<EvalValue>),
    Array(List<EvalValue>),
    Optional(bool, List<EvalValue>),
    Outcome(bool, List<EvalValue>),
    LocalView(bool, List<EvalValue>),
    Uninit,
    NullPtr,
    SlotPtr(bool, bool),
    BytePtr(bool, usize, List<u8>),
    UnsafeCellVal(bool, List<EvalValue>)
}

fn contains_local_view(read val: EvalValue): bool {
    match val {
        EvalValue.LocalView(_, _) => true,
        EvalValue.Enum(_, _, _, fields) => contains_local_view_list(fields),
        EvalValue.NamedEnum(_, _, _, _, fields) => contains_local_view_list(fields),
        EvalValue.Product(_, fields, _) => contains_local_view_list(fields),
        EvalValue.Tuple(fields) => contains_local_view_list(fields),
        EvalValue.Array(fields) => contains_local_view_list(fields),
        EvalValue.Optional(_, fields) => contains_local_view_list(fields),
        EvalValue.Outcome(_, fields) => contains_local_view_list(fields),
        EvalValue.UnsafeCellVal(_, fields) => contains_local_view_list(fields),
        _ => false
    }
}

fn contains_local_view_list(read fields: List<EvalValue>): bool {
    for item in fields.as_slice() {
        if contains_local_view(item) { return true }
    }
    false
}

type EvalState {
    values: List<Value?>
    eval_cache: List<EvalValue?>
    visiting: List<bool>
    steps: usize
    panic_direct: bool
    type_env: List<(List<u8>, List<u8>)>
}

// Values compared structurally by `==` and `!=` rather than as bits.
fn is_aggregate_eval(read value: EvalValue): bool {
    match value {
        EvalValue.Identity(_) | EvalValue.Enum(_, _, _, _) | EvalValue.Optional(_, _) => true,
        EvalValue.Text(_, _) | EvalValue.Bytes(_) | EvalValue.Unit => true,
        _ => false
    }
}

fn clone_eval(read value: EvalValue): EvalValue {
    match value {
        EvalValue.Bits(s, b) => EvalValue.Bits(s, b),
        EvalValue.OpenInt(b) => EvalValue.OpenInt(b),
        EvalValue.Identity(id) => EvalValue.Identity(id),
        EvalValue.Text(m, sp) => EvalValue.Text(m, sp),
        EvalValue.Bytes(bs) => EvalValue.Bytes(bs.as_slice().to_vec()),
        EvalValue.Unit => EvalValue.Unit,
        EvalValue.Enum(m, variant, bits, fields) => {
            var copied = with_capacity<EvalValue>(fields.len())
            for item in fields.as_slice() { copied.push(clone_eval(item)) }
            EvalValue.Enum(m, variant.as_slice().to_vec(), bits, take copied)
        },
        EvalValue.NamedEnum(m, variant, bits, names, fields) => {
            var c_names = with_capacity<List<u8>>(names.len())
            for nm in names.as_slice() { c_names.push(nm.as_slice().to_vec()) }
            var copied = with_capacity<EvalValue>(fields.len())
            for item in fields.as_slice() { copied.push(clone_eval(item)) }
            EvalValue.NamedEnum(m, variant.as_slice().to_vec(), bits, take c_names, take copied)
        },
        EvalValue.Outcome(ok, fields) => {
            var copied = with_capacity<EvalValue>(fields.len())
            for item in fields.as_slice() { copied.push(clone_eval(item)) }
            EvalValue.Outcome(ok, take copied)
        },
        EvalValue.Product(names, fields, drop_info) => {
            var c_names = with_capacity<List<u8>>(names.len())
            for nm in names.as_slice() { c_names.push(nm.as_slice().to_vec()) }
            var copied = with_capacity<EvalValue>(fields.len())
            for item in fields.as_slice() { copied.push(clone_eval(item)) }
            EvalValue.Product(take c_names, take copied, drop_info)
        },
        EvalValue.Tuple(fields) => {
            var copied = with_capacity<EvalValue>(fields.len())
            for item in fields.as_slice() { copied.push(clone_eval(item)) }
            EvalValue.Tuple(take copied)
        },
        EvalValue.Array(elems) => {
            var copied = with_capacity<EvalValue>(elems.len())
            for item in elems.as_slice() { copied.push(clone_eval(item)) }
            EvalValue.Array(take copied)
        },
        EvalValue.Optional(present_flag, payload) => {
            var copied = with_capacity<EvalValue>(payload.len())
            for item in payload.as_slice() { copied.push(clone_eval(item)) }
            EvalValue.Optional(present_flag, take copied)
        },
        EvalValue.LocalView(writable, inner) => {
            var copied = with_capacity<EvalValue>(inner.len())
            for item in inner.as_slice() { copied.push(clone_eval(item)) }
            EvalValue.LocalView(writable, take copied)
        },
        EvalValue.Uninit => EvalValue.Uninit,
        EvalValue.NullPtr => EvalValue.NullPtr,
        EvalValue.SlotPtr(w, inited) => EvalValue.SlotPtr(w, inited),
        EvalValue.BytePtr(w, off, bs) => EvalValue.BytePtr(w, off, bs.as_slice().to_vec()),
        EvalValue.UnsafeCellVal(inited, inner) => {
            var copied = with_capacity<EvalValue>(inner.len())
            for item in inner.as_slice() { copied.push(clone_eval(item)) }
            EvalValue.UnsafeCellVal(inited, take copied)
        }
    }
}

fn eval_to_public(read val: EvalValue): Value? {
    match val {
        EvalValue.Bits(_, bits) => present(Value.Bits(bits)),
        EvalValue.OpenInt(bits) => present(Value.Bits(bits)),
        EvalValue.Unit => present(Value.Bits(0u128)),
        EvalValue.Identity(id) => present(Value.Identity(id)),
        EvalValue.Text(m, sp) => present(Value.Text(m, sp)),
        EvalValue.Enum(_, _, bits, fields) => {
            if fields.is_empty() { present(Value.Bits(bits)) } else { none }
        },
        _ => none
    }
}

fn eval_bits(read val: EvalValue, span: Span): (Scalar, u128) throws CheckError {
    match val {
        EvalValue.Bits(s, b) => (s, b),
        EvalValue.OpenInt(b) => (Scalar.U128, b),
        EvalValue.Unit => (Scalar.Unit, 0u128),
        EvalValue.Enum(_, _, b, fields) => {
            if !fields.is_empty() {
                throw CheckError(CheckPhase.Type, span, "expected scalar or fieldless enum constant")
            }
            (Scalar.I32, b)
        },
        EvalValue.Identity(_) => throw CheckError(CheckPhase.Type, span, "type identities support equality comparisons only"),
        _ => throw CheckError(CheckPhase.Type, span, "expected scalar constant value")
    }
}

fn eval_equal(read sources: List<SourceModule>, read left: EvalValue, read right: EvalValue, span: Span): bool throws CheckError {
    match read left {
        EvalValue.Bits(sa, a) => {
            match read right {
                EvalValue.Bits(sb, b) => {
                    if sa.is(Scalar.F32) || sb.is(Scalar.F32) {
                        f32.from_bits(a as u32) == f32.from_bits(b as u32)
                    } else if sa.is(Scalar.F64) || sb.is(Scalar.F64) {
                        f64.from_bits(a as u64) == f64.from_bits(b as u64)
                    } else { a == b }
                },
                _ => throw CheckError(CheckPhase.Type, span, "type identities support equality comparisons only")
            }
        },
        EvalValue.Unit => {
            match read right {
                EvalValue.Unit => true,
                _ => throw CheckError(CheckPhase.Type, span, "type identities support equality comparisons only")
            }
        },
        EvalValue.Identity(a) => {
            match read right {
                EvalValue.Identity(b) => a.key() == b.key(),
                _ => throw CheckError(CheckPhase.Type, span, "type identities support equality comparisons only")
            }
        },
        EvalValue.Enum(m1, n1, b1, f1) => {
            match read right {
                EvalValue.Enum(m2, n2, b2, f2) => {
                    if m1 != m2 || b1 != b2 || n1.as_slice() != n2.as_slice() || f1.len() != f2.len() { return false }
                    for i in 0usize..f1.len() {
                        if !(try eval_equal(sources, read f1[i], read f2[i], span)) { return false }
                    }
                    true
                },
                _ => throw CheckError(CheckPhase.Type, span, "type identities support equality comparisons only")
            }
        },
        EvalValue.Optional(p1, v1) => {
            match read right {
                EvalValue.Optional(p2, v2) => {
                    if p1 != p2 { return false }
                    if !p1 { return true }
                    if v1.len() != v2.len() { return false }
                    try eval_equal(sources, read v1[0usize], read v2[0usize], span)
                },
                _ => throw CheckError(CheckPhase.Type, span, "type identities support equality comparisons only")
            }
        },
        EvalValue.Text(m1, sp1) => {
            match read right {
                EvalValue.Text(m2, sp2) => {
                    var d1 = Diagnostics()
                    var d2 = Diagnostics()
                    let s1 = source_file(sources, m1).bytes.as_slice()
                    let s2 = source_file(sources, m2).bytes.as_slice()
                    let t1 = text_literal(read s1[sp1.begin as usize..sp1.end as usize], sp1, mut d1).or(List<u8>())
                    let t2 = text_literal(read s2[sp2.begin as usize..sp2.end as usize], sp2, mut d2).or(List<u8>())
                    t1.as_slice() == t2.as_slice()
                },
                _ => throw CheckError(CheckPhase.Type, span, "type identities support equality comparisons only")
            }
        },
        EvalValue.Bytes(b1) => {
            match read right {
                EvalValue.Bytes(b2) => b1.as_slice() == b2.as_slice(),
                _ => throw CheckError(CheckPhase.Type, span, "type identities support equality comparisons only")
            }
        },
        _ => throw CheckError(CheckPhase.Type, span, "type identities support equality comparisons only")
    }
}

fn find_const_fn_in_scope(read sources: List<SourceModule>, scope: usize, read fn_name: [u8]): (usize, SyntaxNode)? throws CheckError {
    let source = source_file(sources, scope)
    let parsed = read source.syntax
    let bytes = source.bytes.as_slice()
    for decl in sources[scope].items.as_slice() {
        let item = node(parsed, decl.id)
        if !item.kind.is(NodeKind.Function) { continue }
        var offset = decl.offset
        let count = item.children.end - item.children.begin
        var is_const = false
        while offset < count {
            let part = node(parsed, child(parsed, item, offset))
            if part.kind.is(NodeKind.Visibility) { offset += 1u32; continue }
            if part.kind.is(NodeKind.Modifier) {
                if read bytes[part.span.begin as usize..part.span.end as usize] == b"const" { is_const = true }
                offset += 1u32
                continue
            }
            break
        }
        if !is_const || offset >= count { continue }
        let id_node = node(parsed, child(parsed, item, offset))
        if id_node.kind.is(NodeKind.Name),
            let success(sp) = capture name(bytes, parsed, id_node),
            sp.as_slice() == fn_name {
            return present((scope, item))
        }
    }
    none
}

fn find_const_fn(read sources: List<SourceModule>, scope: usize, read fn_name: [u8]): (usize, SyntaxNode)? throws CheckError {
    if let present(found) = try find_const_fn_in_scope(sources, scope, fn_name) { return present(found) }
    if let present((target, spelling)) = try find_imported_name(sources, scope, fn_name, NodeKind.Function, 0usize) {
        return try find_const_fn_in_scope(sources, target, spelling.as_slice())
    }
    none
}

fn find_local_const(read sources: List<SourceModule>, read declarations: List<Constant>, scope: usize, read spelling: [u8]): usize? throws CheckError {
    let source = source_file(sources, scope)
    let parsed = read source.syntax
    let bytes = source.bytes.as_slice()
    var target_init: u32? = none
    for decl in sources[scope].items.as_slice() {
        let item = node(parsed, decl.id)
        if !item.kind.is(NodeKind.Constant) { continue }
        let first = node(parsed, child(parsed, item, decl.offset))
        let offset = decl.offset + (first.kind.is(NodeKind.Visibility) as u32)
        if item.children.end - item.children.begin >= offset + 3u32 {
            let id_node = node(parsed, child(parsed, item, offset))
            if let success(sp) = capture name(bytes, parsed, id_node), sp.as_slice() == spelling {
                target_init = present(child(parsed, item, offset + 2u32).index)
                break
            }
        }
    }
    let present(init_index) = target_init else { return none }
    for pos in 0usize..declarations.len() {
        if declarations[pos].module_index == scope && declarations[pos].initializer.index == init_index {
            return present(pos)
        }
    }
    none
}

fn find_const_in_scope(read sources: List<SourceModule>, read declarations: List<Constant>, scope: usize, read spelling: [u8]): usize? throws CheckError {
    if let present(found) = try find_local_const(sources, declarations, scope, spelling) { return present(found) }
    if let present((target, actual)) = try find_imported_name(sources, scope, spelling, NodeKind.Constant, 0usize) {
        return try find_local_const(sources, declarations, target, actual.as_slice())
    }
    none
}

fn find_non_const_fn_in_scope(read sources: List<SourceModule>, scope: usize, read fn_name: [u8]): bool throws CheckError {
    let source = source_file(sources, scope)
    let parsed = read source.syntax
    let bytes = source.bytes.as_slice()
    for decl in sources[scope].items.as_slice() {
        let item = node(parsed, decl.id)
        if !item.kind.is(NodeKind.Function) { continue }
        var offset = decl.offset
        let count = item.children.end - item.children.begin
        var is_const = false
        while offset < count {
            let part = node(parsed, child(parsed, item, offset))
            if part.kind.is(NodeKind.Visibility) { offset += 1u32; continue }
            if part.kind.is(NodeKind.Modifier) {
                if read bytes[part.span.begin as usize..part.span.end as usize] == b"const" { is_const = true }
                offset += 1u32
                continue
            }
            break
        }
        if is_const || offset >= count { continue }
        let id_node = node(parsed, child(parsed, item, offset))
        if id_node.kind.is(NodeKind.Name),
            let success(sp) = take capture name(bytes, parsed, id_node),
            sp.as_slice() == fn_name {
            return true
        }
    }
    false
}

fn find_non_const_fn(read sources: List<SourceModule>, scope: usize, read fn_name: [u8]): bool throws CheckError {
    if try find_non_const_fn_in_scope(sources, scope, fn_name) { return true }
    if let present((target, spelling)) = try find_imported_name(sources, scope, fn_name, NodeKind.Function, 0usize) {
        return try find_non_const_fn_in_scope(sources, target, spelling.as_slice())
    }
    false
}

fn local_product_field_names(read sources: List<SourceModule>, scope: usize, read prod_name: [u8]): (List<List<u8>>, (usize, NodeId)?)? throws CheckError {
    let source = source_file(sources, scope)
    let parsed = read source.syntax
    let bytes = source.bytes.as_slice()
    for decl in sources[scope].items.as_slice() {
        let item = node(parsed, decl.id)
        if !item.kind.is(NodeKind.Product) { continue }
        let count = item.children.end - item.children.begin
        var offset = decl.offset
        while offset < count {
            let part = node(parsed, child(parsed, item, offset))
            if part.kind.is(NodeKind.Visibility) || part.kind.is(NodeKind.Modifier) { offset += 1u32 } else { break }
        }
        if offset >= count { continue }
        let id_node = node(parsed, child(parsed, item, offset))
        if id_node.kind.is(NodeKind.Name),
            let success(sp) = capture name(bytes, parsed, id_node),
            sp.as_slice() == prod_name {
            var fields = List<List<u8>>()
            var drop_info: (usize, NodeId)? = none
            var fi = offset + 1u32
            if fi < count && node(parsed, child(parsed, item, fi)).kind.is(NodeKind.GenericParameters) { fi += 1u32 }
            if fi < count {
                let members = node(parsed, child(parsed, item, fi))
                if members.kind.is(NodeKind.Members) {
                    for mi in members.children.begin..members.children.end {
                        let fn_node = node(parsed, parsed.children[mi as usize])
                        if fn_node.kind.is(NodeKind.FieldDeclaration) {
                            var f_off = 0u32
                            let f_cnt = fn_node.children.end - fn_node.children.begin
                            while f_off < f_cnt {
                                let field_part = node(parsed, child(parsed, fn_node, f_off))
                                if !field_part.kind.is(NodeKind.Visibility) && !field_part.kind.is(NodeKind.Attribute) { break }
                                f_off += 1u32
                            }
                            if f_off < f_cnt {
                                fields.push(try name(bytes, parsed, node(parsed, child(parsed, fn_node, f_off))))
                            }
                        } else if fn_node.kind.is(NodeKind.Destructor) && fn_node.children.end > fn_node.children.begin {
                            let body_id = parsed.children[(fn_node.children.end - 1u32) as usize]
                            drop_info = present((scope, body_id))
                        }
                    }
                }
            }
            return present((take fields, drop_info))
        }
    }
    none
}

fn find_product_field_names(read sources: List<SourceModule>, scope: usize, read prod_name: [u8]): (List<List<u8>>, (usize, NodeId)?)? throws CheckError {
    match take try local_product_field_names(sources, scope, prod_name) {
        present(found) => { return present(take found) },
        none => {}
    }
    if let present((target, spelling)) = try find_imported_name(sources, scope, prod_name, NodeKind.Product, 0usize) {
        return try local_product_field_names(sources, target, spelling.as_slice())
    }
    none
}

fn local_declaration_name(read sources: List<SourceModule>, scope: usize, read spelling: [u8], kind: NodeKind): bool throws CheckError {
    let source = source_file(sources, scope)
    let parsed = read source.syntax
    let bytes = source.bytes.as_slice()
    for declaration in sources[scope].items.as_slice() {
        let item = node(parsed, declaration.id)
        if !item.kind.is(kind) { continue }
        var offset = declaration.offset
        let count = item.children.end - item.children.begin
        while offset < count {
            let part = node(parsed, child(parsed, item, offset))
            if !part.kind.is(NodeKind.Visibility) && !part.kind.is(NodeKind.Modifier) &&
                !part.kind.is(NodeKind.Attribute) { break }
            offset += 1u32
        }
        if offset < count && (try name(bytes, parsed, node(parsed, child(parsed, item, offset)))).as_slice() == spelling { return true }
    }
    false
}

fn import_path_scope(read sources: List<SourceModule>, scope: usize, read parsed: Parsed, read bytes: [u8],
    path: SyntaxNode, end: u32): usize? throws CheckError {
    var current = scope
    for position in path.children.begin..end {
        let segment = node(parsed, parsed.children[position as usize])
        let spelling = try name(bytes, parsed, segment)
        if position == path.children.begin && spelling.as_slice() == b"main" {
            while let present(parent) = sources[current].parent { current = parent }
            continue
        }
        let present(next) = resolve_module_step(sources, current, spelling.as_slice()) else { return none }
        current = next
    }
    present(current)
}

fn imported_selector(read sources: List<SourceModule>, scope: usize, read spelling: [u8], kind: NodeKind,
    depth: usize): (usize, List<u8>)? throws CheckError {
    if try local_declaration_name(sources, scope, spelling, kind) { return present((scope, spelling.to_vec())) }
    if depth < 16usize { return try find_imported_name(sources, scope, spelling, kind, depth + 1usize) }
    none
}

// Const fn bodies are interpreted from syntax, without the checked bindings of a declaration initializer.
fn find_imported_name(read sources: List<SourceModule>, scope: usize, read spelling: [u8], kind: NodeKind,
    depth: usize): (usize, List<u8>)? throws CheckError {
    if depth >= 16usize { return none }
    let source = source_file(sources, scope)
    let parsed = read source.syntax
    let bytes = source.bytes.as_slice()
    for declaration in sources[scope].items.as_slice() {
        let item = node(parsed, declaration.id)
        if !item.kind.is(NodeKind.Import) { continue }
        let first = node(parsed, child(parsed, item, declaration.offset))
        let offset = declaration.offset + (first.kind.is(NodeKind.Visibility) as u32)
        let path = node(parsed, child(parsed, item, offset))
        let count = item.children.end - item.children.begin
        let selection = if count > offset + 1u32 {
            present(node(parsed, child(parsed, item, offset + 1u32)))
        } else { none }
        if let present(group) = selection, group.kind.is(NodeKind.ImportGroup) {
            let present(target) = try import_path_scope(sources, scope, parsed, bytes, path, path.children.end) else { continue }
            for position in group.children.begin..group.children.end {
                let entry = node(parsed, parsed.children[position as usize])
                let original = try name(bytes, parsed, node(parsed, child(parsed, entry, 0u32)))
                let import_alias = if entry.children.end - entry.children.begin == 2u32 {
                    try name(bytes, parsed, node(parsed, child(parsed, node(parsed, child(parsed, entry, 1u32)), 0u32)))
                } else { original.as_slice().to_vec() }
                if import_alias.as_slice() == spelling {
                    match take try imported_selector(sources, target, original.as_slice(), kind, depth) {
                        present(found) => { return present(take found) },
                        none => {}
                    }
                }
            }
            continue
        }
        if let present(glob) = selection, glob.kind.is(NodeKind.ImportGlob) {
            let present(target) = try import_path_scope(sources, scope, parsed, bytes, path, path.children.end) else { continue }
            match take try imported_selector(sources, target, spelling, kind, depth) {
                present(found) => { return present(take found) },
                none => {}
            }
            continue
        }
        if path.children.begin == path.children.end { continue }
        let end = path.children.end - 1u32
        let present(target) = try import_path_scope(sources, scope, parsed, bytes, path, end) else { continue }
        let original = try name(bytes, parsed, node(parsed, parsed.children[end as usize]))
        let import_alias = if let present(renamed) = selection {
            try name(bytes, parsed, node(parsed, child(parsed, renamed, 0u32)))
        } else { original.as_slice().to_vec() }
        if import_alias.as_slice() == spelling {
            match take try imported_selector(sources, target, original.as_slice(), kind, depth) {
                present(found) => { return present(take found) },
                none => {}
            }
        }
    }
    none
}

fn find_enum_variant(read sources: List<SourceModule>, scope: usize, read enum_name: [u8], read var_name: [u8]): u128? throws CheckError {
    let source = source_file(sources, scope)
    let parsed = read source.syntax
    let bytes = source.bytes.as_slice()
    for decl in sources[scope].items.as_slice() {
        let item = node(parsed, decl.id)
        if !item.kind.is(NodeKind.Enumeration) { continue }
        let count = item.children.end - item.children.begin
        var offset = decl.offset
        while offset < count {
            let part = node(parsed, child(parsed, item, offset))
            if part.kind.is(NodeKind.Visibility) || part.kind.is(NodeKind.Modifier) { offset += 1u32 } else { break }
        }
        if offset >= count { continue }
        let id_node = node(parsed, child(parsed, item, offset))
        if id_node.kind.is(NodeKind.Name),
            let success(sp) = capture name(bytes, parsed, id_node),
            sp.as_slice() == enum_name {
            let explicit = try layout_representation(bytes, parsed, item, decl.offset)
            let tag = if let present(span) = explicit {
                let present(t) = integer_type(read bytes[span.begin as usize..span.end as usize]) else { throw unsupported(span) }
                t
            } else { Scalar.I32 }
            let mask = tag.integer_mask()
            let maximum = if tag.is_signed() { mask >> 1u32 } else { mask }
            var vi = offset + 1u32
            if vi < count && node(parsed, child(parsed, item, vi)).kind.is(NodeKind.GenericParameters) { vi += 1u32 }
            var ordinal = 0u128
            while vi < count {
                let vnode = node(parsed, child(parsed, item, vi))
                if vnode.kind.is(NodeKind.VariantDeclaration) {
                    let vcount = vnode.children.end - vnode.children.begin
                    if vcount >= 2u32 {
                        let last = node(parsed, child(parsed, vnode, vcount - 1u32))
                        if last.kind.is(NodeKind.DefaultValue), last.children.end > last.children.begin {
                            let disc_node = node(parsed, child(parsed, last, 0u32))
                            ordinal = try enum_discriminant(bytes, parsed, disc_node, tag, maximum, mask)
                        }
                    }
                    let v_id = node(parsed, child(parsed, vnode, 0u32))
                    if let success(vsp) = capture name(bytes, parsed, v_id), vsp.as_slice() == var_name {
                        return present(ordinal)
                    }
                    ordinal = (ordinal + 1u128) & mask
                }
                vi += 1u32
            }
        }
    }
    none
}

fn find_extend_const_fn_in_module(read sources: List<SourceModule>, scope: usize,
    read type_name: [u8], read iface_name: [u8], read fn_name: [u8]): (usize, SyntaxNode)? throws CheckError {
    let source = source_file(sources, scope)
    let parsed = read source.syntax
    let bytes = source.bytes.as_slice()
    for decl in sources[scope].items.as_slice() {
        let ext = node(parsed, decl.id)
        if !ext.kind.is(NodeKind.Extension) || ext.children.end <= ext.children.begin { continue }
        let ext_cnt = ext.children.end - ext.children.begin
        var t_off = decl.offset
        if t_off < ext_cnt && node(parsed, child(parsed, ext, t_off)).kind.is(NodeKind.GenericParameters) {
            t_off += 1u32
        }
        if t_off + 1u32 >= ext_cnt { continue }
        let ext_target = node(parsed, child(parsed, ext, t_off))
        let target_head = if (ext_target.kind.is(NodeKind.TypeApply) || ext_target.kind.is(NodeKind.GenericApply)) &&
            ext_target.children.end > ext_target.children.begin {
            node(parsed, child(parsed, ext_target, 0u32))
        } else { ext_target }
        let target_sp = read bytes[target_head.span.begin as usize..target_head.span.end as usize]
        if target_sp != type_name { continue }
        if iface_name.len() != 0usize {
            if t_off + 2u32 >= ext_cnt { continue }
            let iface_node = node(parsed, child(parsed, ext, t_off + 1u32))
            let iface_head = if (iface_node.kind.is(NodeKind.TypeApply) || iface_node.kind.is(NodeKind.GenericApply)) &&
                iface_node.children.end > iface_node.children.begin {
                node(parsed, child(parsed, iface_node, 0u32))
            } else { iface_node }
            let iface_sp = read bytes[iface_head.span.begin as usize..iface_head.span.end as usize]
            if iface_sp != iface_name { continue }
        }
        let members = node(parsed, parsed.children[(ext.children.end - 1u32) as usize])
        for mp in members.children.begin..members.children.end {
            let mnode = node(parsed, parsed.children[mp as usize])
            if !mnode.kind.is(NodeKind.Function) { continue }
            let mcnt = mnode.children.end - mnode.children.begin
            var mo = 0u32
            var is_const = false
            while mo < mcnt {
                let part = node(parsed, child(parsed, mnode, mo))
                if part.kind.is(NodeKind.Attribute) || part.kind.is(NodeKind.Visibility) { mo += 1u32; continue }
                if part.kind.is(NodeKind.Modifier) {
                    if read bytes[part.span.begin as usize..part.span.end as usize] == b"const" { is_const = true }
                    mo += 1u32
                    continue
                }
                break
            }
            if !is_const || mo >= mcnt { continue }
            let id_node = node(parsed, child(parsed, mnode, mo))
            if id_node.kind.is(NodeKind.Name),
                let success(sp) = capture name(bytes, parsed, id_node),
                sp.as_slice() == fn_name {
                return present((scope, mnode))
            }
        }
    }
    none
}

fn find_extend_const_fn(read sources: List<SourceModule>, scope: usize,
    read type_name: [u8], read iface_name: [u8], read fn_name: [u8]): (usize, SyntaxNode)? throws CheckError {
    if let present(found) = try find_extend_const_fn_in_module(sources, scope, type_name, iface_name, fn_name) {
        return present(found)
    }
    for m in 0usize..sources.len() {
        if m == scope { continue }
        if let present(found) = try find_extend_const_fn_in_module(sources, m, type_name, iface_name, fn_name) {
            return present(found)
        }
    }
    none
}

fn resolve_module_step(read sources: List<SourceModule>, scope: usize, read seg: [u8]): usize? {
    if read seg == b"self" { return present(scope) }
    if read seg == b"super" { return sources[scope].parent }
    if let present(link) = sources[scope].modules.get(seg.to_vec()) { return present((*link).index) }
    let probe: List<u8>? = if read seg == b"core" { present(b"panic".to_vec()) }
        else if read seg == b"std" { present(b"time".to_vec()) }
        else if read seg == b"alloc" { present(b"vec".to_vec()) }
        else { none }
    if let present(sub) = probe {
        for i in 0usize..sources.len() {
            if sources[i].parent.is_none() && sources[i].modules.contains_key(sub) {
                return present(i)
            }
        }
    }
    none
}

fn resolve_env(read env: List<(List<u8>, EvalValue)>, read spelling: [u8]): usize? {
    var i = env.len()
    while i > 0usize {
        i -= 1usize
        if env[i].0.as_slice() == spelling { return present(i) }
    }
    none
}

fn bind_eval_pattern(read source: SourceFile, pat_id: NodeId, read value: EvalValue, mut env: List<(List<u8>, EvalValue)>): Unit throws CheckError {
    let parsed = read source.syntax
    let bytes = source.bytes.as_slice()
    let pat = node(parsed, pat_id)
    if pat.kind.is(NodeKind.PatternWildcard) { return }
    if pat.kind.is(NodeKind.Name) {
        env.push((try name(bytes, parsed, pat), clone_eval(value)))
        return
    }
    if pat.kind.is(NodeKind.PatternTuple) {
        let fields = match value {
            EvalValue.Tuple(f) => f.as_slice(),
            EvalValue.Product(_, f, _) => f.as_slice(),
            _ => throw CheckError(CheckPhase.Type, pat.span, "tuple pattern requires a tuple or product value")
        }
        let n = (pat.children.end - pat.children.begin) as usize
        if n != fields.len() { throw CheckError(CheckPhase.Type, pat.span, "tuple pattern arity does not match") }
        for i in 0usize..n {
            try bind_eval_pattern(source, child(parsed, pat, i as u32), read fields[i], mut env)
        }
        return
    }
    throw CheckError(CheckPhase.Feature, pat.span, "unsupported pattern in constant expression")
}

fn match_eval_pattern(read sources: List<SourceModule>, read source: SourceFile, module_index: usize,
    pat_id: NodeId, read value: EvalValue, mut env: List<(List<u8>, EvalValue)>): bool throws CheckError {
    let parsed = read source.syntax
    let bytes = source.bytes.as_slice()
    let pat = node(parsed, pat_id)
    if pat.kind.is(NodeKind.PatternWildcard) { return true }
    if pat.kind.is(NodeKind.Name) {
        env.push((try name(bytes, parsed, pat), clone_eval(value)))
        return true
    }
    if pat.kind.is(NodeKind.PatternOr) {
        for ci in pat.children.begin..pat.children.end {
            let mark = env.len()
            if try match_eval_pattern(sources, source, module_index, parsed.children[ci as usize], value, mut env) {
                return true
            }
            env.truncate(mark)
        }
        return false
    }
    if pat.kind.is(NodeKind.PatternTuple) {
        let fields = match value {
            EvalValue.Tuple(f) => f.as_slice(),
            EvalValue.Product(_, f, _) => f.as_slice(),
            _ => { return false }
        }
        let n = (pat.children.end - pat.children.begin) as usize
        if n != fields.len() { return false }
        let mark = env.len()
        for i in 0usize..n {
            if !(try match_eval_pattern(sources, source, module_index, child(parsed, pat, i as u32), read fields[i], mut env)) {
                env.truncate(mark)
                return false
            }
        }
        return true
    }
    if pat.kind.is(NodeKind.None) {
        return match read value { EvalValue.Optional(false, _) => true, _ => false }
    }
    if pat.kind.is(NodeKind.PatternVariant) {
        let count = pat.children.end - pat.children.begin
        if count == 0u32 { return false }
        let first = node(parsed, child(parsed, pat, 0u32))
        let first_sp = read bytes[first.span.begin as usize..first.span.end as usize]
        if first_sp == b"present" && count == 2u32 {
            return match read value {
                EvalValue.Optional(true, payload) => {
                    if payload.is_empty() { return false }
                    try match_eval_pattern(sources, source, module_index, child(parsed, pat, 1u32), read payload[0usize], mut env)
                },
                _ => false
            }
        }
        if first_sp == b"none" && count == 1u32 {
            return match read value { EvalValue.Optional(false, _) => true, _ => false }
        }
        if (first_sp == b"success" || first_sp == b"failure") && count == 2u32 {
            let want_ok = first_sp == b"success"
            return match read value {
                EvalValue.Outcome(ok, payload) => {
                    if ok != want_ok || payload.is_empty() { return false }
                    try match_eval_pattern(sources, source, module_index, child(parsed, pat, 1u32), read payload[0usize], mut env)
                },
                _ => false
            }
        }
        match read value {
            EvalValue.Enum(_, var_name, _, fields) => {
                var delimiter = pat.tokens.end
                for index in pat.tokens.begin..pat.tokens.end {
                    let token = parsed.tokens[index as usize]
                    if token.kind.is(Kind.Symbol) && read bytes[token.span.begin as usize..token.span.end as usize] == b"(" {
                        delimiter = index
                        break
                    }
                }
                var path_end = 0u32
                while path_end < count && node(parsed, child(parsed, pat, path_end)).tokens.begin < delimiter {
                    path_end += 1u32
                }
                if path_end == 0u32 { return false }
                let member = node(parsed, child(parsed, pat, path_end - 1u32))
                let msp = try name(bytes, parsed, member)
                if msp.as_slice() != var_name.as_slice() { return false }
                let sub_count = (count - path_end) as usize
                if sub_count != fields.len() { return false }
                let mark = env.len()
                for i in 0usize..sub_count {
                    if !(try match_eval_pattern(sources, source, module_index, child(parsed, pat, path_end + i as u32), read fields[i], mut env)) {
                        env.truncate(mark)
                        return false
                    }
                }
                return true
            },
            _ => { return false }
        }
    }
    if pat.kind.is(NodeKind.PatternProduct) {
        let count = pat.children.end - pat.children.begin
        if count == 0u32 { return false }
        return match read value {
            EvalValue.NamedEnum(_, var_name, _, fnames, fields) => {
                var delimiter = pat.tokens.end
                for index in pat.tokens.begin..pat.tokens.end {
                    let token = parsed.tokens[index as usize]
                    if token.kind.is(Kind.Symbol) && read bytes[token.span.begin as usize..token.span.end as usize] == b"{" {
                        delimiter = index
                        break
                    }
                }
                var path_end = 0u32
                while path_end < count && node(parsed, child(parsed, pat, path_end)).tokens.begin < delimiter {
                    path_end += 1u32
                }
                if path_end == 0u32 { return false }
                let member = node(parsed, child(parsed, pat, path_end - 1u32))
                let msp = try name(bytes, parsed, member)
                if msp.as_slice() != var_name.as_slice() { return false }
                let mark = env.len()
                for pi in path_end..count {
                    let fnode = node(parsed, child(parsed, pat, pi))
                    if fnode.kind.is(NodeKind.PatternRest) { continue }
                    if !fnode.kind.is(NodeKind.PatternField) { env.truncate(mark); return false }
                    let fname_id = child(parsed, fnode, 0u32)
                    let fname = try name(bytes, parsed, node(parsed, fname_id))
                    let sub_id = if fnode.children.end - fnode.children.begin == 2u32 { child(parsed, fnode, 1u32) } else { fname_id }
                    var matched_field = false
                    for fi in 0usize..fnames.len() {
                        if fnames[fi].as_slice() == fname.as_slice() {
                            if !(try match_eval_pattern(sources, source, module_index, sub_id, read fields[fi], mut env)) {
                                env.truncate(mark)
                                return false
                            }
                            matched_field = true
                            break
                        }
                    }
                    if !matched_field { env.truncate(mark); return false }
                }
                true
            },
            _ => false
        }
    }
    if pat.kind.is(NodeKind.PatternLiteral) {
        let inner = if pat.children.begin < pat.children.end { child(parsed, pat, 0u32) } else { pat_id }
        return try match_literal_node(sources, source, inner, value)
    }
    try match_literal_node(sources, source, pat_id, value)
}

fn match_literal_node(read sources: List<SourceModule>, read source: SourceFile, pat_id: NodeId, read value: EvalValue): bool throws CheckError {
    let parsed = read source.syntax
    let bytes = source.bytes.as_slice()
    let lit = node(parsed, pat_id)
    if lit.kind.is(NodeKind.Boolean) {
        let want = bytes[lit.span.begin as usize] == b't'
        return match read value { EvalValue.Bits(_, b) => (b != 0u128) == want, _ => false }
    }
    if lit.kind.is(NodeKind.Character) || lit.kind.is(NodeKind.Byte) {
        var diagnostics = Diagnostics()
        let present(code) = character_value(read bytes[lit.span.begin as usize..lit.span.end as usize],
            lit.kind.is(NodeKind.Byte), lit.span, mut diagnostics) else { return false }
        return match read value { EvalValue.Bits(_, b) => b == code as u128, _ => false }
    }
    if lit.kind.is(NodeKind.Integer) || lit.kind.is(NodeKind.Unary) {
        var negative = false
        var cur = lit
        if cur.kind.is(NodeKind.Unary) {
            negative = true
            cur = node(parsed, child(parsed, cur, 0u32))
        }
        if !cur.kind.is(NodeKind.Integer) { return false }
        let (_, mag) = try integer(read bytes[cur.span.begin as usize..cur.span.end as usize], cur.span)
        return match read value {
            EvalValue.Bits(sc, b) => {
                let bits = if negative && mag != 0u128 { sc.integer_mask() - mag + 1u128 } else { mag }
                b == bits
            },
            _ => false
        }
    }
    false
}

fn eval_constant(read sources: List<SourceModule>, read declarations: List<Constant>, read bodies: List<BodyFacts>,
    mut state: EvalState, index: usize, at: Span, depth: usize): EvalValue throws CheckError {
    if let present(cached) = state.eval_cache[index].as_view() {
        return clone_eval(cached)
    }
    if state.visiting[index] {
        let decl = declarations[index]
        var message = "cycle in required static initialization"
        var report_span = at
        let src = source_file(sources, decl.module_index)
        for item_ref in sources[decl.module_index].items.as_slice() {
            let item_node = node(src.syntax, item_ref.id)
            if (item_node.kind.is(NodeKind.Constant) || item_node.kind.is(NodeKind.Static)) &&
                item_node.children.end > item_node.children.begin &&
                src.syntax.children[(item_node.children.end - 1u32) as usize].index == decl.initializer.index {
                report_span = item_node.span
                message = "cycle in required static initialization"
                break
            }
            if item_node.kind.is(NodeKind.Extension) && item_node.children.end > item_node.children.begin {
                let members = node(src.syntax, src.syntax.children[(item_node.children.end - 1u32) as usize])
                var found_assoc = false
                for mp in members.children.begin..members.children.end {
                    let mnode = node(src.syntax, src.syntax.children[mp as usize])
                    if mnode.kind.is(NodeKind.Constant) && mnode.children.end > mnode.children.begin &&
                        src.syntax.children[(mnode.children.end - 1u32) as usize].index == decl.initializer.index {
                        report_span = mnode.span
                        message = "cycle in associated constant definition"
                        found_assoc = true
                        break
                    }
                }
                if found_assoc { break }
            }
        }
        throw CheckError(CheckPhase.Constant, report_span, message)
    }
    state.visiting[index] = true
    let declaration = declarations[index]
    let result = if let present(array) = declaration.elements {
        var elems = with_capacity<EvalValue>(array.count)
        if array.repeat {
            let src = source_file(sources, declarations[array.start].module_index)
            let sp = node(src.syntax, declarations[array.start].initializer).span
            let elem = try eval_constant(sources, declarations, bodies, mut state, array.start, sp, depth)
            for _ in 0usize..array.count { elems.push(clone_eval(read elem)) }
        } else {
            for pos in 0usize..array.count {
                let elem_idx = array.start + pos
                let src = source_file(sources, declarations[elem_idx].module_index)
                let sp = node(src.syntax, declarations[elem_idx].initializer).span
                elems.push(try eval_constant(sources, declarations, bodies, mut state, elem_idx, sp, depth))
            }
        }
        EvalValue.Array(take elems)
    } else {
        var env = List<(List<u8>, EvalValue)>()
        var returning = List<EvalValue>()
        try eval_node(sources, declarations, bodies, mut state,
            present(index), declaration.module_index, declaration.initializer, mut env, mut returning, depth)
    }
    state.visiting[index] = false
    if depth == 0usize {
        if match result { EvalValue.LocalView(_, _) => true, _ => false } {
            throw CheckError(CheckPhase.Constant, at,
                "constant pointer is dangling, misaligned or out of bounds")
        }
        if contains_local_view(read result) {
            throw CheckError(CheckPhase.Constant, at,
                "constant result cannot retain a pointer or view of local storage")
        }
    }
    if let present(pub_val) = eval_to_public(read result) {
        state.values[index] = present(pub_val)
    }
    state.eval_cache[index] = present(clone_eval(read result))
    result
}

fn eval_drop_scope(read sources: List<SourceModule>, read declarations: List<Constant>, read bodies: List<BodyFacts>,
    mut state: EvalState, mut env: List<(List<u8>, EvalValue)>, mark: usize, depth: usize): Unit throws CheckError {
    var idx = env.len()
    while idx > mark {
        idx -= 1usize
        let item = clone_eval(read env[idx].1)
        if let EvalValue.Product(_, _, drop_opt) = item, let present(drop_info) = drop_opt {
            var drop_env = List<(List<u8>, EvalValue)>()
            drop_env.push((b"self".to_vec(), clone_eval(read env[idx].1)))
            var drop_ret = List<EvalValue>()
            let _ = try eval_node(sources, declarations, bodies, mut state,
                none, drop_info.0, drop_info.1, mut drop_env, mut drop_ret, depth + 1usize)
        }
    }
    env.truncate(mark)
}

fn eval_field(read sources: List<SourceModule>, read declarations: List<Constant>, read bodies: List<BodyFacts>,
    mut state: EvalState, const_index: usize?, module_index: usize, id: NodeId,
    mut env: List<(List<u8>, EvalValue)>, mut returning: List<EvalValue>, depth: usize): EvalValue throws CheckError {
    let source = source_file(sources, module_index)
    let parsed = read source.syntax
    let bytes = source.bytes.as_slice()
    let item = node(parsed, id)
    let fact_opt = if let present(ci) = const_index, ci < bodies.len() { bodies[ci].expression(id) } else { none }
    if let present(fact) = fact_opt {
        if let present(Binding.Constant(target)) = fact.binding {
            return try eval_constant(sources, declarations, bodies, mut state, target, item.span, depth)
        }
        if let present(Binding.Project(_, member) | Binding.ProjectPlace(_, member)) = fact.binding {
            let base = try eval_node(sources, declarations, bodies, mut state,
                const_index, module_index, child(parsed, item, 0u32), mut env, mut returning, depth)
            return match base {
                EvalValue.Tuple(fields) => clone_eval(read fields[member]),
                EvalValue.Product(_, fields, _) => clone_eval(read fields[member]),
                _ => throw CheckError(CheckPhase.Type, item.span, "cannot project field in constant")
            }
        }
    }
    let base_id = child(parsed, item, 0u32)
    let base_node = node(parsed, base_id)
    let member_node = node(parsed, child(parsed, item, 1u32))
    let member_raw = read bytes[member_node.span.begin as usize..member_node.span.end as usize]
    if base_node.kind.is(NodeKind.Name) {
        let base_sp = try name(bytes, parsed, base_node)
        if let present(scalar) = primitive_scalar(base_sp.as_slice()), scalar.integer_width() != 0u32 {
            let width = scalar.integer_width()
            if member_raw == b"BITS" || member_raw == b"`BITS`" { return EvalValue.Bits(Scalar.U32, width as u128) }
            if member_raw == b"MAX" || member_raw == b"`MAX`" {
                return EvalValue.Bits(scalar, scalar.integer_mask() >> (scalar.is_signed() as u32))
            }
            if member_raw == b"MIN" || member_raw == b"`MIN`" {
                let v = if scalar.is_signed() { 1u128 << (width - 1u32) } else { 0u128 }
                return EvalValue.Bits(scalar, v)
            }
        }
        if base_sp.as_slice() == b"char" {
            if member_raw == b"MAX" || member_raw == b"`MAX`" { return EvalValue.Bits(Scalar.Char, 0x10ffffu128) }
            if member_raw == b"MIN" || member_raw == b"`MIN`" { return EvalValue.Bits(Scalar.Char, 0u128) }
        }
        if let present(scalar) = primitive_scalar(base_sp.as_slice()), scalar.is_float() {
            let f64_ty = scalar.is(Scalar.F64)
            if member_raw == b"MIN" { return EvalValue.Bits(scalar, if f64_ty { 0xffefffffffffffffu64 as u128 } else { 0xff7fffffu64 as u128 }) }
            if member_raw == b"MAX" { return EvalValue.Bits(scalar, if f64_ty { 0x7fefffffffffffffu64 as u128 } else { 0x7f7fffffu64 as u128 }) }
            if member_raw == b"EPSILON" { return EvalValue.Bits(scalar, if f64_ty { 0x3cb0000000000000u64 as u128 } else { 0x34000000u64 as u128 }) }
            if member_raw == b"MIN_POSITIVE" { return EvalValue.Bits(scalar, if f64_ty { 0x0010000000000000u64 as u128 } else { 0x00800000u64 as u128 }) }
            if member_raw == b"NAN" { return EvalValue.Bits(scalar, if f64_ty { 0x7ff8000000000000u64 as u128 } else { 0x7fc00000u64 as u128 }) }
            if member_raw == b"INFINITY" { return EvalValue.Bits(scalar, if f64_ty { 0x7ff0000000000000u64 as u128 } else { 0x7f800000u64 as u128 }) }
            if member_raw == b"NEG_INFINITY" { return EvalValue.Bits(scalar, if f64_ty { 0xfff0000000000000u64 as u128 } else { 0xff800000u64 as u128 }) }
            if member_raw == b"DIGITS" { return EvalValue.Bits(Scalar.U32, if f64_ty { 15u128 } else { 6u128 }) }
            if member_raw == b"MANTISSA_DIGITS" { return EvalValue.Bits(Scalar.U32, if f64_ty { 53u128 } else { 24u128 }) }
            if member_raw == b"RADIX" { return EvalValue.Bits(Scalar.U32, 2u128) }
            if member_raw == b"MIN_EXP" { return EvalValue.Bits(Scalar.I32, (if f64_ty { (-1021i32) as u32 } else { (-125i32) as u32 }) as u128) }
            if member_raw == b"MAX_EXP" { return EvalValue.Bits(Scalar.I32, if f64_ty { 1024u128 } else { 128u128 }) }
            if member_raw == b"MIN_10_EXP" { return EvalValue.Bits(Scalar.I32, (if f64_ty { (-307i32) as u32 } else { (-37i32) as u32 }) as u128) }
            if member_raw == b"MAX_10_EXP" { return EvalValue.Bits(Scalar.I32, if f64_ty { 308u128 } else { 38u128 }) }
        }
        let member_name = try name(bytes, parsed, member_node)
        if let present(disc) = try find_enum_variant(sources, module_index, base_sp.as_slice(), member_name.as_slice()) {
            return EvalValue.Enum(module_index, take member_name, disc, List<EvalValue>())
        }
    }
    let base_val = capture eval_node(sources, declarations, bodies, mut state,
        const_index, module_index, base_id, mut env, mut returning, depth)
    if let success(base) = take base_val {
        match base {
            EvalValue.Tuple(fields) => {
                let (_, idx) = try integer(member_raw, member_node.span)
                if idx as usize >= fields.len() { throw CheckError(CheckPhase.Type, member_node.span, "tuple index out of bounds") }
                return clone_eval(read fields[idx as usize])
            },
            EvalValue.Product(fnames, fields, _) => {
                if let success((_, idx)) = capture integer(member_raw, member_node.span) {
                    if (idx as usize) < fields.len() { return clone_eval(read fields[idx as usize]) }
                    throw CheckError(CheckPhase.Type, member_node.span, "constant product field index out of bounds")
                }
                if member_node.kind.is(NodeKind.Name) {
                    let mname = try name(bytes, parsed, member_node)
                    for fi in 0usize..fnames.len() {
                        if fnames[fi].as_slice() == mname.as_slice() {
                            return clone_eval(read fields[fi])
                        }
                    }
                }
                throw CheckError(CheckPhase.Name, member_node.span, "unknown constant product field")
            },
            EvalValue.Text(m, sp) => {
                if member_raw == b"bytes" {
                    var d = Diagnostics()
                    let sbytes = source_file(sources, m).bytes.as_slice()
                    let decoded = text_literal(read sbytes[sp.begin as usize..sp.end as usize], sp, mut d).or(List<u8>())
                    return EvalValue.Bytes(take decoded)
                }
                throw CheckError(CheckPhase.Type, item.span, "unsupported field access in constant")
            },
            _ => throw CheckError(CheckPhase.Type, item.span, "unsupported field access in constant")
        }
    }
    var mods = List<List<u8>>()
    var cur = base_node
    while cur.kind.is(NodeKind.Field) {
        mods.push(try name(bytes, parsed, node(parsed, child(parsed, cur, 1u32))))
        cur = node(parsed, child(parsed, cur, 0u32))
    }
    if cur.kind.is(NodeKind.Name) {
        mods.push(try name(bytes, parsed, cur))
        mods.reverse()
        var scope = module_index
        var resolved = true
        let member_name = try name(bytes, parsed, member_node)
        for i in 0usize..mods.len() {
            if let present(next_scope) = resolve_module_step(sources, scope, mods[i].as_slice()) {
                scope = next_scope
            } else if i + 1usize == mods.len(),
                let present(disc) = try find_enum_variant(sources, scope, mods[i].as_slice(), member_name.as_slice()) {
                return EvalValue.Enum(scope, take member_name, disc, List<EvalValue>())
            } else {
                resolved = false
                break
            }
        }
        if resolved, let present(target) = try find_const_in_scope(sources, declarations, scope, member_name.as_slice()) {
            return try eval_constant(sources, declarations, bodies, mut state, target, item.span, depth)
        }
        if mods.len() == 1usize {
            let owner_word = mods[0usize].as_slice()
            let src_m = source_file(sources, module_index)
            let pm = read src_m.syntax
            let bm = src_m.bytes.as_slice()
            var assoc_target: usize? = none
            for decl_ref in sources[module_index].items.as_slice() {
                let ext = node(pm, decl_ref.id)
                if !ext.kind.is(NodeKind.Extension) || ext.children.end <= ext.children.begin { continue }
                let ext_target = node(pm, child(pm, ext, decl_ref.offset))
                let target_matches = owner_word == b"Self" ||
                    read bm[ext_target.span.begin as usize..ext_target.span.end as usize] == owner_word
                if !target_matches { continue }
                let members = node(pm, pm.children[(ext.children.end - 1u32) as usize])
                for mp in members.children.begin..members.children.end {
                    let mnode = node(pm, pm.children[mp as usize])
                    if !mnode.kind.is(NodeKind.Constant) || mnode.children.end <= mnode.children.begin { continue }
                    var co = 0u32
                    let cc = mnode.children.end - mnode.children.begin
                    while co < cc {
                        let part = node(pm, child(pm, mnode, co))
                        if !part.kind.is(NodeKind.Visibility) && !part.kind.is(NodeKind.Attribute) && !part.kind.is(NodeKind.Modifier) { break }
                        co += 1u32
                    }
                    if co + 2u32 < cc {
                        let cname_node = node(pm, child(pm, mnode, co))
                        if let success(sp) = capture name(bm, pm, cname_node), sp.as_slice() == member_name.as_slice() {
                            let init_id = child(pm, mnode, co + 2u32)
                            for ci in 0usize..declarations.len() {
                                if declarations[ci].module_index == module_index && declarations[ci].initializer.index == init_id.index {
                                    assoc_target = present(ci)
                                    break
                                }
                            }
                            if assoc_target.is_present() { break }
                        }
                    }
                }
                if assoc_target.is_present() { break }
            }
            if let present(target) = assoc_target {
                return try eval_constant(sources, declarations, bodies, mut state, target, item.span, depth)
            }
        }
    }
    throw CheckError(CheckPhase.Name, item.span, "unresolved field in constant")
}

fn eval_index(read sources: List<SourceModule>, read declarations: List<Constant>, read bodies: List<BodyFacts>,
    mut state: EvalState, const_index: usize?, module_index: usize, id: NodeId,
    mut env: List<(List<u8>, EvalValue)>, mut returning: List<EvalValue>, depth: usize): EvalValue throws CheckError {
    let source = source_file(sources, module_index)
    let parsed = read source.syntax
    let item = node(parsed, id)
    let fact_opt = if let present(ci) = const_index, ci < bodies.len() { bodies[ci].expression(id) } else { none }
    if let present(fact) = fact_opt, let present(Binding.ConstantArrayIndex(target)) = fact.binding {
        let idx_val = try eval_node(sources, declarations, bodies, mut state,
            const_index, module_index, child(parsed, item, 1u32), mut env, mut returning, depth)
        let (_, offset) = try eval_bits(read idx_val, node(parsed, child(parsed, item, 1u32)).span)
        let present(array) = declarations[target].elements else { panic("missing checked array extent") }
        if offset >= array.count as u128 {
            throw CheckError(CheckPhase.Constant, item.span, "array index out of bounds")
        }
        let _ = try eval_constant(sources, declarations, bodies, mut state, target, item.span, depth)
        return try eval_constant(sources, declarations, bodies, mut state, array.start + offset as usize, item.span, depth)
    }
    let base = try eval_node(sources, declarations, bodies, mut state,
        const_index, module_index, child(parsed, item, 0u32), mut env, mut returning, depth)
    let idx_val = try eval_node(sources, declarations, bodies, mut state,
        const_index, module_index, child(parsed, item, 1u32), mut env, mut returning, depth)
    let (_, offset) = try eval_bits(read idx_val, node(parsed, child(parsed, item, 1u32)).span)
    match base {
        EvalValue.Array(elems) => {
            if offset >= elems.len() as u128 {
                throw CheckError(CheckPhase.Constant, item.span, "array index out of bounds")
            }
            clone_eval(read elems[offset as usize])
        },
        EvalValue.Bytes(bs) => {
            if offset >= bs.len() as u128 {
                throw CheckError(CheckPhase.Constant, node(parsed, child(parsed, item, 1u32)).span, "array index out of bounds")
            }
            EvalValue.Bits(Scalar.U8, bs[offset as usize] as u128)
        },
        _ => throw CheckError(CheckPhase.Type, item.span, "cannot index non-array in constant")
    }
}

fn eval_unary(read sources: List<SourceModule>, read declarations: List<Constant>, read bodies: List<BodyFacts>,
    mut state: EvalState, const_index: usize?, module_index: usize, id: NodeId,
    mut env: List<(List<u8>, EvalValue)>, mut returning: List<EvalValue>, depth: usize): EvalValue throws CheckError {
    let source = source_file(sources, module_index)
    let parsed = read source.syntax
    let bytes = source.bytes.as_slice()
    let item = node(parsed, id)
    let span = try operator_span(parsed, item)
    let operator = read bytes[span.begin as usize..span.end as usize]
    let op_node = child(parsed, item, 0u32)
    let val = try eval_node(sources, declarations, bodies, mut state,
        const_index, module_index, op_node, mut env, mut returning, depth)
    if operator == b"take" { return val }
    if operator == b"read" || operator == b"mut" {
        if depth > 0usize {
            var inner_node = node(parsed, op_node)
            while inner_node.kind.is(NodeKind.Group) {
                inner_node = node(parsed, child(parsed, inner_node, 0u32))
            }
            if inner_node.kind.is(NodeKind.Name) {
                let sp = try name(bytes, parsed, inner_node)
                if resolve_env(env, sp.as_slice()).is_present() {
                    return EvalValue.LocalView(operator == b"mut", alloc.vec.from_array([take val]))
                }
            }
        }
        return val
    }
    if operator == b"*" {
        return match take val {
            EvalValue.LocalView(_, inner) => {
                if !inner.is_empty() { clone_eval(read inner[0usize]) } else { EvalValue.Unit }
            },
            EvalValue.BytePtr(_, off, bs) => {
                if off >= bs.len() {
                    throw CheckError(CheckPhase.Constant, item.span, "constant pointer is dangling, misaligned or out of bounds")
                }
                EvalValue.Bits(Scalar.U8, bs[off] as u128)
            },
            EvalValue.NullPtr => {
                throw CheckError(CheckPhase.Constant, item.span, "constant pointer is dangling, misaligned or out of bounds")
            },
            EvalValue.SlotPtr(_, inited) => {
                if !inited {
                    throw CheckError(CheckPhase.Constant, item.span, "constant value is not fully initialized")
                }
                EvalValue.Unit
            },
            _ => throw CheckError(CheckPhase.Feature, item.span, "unsupported pointer dereference in constant")
        }
    }
    let (scalar, bits) = try eval_bits(read val, item.span)
    let is_open = if let EvalValue.OpenInt(_) = val { true } else { false }
    let op_scalar = if let present(ci) = const_index, ci < bodies.len(),
        let present(f) = bodies[ci].expression(op_node), let present(s) = f.scalar { s }
        else if is_open && operator == b"-" { Scalar.I128 }
        else { scalar }
    if operator == b"!" {
        EvalValue.Bits(op_scalar, if op_scalar.is(Scalar.Bool) { (bits == 0u128) as u128 }
            else { bits ^ op_scalar.integer_mask() })
    } else if op_scalar.is(Scalar.F32) {
        EvalValue.Bits(Scalar.F32, bits ^ 0x80000000u128)
    } else if op_scalar.is(Scalar.F64) {
        EvalValue.Bits(Scalar.F64, bits ^ 0x8000000000000000u128)
    } else {
        EvalValue.Bits(op_scalar, try checked_signed_bits(op_scalar, 0i128.checked_sub(signed_number(op_scalar, bits)), item.span))
    }
}

fn eval_cast(read sources: List<SourceModule>, read declarations: List<Constant>, read bodies: List<BodyFacts>,
    mut state: EvalState, const_index: usize?, module_index: usize, id: NodeId,
    mut env: List<(List<u8>, EvalValue)>, mut returning: List<EvalValue>, depth: usize): EvalValue throws CheckError {
    let source = source_file(sources, module_index)
    let parsed = read source.syntax
    let bytes = source.bytes.as_slice()
    let item = node(parsed, id)
    let fact_opt = if let present(ci) = const_index, ci < bodies.len() { bodies[ci].expression(id) } else { none }
    let op_node = child(parsed, item, 0u32)
    let val = try eval_node(sources, declarations, bodies, mut state,
        const_index, module_index, op_node, mut env, mut returning, depth)
    let target_node = node(parsed, child(parsed, item, 1u32))
    let is_local_view = match val { EvalValue.LocalView(_, _) => true, _ => false }
    if target_node.kind.is(NodeKind.TypePointer) && is_local_view {
        return val
    }
    let target = if let present(fact) = fact_opt, let present(s) = fact.scalar { s }
        else { try scalar_type(bytes, target_node) }
    let (scalar, bits) = try eval_bits(read val, item.span)
    let op_scalar = if let present(ci) = const_index, ci < bodies.len(),
        let present(f) = bodies[ci].expression(op_node), let present(s) = f.scalar { s } else { scalar }
    if op_scalar.is_float() || target.is_float() {
        let out = if op_scalar.is(Scalar.F32) && target.is(Scalar.F64) {
            (f32.from_bits(bits as u32) as f64).to_bits() as u128
        } else if op_scalar.is(Scalar.F64) && target.is(Scalar.F32) {
            (f64.from_bits(bits as u64) as f32).to_bits() as u128
        } else if op_scalar.is(target) {
            bits
        } else if target.is(Scalar.F32) {
            (if op_scalar.is_signed() { signed_number(op_scalar, bits) as f32 } else { bits as f32 }).to_bits() as u128
        } else if target.is(Scalar.F64) {
            (if op_scalar.is_signed() { signed_number(op_scalar, bits) as f64 } else { bits as f64 }).to_bits() as u128
        } else {
            let value = if op_scalar.is(Scalar.F32) { f32.from_bits(bits as u32) as f64 } else { f64.from_bits(bits as u64) }
            if target.is_signed() { (value as i128) as u128 & target.integer_mask() }
            else { (value as u128) & target.integer_mask() }
        }
        EvalValue.Bits(target, out)
    } else {
        let extended = if op_scalar.is_signed() { signed_number(op_scalar, bits) as u128 } else { bits }
        EvalValue.Bits(target, if target.is(Scalar.Char) { extended } else { extended & target.integer_mask() })
    }
}

fn narrow_open_local(read bytes: [u8], read parsed: Parsed, operand_id: NodeId, bits: u128, target: Scalar,
    mut env: List<(List<u8>, EvalValue)>): Unit throws CheckError {
    if target.integer_width() == 0u32 { return }
    var cur = node(parsed, operand_id)
    while cur.kind.is(NodeKind.Group) { cur = node(parsed, child(parsed, cur, 0u32)) }
    if !cur.kind.is(NodeKind.Name) { return }
    let spelling = try name(bytes, parsed, cur)
    if let present(slot) = resolve_env(env, spelling.as_slice()), let EvalValue.OpenInt(_) = env[slot].1 {
        let max_val = if target.is_signed() { target.integer_mask() >> 1u32 } else { target.integer_mask() }
        if bits > max_val { throw overflow(cur.span) }
        env[slot].1 = EvalValue.Bits(target, bits & target.integer_mask())
    }
}

fn eval_binary(read sources: List<SourceModule>, read declarations: List<Constant>, read bodies: List<BodyFacts>,
    mut state: EvalState, const_index: usize?, module_index: usize, id: NodeId,
    mut env: List<(List<u8>, EvalValue)>, mut returning: List<EvalValue>, depth: usize): EvalValue throws CheckError {
    let source = source_file(sources, module_index)
    let parsed = read source.syntax
    let bytes = source.bytes.as_slice()
    let item = node(parsed, id)
    let span = try operator_span(parsed, item)
    let operator = read bytes[span.begin as usize..span.end as usize]
    let left_id = child(parsed, item, 0u32)
    let right_id = child(parsed, item, 1u32)
    let left = try eval_node(sources, declarations, bodies, mut state,
        const_index, module_index, left_id, mut env, mut returning, depth)
    if !returning.is_empty() { return EvalValue.Unit }
    let short_circuit = if let EvalValue.Bits(_, lbits) = left {
        (operator == b"&&" && lbits == 0u128) || (operator == b"||" && lbits != 0u128)
    } else { false }
    if short_circuit { return left }
    let right = try eval_node(sources, declarations, bodies, mut state,
        const_index, module_index, right_id, mut env, mut returning, depth)
    if !returning.is_empty() { return EvalValue.Unit }
    if (operator == b"==" || operator == b"!=") && is_aggregate_eval(left) {
        let eq = try eval_equal(sources, read left, read right, item.span)
        return EvalValue.Bits(Scalar.Bool, (eq == (operator == b"==")) as u128)
    }
    let (ls, lbits) = try eval_bits(read left, item.span)
    let (rs, rbits) = try eval_bits(read right, item.span)
    let l_open = if let EvalValue.OpenInt(_) = left { true } else { false }
    let r_open = if let EvalValue.OpenInt(_) = right { true } else { false }
    let is_ord_cmp = operator == b"==" || operator == b"!=" || operator == b"<" ||
        operator == b"<=" || operator == b">" || operator == b">="
    if is_ord_cmp {
        if l_open && !r_open { try narrow_open_local(bytes, parsed, left_id, lbits, rs, mut env) }
        else if r_open && !l_open { try narrow_open_local(bytes, parsed, right_id, rbits, ls, mut env) }
    }
    let l_scalar = if let present(ci) = const_index, ci < bodies.len(),
        let present(f) = bodies[ci].expression(left_id), let present(s) = f.scalar { s }
        else if l_open && !r_open { rs }
        else { ls }
    let r_scalar = if let present(ci) = const_index, ci < bodies.len(),
        let present(f) = bodies[ci].expression(right_id), let present(s) = f.scalar { s }
        else if r_open && !l_open { ls }
        else { rs }
    let res_bits = try evaluated_binary(operator, l_scalar, r_scalar, lbits, rbits, item.span, depth)
    let is_cmp = is_ord_cmp || operator == b"&&" || operator == b"||"
    if !is_cmp && l_open && r_open {
        EvalValue.OpenInt(res_bits)
    } else {
        let res_scalar = if is_cmp { Scalar.Bool } else { l_scalar }
        EvalValue.Bits(res_scalar, res_bits)
    }
}

fn eval_block(read sources: List<SourceModule>, read declarations: List<Constant>, read bodies: List<BodyFacts>,
    mut state: EvalState, const_index: usize?, module_index: usize, id: NodeId,
    mut env: List<(List<u8>, EvalValue)>, mut returning: List<EvalValue>, depth: usize): EvalValue throws CheckError {
    let source = source_file(sources, module_index)
    let parsed = read source.syntax
    let item = node(parsed, id)
    let mark = env.len()
    var result = EvalValue.Unit
    for pos in item.children.begin..item.children.end {
        let stmt_id = parsed.children[pos as usize]
        let stmt = node(parsed, stmt_id)
        let val = try eval_node(sources, declarations, bodies, mut state,
            const_index, module_index, stmt_id, mut env, mut returning, depth)
        if !returning.is_empty() {
            let copied = clone_eval(read returning[0usize])
            try eval_drop_scope(sources, declarations, bodies, mut state, mut env, mark, depth)
            return copied
        }
        result = if pos + 1u32 == item.children.end && !stmt.semicolon { take val } else { EvalValue.Unit }
    }
    try eval_drop_scope(sources, declarations, bodies, mut state, mut env, mark, depth)
    result
}

fn eval_assign(read sources: List<SourceModule>, read declarations: List<Constant>, read bodies: List<BodyFacts>,
    mut state: EvalState, const_index: usize?, module_index: usize, id: NodeId,
    mut env: List<(List<u8>, EvalValue)>, mut returning: List<EvalValue>, depth: usize): EvalValue throws CheckError {
    let source = source_file(sources, module_index)
    let parsed = read source.syntax
    let bytes = source.bytes.as_slice()
    let item = node(parsed, id)
    let span = try operator_span(parsed, item)
    let operator = read bytes[span.begin as usize..span.end as usize]
    let lhs = node(parsed, child(parsed, item, 0u32))
    if lhs.kind.is(NodeKind.Unary) {
        let uop_span = try operator_span(parsed, lhs)
        if read bytes[uop_span.begin as usize..uop_span.end as usize] == b"*" {
            let ptr_val = try eval_node(sources, declarations, bodies, mut state,
                const_index, module_index, child(parsed, lhs, 0u32), mut env, mut returning, depth)
            match read ptr_val {
                EvalValue.LocalView(writable, _) => {
                    if !writable {
                        throw CheckError(CheckPhase.Constant, item.span, "constant write requires exclusive access")
                    }
                },
                EvalValue.BytePtr(writable, off, bs) => {
                    if !writable {
                        throw CheckError(CheckPhase.Constant, item.span, "constant write requires exclusive access")
                    }
                    if off >= bs.len() {
                        throw CheckError(CheckPhase.Constant, item.span, "constant pointer is dangling, misaligned or out of bounds")
                    }
                },
                EvalValue.NullPtr => {
                    throw CheckError(CheckPhase.Constant, item.span, "constant pointer is dangling, misaligned or out of bounds")
                },
                EvalValue.SlotPtr(writable, _) => {
                    if !writable {
                        throw CheckError(CheckPhase.Constant, item.span, "constant write requires exclusive access")
                    }
                },
                _ => {}
            }
            let _ = try eval_node(sources, declarations, bodies, mut state,
                const_index, module_index, child(parsed, item, 1u32), mut env, mut returning, depth)
            return EvalValue.Unit
        }
    }
    if !lhs.kind.is(NodeKind.Name) {
        throw CheckError(CheckPhase.Feature, lhs.span, "constant assignment requires a local variable")
    }
    let spelling = try name(bytes, parsed, lhs)
    let present(slot) = resolve_env(env, spelling.as_slice()) else {
        throw CheckError(CheckPhase.Name, lhs.span, "unresolved local variable in constant")
    }
    let rhs = try eval_node(sources, declarations, bodies, mut state,
        const_index, module_index, child(parsed, item, 1u32), mut env, mut returning, depth)
    if operator == b"=" {
        env[slot].1 = take rhs
    } else {
        let l_open = if let EvalValue.OpenInt(_) = env[slot].1 { true } else { false }
        let r_open = if let EvalValue.OpenInt(_) = rhs { true } else { false }
        let (ls, lbits) = try eval_bits(read env[slot].1, item.span)
        let (rs, rbits) = try eval_bits(read rhs, item.span)
        let eff_ls = if l_open && !r_open { rs } else { ls }
        let eff_rs = if r_open && !l_open { eff_ls } else { rs }
        let op = read operator[0usize..operator.len() - 1usize]
        let updated = try evaluated_binary(op, eff_ls, eff_rs, lbits, rbits, item.span, depth)
        env[slot].1 = if l_open && r_open { EvalValue.OpenInt(updated) } else { EvalValue.Bits(eff_ls, updated) }
    }
    EvalValue.Unit
}

fn eval_while(read sources: List<SourceModule>, read declarations: List<Constant>, read bodies: List<BodyFacts>,
    mut state: EvalState, const_index: usize?, module_index: usize, id: NodeId,
    mut env: List<(List<u8>, EvalValue)>, mut returning: List<EvalValue>, depth: usize): EvalValue throws CheckError {
    let parsed = read source_file(sources, module_index).syntax
    let item = node(parsed, id)
    let cond_id = child(parsed, item, 0u32)
    let body_id = child(parsed, item, 1u32)
    loop {
        let cond = try eval_node(sources, declarations, bodies, mut state,
            const_index, module_index, cond_id, mut env, mut returning, depth)
        let (_, bits) = try eval_bits(read cond, item.span)
        if bits == 0u128 { break }
        let _ = try eval_node(sources, declarations, bodies, mut state,
            const_index, module_index, body_id, mut env, mut returning, depth)
        if !returning.is_empty() { break }
    }
    EvalValue.Unit
}

fn eval_loop(read sources: List<SourceModule>, read declarations: List<Constant>, read bodies: List<BodyFacts>,
    mut state: EvalState, const_index: usize?, module_index: usize, id: NodeId,
    mut env: List<(List<u8>, EvalValue)>, mut returning: List<EvalValue>, depth: usize): EvalValue throws CheckError {
    let parsed = read source_file(sources, module_index).syntax
    let item = node(parsed, id)
    let body_id = child(parsed, item, 0u32)
    loop {
        let _ = try eval_node(sources, declarations, bodies, mut state,
            const_index, module_index, body_id, mut env, mut returning, depth)
        if returning.len() == 3usize {
            let _ = returning.pop()
            let _ = returning.pop()
            return returning.pop().or(EvalValue.Unit)
        }
        if !returning.is_empty() { break }
    }
    EvalValue.Unit
}

fn eval_for(read sources: List<SourceModule>, read declarations: List<Constant>, read bodies: List<BodyFacts>,
    mut state: EvalState, const_index: usize?, module_index: usize, id: NodeId,
    mut env: List<(List<u8>, EvalValue)>, mut returning: List<EvalValue>, depth: usize): EvalValue throws CheckError {
    let source = source_file(sources, module_index)
    let parsed = read source.syntax
    let item = node(parsed, id)
    let pat_id = child(parsed, item, 0u32)
    let iter_id = child(parsed, item, 1u32)
    let body_id = child(parsed, item, 2u32)
    let iter_val = try eval_node(sources, declarations, bodies, mut state,
        const_index, module_index, iter_id, mut env, mut returning, depth)
    if !returning.is_empty() { return EvalValue.Unit }
    match take iter_val {
        EvalValue.Array(elems) => {
            for ei in 0usize..elems.len() {
                let mark = env.len()
                if try match_eval_pattern(sources, source, module_index, pat_id, read elems[ei], mut env) {
                    let _ = try eval_node(sources, declarations, bodies, mut state,
                        const_index, module_index, body_id, mut env, mut returning, depth)
                }
                env.truncate(mark)
                if returning.len() == 3usize {
                    let _ = returning.pop()
                    let _ = returning.pop()
                    return returning.pop().or(EvalValue.Unit)
                }
                if !returning.is_empty() { break }
            }
            EvalValue.Unit
        },
        _ => throw CheckError(CheckPhase.Feature, item.span, "unsupported for iterable in native required constant")
    }
}

fn eval_if(read sources: List<SourceModule>, read declarations: List<Constant>, read bodies: List<BodyFacts>,
    mut state: EvalState, const_index: usize?, module_index: usize, id: NodeId,
    mut env: List<(List<u8>, EvalValue)>, mut returning: List<EvalValue>, depth: usize): EvalValue throws CheckError {
    let source = source_file(sources, module_index)
    let parsed = read source.syntax
    let item = node(parsed, id)
    let mark = env.len()
    let cond_id = child(parsed, item, 0u32)
    let cond_node = node(parsed, cond_id)
    var matched = true
    if cond_node.kind.is(NodeKind.Conditions) {
        for ci in cond_node.children.begin..cond_node.children.end {
            let cid = parsed.children[ci as usize]
            let cnode = node(parsed, cid)
            if cnode.kind.is(NodeKind.Condition) {
                let subj = try eval_node(sources, declarations, bodies, mut state,
                    const_index, module_index, child(parsed, cnode, 1u32), mut env, mut returning, depth)
                if !(try match_eval_pattern(sources, source, module_index, child(parsed, cnode, 0u32), read subj, mut env)) {
                    matched = false
                    break
                }
            } else {
                let cv = try eval_node(sources, declarations, bodies, mut state,
                    const_index, module_index, cid, mut env, mut returning, depth)
                let (_, b) = try eval_bits(read cv, cnode.span)
                if b == 0u128 { matched = false; break }
            }
        }
    } else if cond_node.kind.is(NodeKind.Condition) {
        let subj = try eval_node(sources, declarations, bodies, mut state,
            const_index, module_index, child(parsed, cond_node, 1u32), mut env, mut returning, depth)
        matched = try match_eval_pattern(sources, source, module_index, child(parsed, cond_node, 0u32), read subj, mut env)
    } else {
        let cv = try eval_node(sources, declarations, bodies, mut state,
            const_index, module_index, cond_id, mut env, mut returning, depth)
        let (_, b) = try eval_bits(read cv, cond_node.span)
        matched = b != 0u128
    }
    let result = if matched {
        try eval_node(sources, declarations, bodies, mut state,
            const_index, module_index, child(parsed, item, 1u32), mut env, mut returning, depth)
    } else if item.children.end - item.children.begin == 3u32 {
        try eval_node(sources, declarations, bodies, mut state,
            const_index, module_index, child(parsed, item, 2u32), mut env, mut returning, depth)
    } else { EvalValue.Unit }
    env.truncate(mark)
    result
}

fn eval_match(read sources: List<SourceModule>, read declarations: List<Constant>, read bodies: List<BodyFacts>,
    mut state: EvalState, const_index: usize?, module_index: usize, id: NodeId,
    mut env: List<(List<u8>, EvalValue)>, mut returning: List<EvalValue>, depth: usize): EvalValue throws CheckError {
    let source = source_file(sources, module_index)
    let parsed = read source.syntax
    let item = node(parsed, id)
    let subj = try eval_node(sources, declarations, bodies, mut state,
        const_index, module_index, child(parsed, item, 0u32), mut env, mut returning, depth)
    for ai in (item.children.begin + 1u32)..item.children.end {
        let arm = node(parsed, parsed.children[ai as usize])
        if !arm.kind.is(NodeKind.Arm) { continue }
        let mark = env.len()
        if try match_eval_pattern(sources, source, module_index, child(parsed, arm, 0u32), read subj, mut env) {
            let count = arm.children.end - arm.children.begin
            var guard_ok = true
            if count == 3u32 {
                let gv = try eval_node(sources, declarations, bodies, mut state,
                    const_index, module_index, child(parsed, arm, 1u32), mut env, mut returning, depth)
                let (_, gb) = try eval_bits(read gv, node(parsed, child(parsed, arm, 1u32)).span)
                guard_ok = gb != 0u128
            }
            if guard_ok {
                let body_id = child(parsed, arm, count - 1u32)
                let res = try eval_node(sources, declarations, bodies, mut state,
                    const_index, module_index, body_id, mut env, mut returning, depth)
                env.truncate(mark)
                return res
            }
        }
        env.truncate(mark)
    }
    throw CheckError(CheckPhase.Constant, item.span, "non-exhaustive constant match")
}

fn extract_type_arg_names(read bytes: [u8], read parsed: Parsed, callee: SyntaxNode): List<List<u8>> {
    var result = List<List<u8>>()
    if !callee.kind.is(NodeKind.GenericApply) || callee.children.end - callee.children.begin < 2u32 { return result }
    let tlist = node(parsed, child(parsed, callee, 1u32))
    for ti in tlist.children.begin..tlist.children.end {
        let targ = node(parsed, parsed.children[ti as usize])
        let inner = if targ.kind.is(NodeKind.TypeArgument) && targ.children.end > targ.children.begin {
            node(parsed, child(parsed, targ, 0u32))
        } else { targ }
        result.push(bytes[inner.span.begin as usize..inner.span.end as usize].to_vec())
    }
    result
}

fn resolve_type_env(read type_env: List<(List<u8>, List<u8>)>, read name_bytes: [u8]): List<u8> {
    var i = type_env.len()
    while i > 0usize {
        i -= 1usize
        if type_env[i].0.as_slice() == name_bytes {
            return type_env[i].1.as_slice().to_vec()
        }
    }
    name_bytes.to_vec()
}

fn eval_special_call(read sources: List<SourceModule>, read declarations: List<Constant>, read bodies: List<BodyFacts>,
    mut state: EvalState, const_index: usize?, module_index: usize, item: SyntaxNode,
    callee: SyntaxNode, path: SyntaxNode, arguments: SyntaxNode,
    read arg_vals: List<EvalValue>, read arg_names: List<List<u8>?>,
    mut env: List<(List<u8>, EvalValue)>, mut returning: List<EvalValue>, depth: usize): EvalValue? throws CheckError {
    let source = source_file(sources, module_index)
    let parsed = read source.syntax
    let bytes = source.bytes.as_slice()
    if !path.kind.is(NodeKind.Field) { return none }
    let base_id = child(parsed, path, 0u32)
    let base_node = node(parsed, base_id)
    let mem_node = node(parsed, child(parsed, path, 1u32))
    let msp = read bytes[mem_node.span.begin as usize..mem_node.span.end as usize]
    if base_node.kind.is(NodeKind.Field) {
        let root_sp = read bytes[node(parsed, child(parsed, base_node, 0u32)).span.begin as usize..node(parsed, child(parsed, base_node, 0u32)).span.end as usize]
        let mid_sp = read bytes[node(parsed, child(parsed, base_node, 1u32)).span.begin as usize..node(parsed, child(parsed, base_node, 1u32)).span.end as usize]
        if (root_sp == b"core" || root_sp == b"super") && mid_sp == b"panic" && msp == b"panic" {
            state.panic_direct = true
            throw CheckError(CheckPhase.Constant, item.span, "panic during constant evaluation")
        }
        if root_sp == b"core" && mid_sp == b"hint" {
            if msp == b"assert_unchecked" && arg_vals.len() == 1usize {
                let (_, bits) = try eval_bits(read arg_vals[0usize], item.span)
                if bits == 0u128 {
                    throw CheckError(CheckPhase.Constant, item.span, "assert_unchecked precondition is false")
                }
                return present(EvalValue.Bits(Scalar.Unit, 0u128))
            }
            if msp == b"cold_path" {
                return present(EvalValue.Bits(Scalar.Unit, 0u128))
            }
        }
        if root_sp == b"core" && mid_sp == b"ptr" && (msp == b"null" || msp == b"null_mut") && arg_vals.is_empty() {
            return present(EvalValue.NullPtr)
        }
        if root_sp == b"core" && mid_sp == b"slice" && msp == b"data" && arg_vals.len() == 1usize {
            match read arg_vals[0usize] {
                EvalValue.Bytes(bs) => { return present(EvalValue.BytePtr(false, 0usize, bs.as_slice().to_vec())) },
                EvalValue.Text(m, sp) => {
                    var diag = Diagnostics()
                    let s = source_file(sources, m).bytes.as_slice()
                    let bs = text_literal(read s[sp.begin as usize..sp.end as usize], sp, mut diag).or(List<u8>())
                    return present(EvalValue.BytePtr(false, 0usize, take bs))
                },
                _ => {}
            }
        }
        if root_sp == b"core" && mid_sp == b"cell" && msp == b"new" && arg_vals.len() == 1usize {
            return present(EvalValue.UnsafeCellVal(true, alloc.vec.from_array([clone_eval(read arg_vals[0usize])])))
        }
    }
    if base_node.kind.is(NodeKind.GenericApply) {
        let gbase = node(parsed, child(parsed, base_node, 0u32))
        let gleaf = if gbase.kind.is(NodeKind.Field) {
            let gn = node(parsed, child(parsed, gbase, 1u32))
            read bytes[gn.span.begin as usize..gn.span.end as usize]
        } else {
            read bytes[gbase.span.begin as usize..gbase.span.end as usize]
        }
        if gleaf == b"MaybeUninit" && msp == b"uninit" && arg_vals.is_empty() {
            return present(EvalValue.Uninit)
        }
        if gleaf == b"UnsafeCell" && msp == b"new" && arg_vals.len() == 1usize {
            return present(EvalValue.UnsafeCellVal(true, alloc.vec.from_array([clone_eval(read arg_vals[0usize])])))
        }
    }
    if base_node.kind.is(NodeKind.Field) && msp == b"uninit" && arg_vals.is_empty() {
        let leaf_node = node(parsed, child(parsed, base_node, 1u32))
        if read bytes[leaf_node.span.begin as usize..leaf_node.span.end as usize] == b"MaybeUninit" {
            return present(EvalValue.Uninit)
        }
    }
    if base_node.kind.is(NodeKind.Field) && msp == b"new" && arg_vals.len() == 1usize {
        let kind_node = node(parsed, child(parsed, base_node, 1u32))
        let kw = read bytes[kind_node.span.begin as usize..kind_node.span.end as usize]
        if kw == b"UnsafeCell" {
            return present(EvalValue.UnsafeCellVal(true, alloc.vec.from_array([clone_eval(read arg_vals[0usize])])))
        }
        let parent_node = node(parsed, child(parsed, base_node, 0u32))
        if parent_node.kind.is(NodeKind.Field),
            read bytes[node(parsed, child(parsed, parent_node, 1u32)).span.begin as usize..node(parsed, child(parsed, parent_node, 1u32)).span.end as usize] == b"atomic",
            let present(sc) = atomic_scalar_from_name(kw) {
            let (_, bits) = try eval_bits(read arg_vals[0usize], item.span)
            let masked = if sc.is(Scalar.Bool) { (bits != 0u128) as u128 } else { bits & sc.integer_mask() }
            return present(EvalValue.Bits(sc, masked))
        }
    }
    if msp == b"as_mut_ptr" && arg_vals.is_empty() {
        if let success(recv) = take capture eval_node(sources, declarations, bodies, mut state,
            const_index, module_index, base_id, mut env, mut returning, depth) {
            let is_init = match read recv { EvalValue.Uninit => false, _ => true }
            return present(EvalValue.SlotPtr(true, is_init))
        }
    }
    if msp == b"assume_init" && arg_vals.is_empty() {
        if let success(recv) = take capture eval_node(sources, declarations, bodies, mut state,
            const_index, module_index, base_id, mut env, mut returning, depth) {
            if let EvalValue.Uninit = recv {
                throw CheckError(CheckPhase.Constant, item.span, "constant value is not fully initialized")
            }
            return present(clone_eval(read recv))
        }
    }
    if msp == b"into_inner" && arg_vals.is_empty() {
        if let success(recv) = take capture eval_node(sources, declarations, bodies, mut state,
            const_index, module_index, base_id, mut env, mut returning, depth) {
            if let EvalValue.UnsafeCellVal(inited, inner) = recv {
                if !inited || inner.is_empty() {
                    throw CheckError(CheckPhase.Constant, item.span, "constant value is not fully initialized")
                }
                return present(clone_eval(read inner[0usize]))
            }
        }
    }
    if msp == b"replace" && arg_vals.len() == 1usize {
        if let success(recv) = take capture eval_node(sources, declarations, bodies, mut state,
            const_index, module_index, base_id, mut env, mut returning, depth) {
            match read recv {
                EvalValue.NullPtr => {
                    throw CheckError(CheckPhase.Constant, item.span, "constant pointer is dangling, misaligned or out of bounds")
                },
                EvalValue.SlotPtr(writable, inited) => {
                    if !writable {
                        throw CheckError(CheckPhase.Constant, item.span, "constant write requires exclusive access")
                    }
                    if !inited {
                        throw CheckError(CheckPhase.Constant, item.span, "constant value is not fully initialized")
                    }
                    return present(clone_eval(read arg_vals[0usize]))
                },
                EvalValue.LocalView(writable, inner) => {
                    if !writable {
                        throw CheckError(CheckPhase.Constant, item.span, "constant write requires exclusive access")
                    }
                    if !inner.is_empty() { return present(clone_eval(read inner[0usize])) }
                    return present(EvalValue.Unit)
                },
                EvalValue.BytePtr(writable, off, bs) => {
                    if !writable {
                        throw CheckError(CheckPhase.Constant, item.span, "constant write requires exclusive access")
                    }
                    if off >= bs.len() {
                        throw CheckError(CheckPhase.Constant, item.span, "constant pointer is dangling, misaligned or out of bounds")
                    }
                    return present(EvalValue.Bits(Scalar.U8, bs[off] as u128))
                },
                _ => {}
            }
        }
    }
    if msp == b"as_bytes" && arg_vals.is_empty() {
        if let success(recv) = take capture eval_node(sources, declarations, bodies, mut state,
            const_index, module_index, base_id, mut env, mut returning, depth) {
            match read recv {
                EvalValue.Text(m, sp) => {
                    var diag = Diagnostics()
                    let s = source_file(sources, m).bytes.as_slice()
                    let bs = text_literal(read s[sp.begin as usize..sp.end as usize], sp, mut diag).or(List<u8>())
                    return present(EvalValue.Bytes(take bs))
                },
                EvalValue.Bytes(bs) => { return present(EvalValue.Bytes(bs.as_slice().to_vec())) },
                _ => {}
            }
        }
    }
    if msp == b"len" && arg_vals.is_empty() {
        if let success(recv) = take capture eval_node(sources, declarations, bodies, mut state,
            const_index, module_index, base_id, mut env, mut returning, depth) {
            match read recv {
                EvalValue.Bytes(bs) => { return present(EvalValue.Bits(Scalar.Usize, bs.len() as u128)) },
                EvalValue.Array(elems) => { return present(EvalValue.Bits(Scalar.Usize, elems.len() as u128)) },
                EvalValue.Text(m, sp) => {
                    var diag = Diagnostics()
                    let s = source_file(sources, m).bytes.as_slice()
                    let bs = text_literal(read s[sp.begin as usize..sp.end as usize], sp, mut diag).or(List<u8>())
                    return present(EvalValue.Bits(Scalar.Usize, bs.len() as u128))
                },
                _ => {}
            }
        }
    }
    if msp == b"add" && arg_vals.len() == 1usize {
        if let success(recv) = take capture eval_node(sources, declarations, bodies, mut state,
            const_index, module_index, base_id, mut env, mut returning, depth) {
            match read recv {
                EvalValue.BytePtr(w, off, bs) => {
                    let (_, delta) = try eval_bits(read arg_vals[0usize], item.span)
                    return present(EvalValue.BytePtr(w, off + (delta as usize), bs.as_slice().to_vec()))
                },
                EvalValue.NullPtr => { return present(EvalValue.NullPtr) },
                _ => {}
            }
        }
    }
    if (msp == b"cast_mut" || msp == b"cast_const" || msp == b"cast") && arg_vals.is_empty() {
        if let success(recv) = take capture eval_node(sources, declarations, bodies, mut state,
            const_index, module_index, base_id, mut env, mut returning, depth) {
            match read recv {
                EvalValue.BytePtr(_, _, _) | EvalValue.LocalView(_, _) | EvalValue.NullPtr | EvalValue.SlotPtr(_, _) => {
                    return present(clone_eval(read recv))
                },
                _ => {}
            }
        }
    }
    if msp == b"wrapping_neg" && arg_vals.is_empty() {
        if let success(recv) = take capture eval_node(sources, declarations, bodies, mut state,
            const_index, module_index, base_id, mut env, mut returning, depth) {
            if let success((sc, lbits)) = capture eval_bits(read recv, item.span), sc.integer_width() != 0u32 {
                return present(EvalValue.Bits(sc, (0u128.wrapping_sub(lbits)) & sc.integer_mask()))
            }
        }
    }
    if (msp == b"checked_add" || msp == b"checked_sub" || msp == b"checked_mul") && arg_vals.len() == 1usize {
        if let success(recv) = take capture eval_node(sources, declarations, bodies, mut state,
            const_index, module_index, base_id, mut env, mut returning, depth),
            let success((sc, lbits)) = capture eval_bits(read recv, item.span),
            sc.integer_width() != 0u32 {
            let (_, rbits) = try eval_bits(read arg_vals[0usize], item.span)
            let op = if msp == b"checked_add" { b"+" } else if msp == b"checked_sub" { b"-" } else { b"*" }
            return present(match capture evaluated_binary(op, sc, sc, lbits, rbits, item.span, depth) {
                success(res) => EvalValue.Optional(true, alloc.vec.from_array([EvalValue.Bits(sc, res)])),
                failure(_) => EvalValue.Optional(false, List<EvalValue>())
            })
        }
    }
    if (msp == b"from_ref" || msp == b"from_mut") && arg_vals.len() == 1usize,
        try is_ptr_or_nonnull_base(bytes, parsed, base_node) {
        let is_mut = msp == b"from_mut"
        let arg0 = clone_eval(read arg_vals[0usize])
        return present(match take arg0 {
            EvalValue.LocalView(w, inner) => EvalValue.LocalView(w && is_mut, take inner),
            other => other
        })
    }
    if base_node.kind.is(NodeKind.Name) && arg_vals.len() == 1usize {
        let bsp = read bytes[base_node.span.begin as usize..base_node.span.end as usize]
        if (bsp == b"f32" || bsp == b"f64") && msp == b"from_bits" {
            let (_, bits) = try eval_bits(read arg_vals[0usize], item.span)
            return present(EvalValue.Bits(if bsp == b"f32" { Scalar.F32 } else { Scalar.F64 }, bits))
        }
        if let present(sc) = primitive_scalar(bsp), sc.integer_width() != 0u32 && (msp == b"from_be" || msp == b"from_le") {
            let (_, bits) = try eval_bits(read arg_vals[0usize], item.span)
            let masked = bits & sc.integer_mask()
            let out_bits = if msp == b"from_be" {
                let byte_count = (sc.integer_width() / 8u32) as usize
                var swapped = 0u128
                for bi in 0usize..byte_count {
                    let byte_val = (masked >> ((bi * 8usize) as u32)) & 0xffu128
                    swapped = swapped | (byte_val << (((byte_count - 1usize - bi) * 8usize) as u32))
                }
                swapped
            } else { masked }
            return present(EvalValue.Bits(sc, out_bits))
        }
    }
    if base_node.kind.is(NodeKind.Projection) && base_node.children.end - base_node.children.begin >= 2u32 {
        let p_ty_node = node(parsed, child(parsed, base_node, 0u32))
        let p_if_node = node(parsed, child(parsed, base_node, 1u32))
        let raw_ty = read bytes[p_ty_node.span.begin as usize..p_ty_node.span.end as usize]
        let resolved_ty = resolve_type_env(state.type_env, raw_ty)
        let iface_sp = read bytes[p_if_node.span.begin as usize..p_if_node.span.end as usize]
        if let present((fn_mod, fn_node)) = try find_extend_const_fn(sources, module_index, resolved_ty.as_slice(), iface_sp, msp) {
            let targs = extract_type_arg_names(bytes, parsed, callee)
            return present(try eval_const_fn_call(sources, declarations, bodies, mut state,
                fn_mod, fn_node, read arg_vals, read arg_names, read targs, item.span, mut returning, depth))
        }
    }
    if base_node.kind.is(NodeKind.Name) {
        let base_name = try name(bytes, parsed, base_node)
        let mem_name = try name(bytes, parsed, mem_node)
        if let present(disc) = try find_enum_variant(sources, module_index, base_name.as_slice(), mem_name.as_slice()) {
            var copied_vals = with_capacity<EvalValue>(arg_vals.len())
            for av in arg_vals.as_slice() { copied_vals.push(clone_eval(av)) }
            var all_named = !arg_names.is_empty()
            var unwrapped_names = List<List<u8>>()
            for nm in arg_names.as_slice() {
                if let present(n) = nm.as_view() { unwrapped_names.push(n.as_slice().to_vec()) }
                else { all_named = false; break }
            }
            if all_named && unwrapped_names.len() == copied_vals.len() {
                return present(EvalValue.NamedEnum(module_index, take mem_name, disc, take unwrapped_names, take copied_vals))
            }
            return present(EvalValue.Enum(module_index, take mem_name, disc, take copied_vals))
        }
        let resolved_owner = resolve_type_env(state.type_env, base_name.as_slice())
        if let present((fn_mod, fn_node)) = try find_extend_const_fn(sources, module_index, resolved_owner.as_slice(), b"", mem_name.as_slice()) {
            let targs = extract_type_arg_names(bytes, parsed, callee)
            return present(try eval_const_fn_call(sources, declarations, bodies, mut state,
                fn_mod, fn_node, read arg_vals, read arg_names, read targs, item.span, mut returning, depth))
        }
    }
    none
}

// The message for a float method (receiver_calls.float_method_opcode) that constant evaluation
// does not compute.
fn unavailable_float_method(op: u8): read Text from static {
    if op == 0u8 {
        "call to non-const or unavailable float method 'is_nan'"
    } else if op == 1u8 {
        "call to non-const or unavailable float method 'is_infinite'"
    } else if op == 2u8 {
        "call to non-const or unavailable float method 'is_finite'"
    } else if op == 3u8 {
        "call to non-const or unavailable float method 'is_subnormal'"
    } else if op == 4u8 {
        "call to non-const or unavailable float method 'is_normal'"
    } else if op == 5u8 {
        "call to non-const or unavailable float method 'is_sign_negative'"
    } else if op == 6u8 {
        "call to non-const or unavailable float method 'is_sign_positive'"
    } else if op == 7u8 {
        "call to non-const or unavailable float method 'abs'"
    } else if op == 8u8 {
        "call to non-const or unavailable float method 'sqrt'"
    } else if op == 9u8 {
        "call to non-const or unavailable float method 'floor'"
    } else if op == 10u8 {
        "call to non-const or unavailable float method 'ceil'"
    } else if op == 11u8 {
        "call to non-const or unavailable float method 'trunc'"
    } else if op == 12u8 {
        "call to non-const or unavailable float method 'round'"
    } else if op == 13u8 {
        "call to non-const or unavailable float method 'round_ties_even'"
    } else if op == 14u8 {
        "call to non-const or unavailable float method 'sin'"
    } else if op == 15u8 {
        "call to non-const or unavailable float method 'cos'"
    } else if op == 16u8 {
        "call to non-const or unavailable float method 'exp'"
    } else if op == 17u8 {
        "call to non-const or unavailable float method 'exp2'"
    } else if op == 18u8 {
        "call to non-const or unavailable float method 'ln'"
    } else if op == 19u8 {
        "call to non-const or unavailable float method 'log2'"
    } else if op == 20u8 {
        "call to non-const or unavailable float method 'log10'"
    } else if op == 21u8 {
        "call to non-const or unavailable float method 'tan'"
    } else if op == 22u8 {
        "call to non-const or unavailable float method 'asin'"
    } else if op == 23u8 {
        "call to non-const or unavailable float method 'acos'"
    } else if op == 24u8 {
        "call to non-const or unavailable float method 'atan'"
    } else if op == 25u8 {
        "call to non-const or unavailable float method 'sinh'"
    } else if op == 26u8 {
        "call to non-const or unavailable float method 'cosh'"
    } else if op == 27u8 {
        "call to non-const or unavailable float method 'tanh'"
    } else if op == 28u8 {
        "call to non-const or unavailable float method 'asinh'"
    } else if op == 29u8 {
        "call to non-const or unavailable float method 'acosh'"
    } else if op == 30u8 {
        "call to non-const or unavailable float method 'atanh'"
    } else if op == 31u8 {
        "call to non-const or unavailable float method 'exp_m1'"
    } else if op == 32u8 {
        "call to non-const or unavailable float method 'ln_1p'"
    } else if op == 33u8 {
        "call to non-const or unavailable float method 'cbrt'"
    } else if op == 34u8 {
        "call to non-const or unavailable float method 'fract'"
    } else if op == 35u8 {
        "call to non-const or unavailable float method 'recip'"
    } else if op == 36u8 {
        "call to non-const or unavailable float method 'signum'"
    } else if op == 37u8 {
        "call to non-const or unavailable float method 'to_degrees'"
    } else if op == 38u8 {
        "call to non-const or unavailable float method 'to_radians'"
    } else if op == 39u8 {
        "call to non-const or unavailable float method 'next_up'"
    } else if op == 40u8 {
        "call to non-const or unavailable float method 'next_down'"
    } else if op == 41u8 {
        "call to non-const or unavailable float method 'copysign'"
    } else if op == 42u8 {
        "call to non-const or unavailable float method 'powf'"
    } else if op == 43u8 {
        "call to non-const or unavailable float method 'log'"
    } else if op == 44u8 {
        "call to non-const or unavailable float method 'atan2'"
    } else if op == 45u8 {
        "call to non-const or unavailable float method 'hypot'"
    } else if op == 46u8 {
        "call to non-const or unavailable float method 'min'"
    } else if op == 47u8 {
        "call to non-const or unavailable float method 'max'"
    } else if op == 48u8 {
        "call to non-const or unavailable float method 'div_euclid'"
    } else if op == 49u8 {
        "call to non-const or unavailable float method 'rem_euclid'"
    } else if op == 50u8 {
        "call to non-const or unavailable float method 'midpoint'"
    } else if op == 51u8 {
        "call to non-const or unavailable float method 'powi'"
    } else {
        "call to non-const or unavailable float method"
    }
}

fn eval_call(read sources: List<SourceModule>, read declarations: List<Constant>, read bodies: List<BodyFacts>,
    mut state: EvalState, const_index: usize?, module_index: usize, id: NodeId,
    mut env: List<(List<u8>, EvalValue)>, mut returning: List<EvalValue>, depth: usize): EvalValue throws CheckError {
    let source = source_file(sources, module_index)
    let parsed = read source.syntax
    let bytes = source.bytes.as_slice()
    let item = node(parsed, id)
    let fact_opt = if let present(ci) = const_index, ci < bodies.len() { bodies[ci].expression(id) } else { none }
    let callee = node(parsed, child(parsed, item, 0u32))
    let arguments = node(parsed, child(parsed, item, 1u32))
    if let present(fact) = fact_opt {
        if let present(Binding.Abort) = fact.binding {
            throw CheckError(CheckPhase.Constant, item.span, "unreachable_unchecked reached during constant evaluation")
        }
        if let present(Binding.IntegerMethod(method)) = fact.binding {
            let recv_id = child(parsed, callee, 0u32)
            let recv = try eval_node(sources, declarations, bodies, mut state,
                const_index, module_index, recv_id, mut env, mut returning, depth)
            let (scalar, left) = try eval_bits(read recv, item.span)
            if let IntegerMethod.TrailingZeros = method {
                return EvalValue.Bits(Scalar.U32, (if left == 0u128 { scalar.integer_width() } else { left.trailing_zeros() }) as u128)
            }
            let arg = try eval_node(sources, declarations, bodies, mut state,
                const_index, module_index, child(parsed, arguments, 0u32), mut env, mut returning, depth)
            let (_, bits) = try eval_bits(read arg, item.span)
            let value = match method {
                IntegerMethod.WrappingAdd => left.wrapping_add(bits),
                IntegerMethod.WrappingSub => left.wrapping_sub(bits),
                IntegerMethod.WrappingMul => left.wrapping_mul(bits),
                IntegerMethod.RotateRight => {
                    let width = scalar.integer_width()
                    let count = bits as u32 % width
                    if count == 0u32 { left } else { (left >> count) | (left << (width - count)) }
                },
                IntegerMethod.TrailingZeros => 0u128
            }
            return EvalValue.Bits(scalar, value & scalar.integer_mask())
        }
        // A float method on a float receiver (receiver_calls.float_method_opcode): `clamp` and
        // `clone` evaluate; any other is not available in a constant.
        if let present(Binding.Ext(44u8, op, recv_id, low_id, high_id)) = fact.binding {
            let recv = try eval_node(sources, declarations, bodies, mut state,
                const_index, module_index, recv_id, mut env, mut returning, depth)
            let (scalar, value) = try eval_bits(read recv, item.span)
            if scalar.is_float() {
                if op == 56u8 { return EvalValue.Bits(scalar, value) }
                if op != 52u8 { throw CheckError(CheckPhase.Constant, item.span, unavailable_float_method(op)) }
                let low_value = try eval_node(sources, declarations, bodies, mut state,
                    const_index, module_index, low_id, mut env, mut returning, depth)
                let (_, low) = try eval_bits(read low_value, item.span)
                let high_value = try eval_node(sources, declarations, bodies, mut state,
                    const_index, module_index, high_id, mut env, mut returning, depth)
                let (_, high) = try eval_bits(read high_value, item.span)
                let single = scalar.is(Scalar.F32)
                let ordered = if single { f32.from_bits(low as u32) <= f32.from_bits(high as u32) }
                    else { f64.from_bits(low as u64) <= f64.from_bits(high as u64) }
                if !ordered {
                    throw CheckError(CheckPhase.Constant, item.span, "clamp bounds require non-NaN min <= max")
                }
                let below = if single { f32.from_bits(value as u32) < f32.from_bits(low as u32) }
                    else { f64.from_bits(value as u64) < f64.from_bits(low as u64) }
                let above = if single { f32.from_bits(value as u32) > f32.from_bits(high as u32) }
                    else { f64.from_bits(value as u64) > f64.from_bits(high as u64) }
                let clamped = if below { low } else if above { high } else { value }
                return EvalValue.Bits(scalar, clamped)
            }
        }
    }
    var arg_vals = with_capacity<EvalValue>((arguments.children.end - arguments.children.begin) as usize)
    var arg_names = with_capacity<List<u8>?>((arguments.children.end - arguments.children.begin) as usize)
    for ai in arguments.children.begin..arguments.children.end {
        let raw_arg = parsed.children[ai as usize]
        let arg_node = node(parsed, raw_arg)
        let expr_id = if arg_node.kind.is(NodeKind.NamedArgument) {
            arg_names.push(present(try name(bytes, parsed, node(parsed, child(parsed, arg_node, 0u32)))))
            child(parsed, arg_node, 1u32)
        } else {
            arg_names.push(none)
            raw_arg
        }
        arg_vals.push(try eval_node(sources, declarations, bodies, mut state,
            const_index, module_index, expr_id, mut env, mut returning, depth))
    }
    let path = if callee.kind.is(NodeKind.GenericApply) { node(parsed, child(parsed, callee, 0u32)) } else { callee }
    if path.kind.is(NodeKind.Field) {
        let special_opt = try eval_special_call(sources, declarations, bodies, mut state,
            const_index, module_index, item, callee, path, arguments, read arg_vals, read arg_names, mut env, mut returning, depth)
        match take special_opt {
            present(special) => { return take special },
            none => {}
        }
    }
    var target_scope = module_index
    var fn_leaf = path
    if path.kind.is(NodeKind.Field) {
        var mods = List<List<u8>>()
        var cur = node(parsed, child(parsed, path, 0u32))
        while cur.kind.is(NodeKind.Field) {
            mods.push(try name(bytes, parsed, node(parsed, child(parsed, cur, 1u32))))
            cur = node(parsed, child(parsed, cur, 0u32))
        }
        if cur.kind.is(NodeKind.Name) {
            mods.push(try name(bytes, parsed, cur))
            mods.reverse()
            var sc = module_index
            var mod_ok = true
            for seg in mods.as_slice() {
                if let present(next_sc) = resolve_module_step(sources, sc, seg.as_slice()) { sc = next_sc }
                else { mod_ok = false; break }
            }
            if mod_ok {
                target_scope = sc
                fn_leaf = node(parsed, child(parsed, path, 1u32))
            } else if mods.len() >= 2usize {
                var sc2 = module_index
                var ok2 = true
                for mi in 0usize..(mods.len() - 1usize) {
                    if let present(next_sc) = resolve_module_step(sources, sc2, mods[mi].as_slice()) { sc2 = next_sc }
                    else { ok2 = false; break }
                }
                if ok2 {
                    let owner_name = read mods[mods.len() - 1usize]
                    let mem_name = try name(bytes, parsed, node(parsed, child(parsed, path, 1u32)))
                    if let present((fn_mod, fn_node)) = try find_extend_const_fn(sources, sc2, owner_name.as_slice(), b"", mem_name.as_slice()) {
                        let targs = extract_type_arg_names(bytes, parsed, callee)
                        return try eval_const_fn_call(sources, declarations, bodies, mut state,
                            fn_mod, fn_node, read arg_vals, read arg_names, read targs, item.span, mut returning, depth)
                    }
                }
            }
        }
    }
    if fn_leaf.kind.is(NodeKind.Name) {
        let target_name = try name(bytes, parsed, fn_leaf)
        let targs = extract_type_arg_names(bytes, parsed, callee)
        if let present((fn_mod, fn_node)) = try find_const_fn(sources, target_scope, target_name.as_slice()) {
            return try eval_const_fn_call(sources, declarations, bodies, mut state,
                fn_mod, fn_node, read arg_vals, read arg_names, read targs, item.span, mut returning, depth)
        }
        if let present(fact) = fact_opt {
            let fact_mod: usize? = match fact.binding {
                present(Binding.Function(fid)) => present(fid.module_index),
                present(Binding.ValueReceiverCall(fid)) => present(fid.module_index),
                present(Binding.ThrowingCall(fid, _, _)) => present(fid.module_index),
                _ => none
            }
            if let present(fm) = fact_mod, fm != target_scope {
                if let present((fn_mod, fn_node)) = try find_const_fn(sources, fm, target_name.as_slice()) {
                    return try eval_const_fn_call(sources, declarations, bodies, mut state,
                        fn_mod, fn_node, read arg_vals, read arg_names, read targs, item.span, mut returning, depth)
                }
            }
        }
        if try find_non_const_fn(sources, target_scope, target_name.as_slice()) {
            throw CheckError(CheckPhase.Constant, item.span, "call to non-const function in a constant expression")
        }
        match take try find_product_field_names(sources, target_scope, target_name.as_slice()) {
            present((field_names, drop_info)) => {
                return try eval_product_ctor(take field_names, take arg_vals, read arg_names, drop_info, item.span)
            },
            none => {}
        }
    }
    if let present(fact) = fact_opt, let present(Binding.Construct(_)) = fact.binding {
        return EvalValue.Product(List<List<u8>>(), take arg_vals, none)
    }
    if let present(fact) = fact_opt, let present(Binding.ConstructVariant(ord)) = fact.binding {
        let m = if let present(eid) = fact.enumeration { eid.module_index } else { module_index }
        let vn = if path.kind.is(NodeKind.Field) { try name(bytes, parsed, node(parsed, child(parsed, path, 1u32))) } else { List<u8>() }
        return EvalValue.Enum(m, take vn, ord as u128, take arg_vals)
    }
    throw CheckError(CheckPhase.Feature, item.span, "unsupported call in native required constant")
}

fn atomic_scalar_from_name(read word: [u8]): Scalar? {
    if read word == b"AtomicBool" { present(Scalar.Bool) }
    else if read word == b"AtomicU8" { present(Scalar.U8) }
    else if read word == b"AtomicI8" { present(Scalar.I8) }
    else if read word == b"AtomicU16" { present(Scalar.U16) }
    else if read word == b"AtomicI16" { present(Scalar.I16) }
    else if read word == b"AtomicU32" { present(Scalar.U32) }
    else if read word == b"AtomicI32" { present(Scalar.I32) }
    else if read word == b"AtomicU64" { present(Scalar.U64) }
    else if read word == b"AtomicI64" { present(Scalar.I64) }
    else if read word == b"AtomicUsize" { present(Scalar.Usize) }
    else if read word == b"AtomicIsize" { present(Scalar.Isize) }
    else { none }
}

fn is_ptr_or_nonnull_base(read bytes: [u8], read parsed: Parsed, base_node: SyntaxNode): bool throws CheckError {
    var cur = base_node
    if cur.kind.is(NodeKind.GenericApply) {
        cur = node(parsed, child(parsed, cur, 0u32))
    }
    if cur.kind.is(NodeKind.Name) {
        return (try name(bytes, parsed, cur)).as_slice() == b"NonNull"
    }
    if cur.kind.is(NodeKind.Field) {
        let leaf = (try name(bytes, parsed, node(parsed, child(parsed, cur, 1u32))))
        if leaf.as_slice() == b"NonNull" { return true }
        if leaf.as_slice() == b"ptr" {
            let parent = node(parsed, child(parsed, cur, 0u32))
            if parent.kind.is(NodeKind.Name) && (try name(bytes, parsed, parent)).as_slice() == b"core" {
                return true
            }
        }
    }
    false
}

fn eval_const_fn_call(read sources: List<SourceModule>, read declarations: List<Constant>, read bodies: List<BodyFacts>,
    mut state: EvalState, fn_mod: usize, fn_node: SyntaxNode,
    read arg_vals: List<EvalValue>, read arg_names: List<List<u8>?>,
    read type_args: List<List<u8>>,
    call_span: Span, mut returning: List<EvalValue>, depth: usize): EvalValue throws CheckError {
    if depth >= 16usize {
        throw CheckError(CheckPhase.Limit, call_span, "const fn call depth limit exceeded")
    }
    let fn_src = source_file(sources, fn_mod)
    let fn_parsed = read fn_src.syntax
    let fn_bytes = fn_src.bytes.as_slice()
    let fn_cnt = fn_node.children.end - fn_node.children.begin
    var off = 0u32
    while off < fn_cnt {
        let p = node(fn_parsed, child(fn_parsed, fn_node, off))
        if p.kind.is(NodeKind.Attribute) || p.kind.is(NodeKind.Visibility) || p.kind.is(NodeKind.Modifier) { off += 1u32 } else { break }
    }
    off += 1u32
    let saved_type_env = state.type_env.len()
    if off < fn_cnt && node(fn_parsed, child(fn_parsed, fn_node, off)).kind.is(NodeKind.GenericParameters) {
        let gparams = node(fn_parsed, child(fn_parsed, fn_node, off))
        var ti = 0usize
        for gi in gparams.children.begin..gparams.children.end {
            let gp = node(fn_parsed, fn_parsed.children[gi as usize])
            if ti < type_args.len() && gp.children.end > gp.children.begin {
                let gname_node = node(fn_parsed, child(fn_parsed, gp, 0u32))
                let gname = read fn_bytes[gname_node.span.begin as usize..gname_node.span.end as usize]
                state.type_env.push((gname.to_vec(), type_args[ti].as_slice().to_vec()))
            }
            ti += 1usize
        }
        off += 1u32
    }
    let params_node = node(fn_parsed, child(fn_parsed, fn_node, off))
    let body_id = child(fn_parsed, fn_node, fn_cnt - 1u32)
    var fn_env = List<(List<u8>, EvalValue)>()
    var ai = 0usize
    for pi in params_node.children.begin..params_node.children.end {
        let pnode = node(fn_parsed, fn_parsed.children[pi as usize])
        let pname = try name(fn_bytes, fn_parsed, node(fn_parsed, child(fn_parsed, pnode, 0u32)))
        var matched_idx: usize? = none
        for j in 0usize..arg_names.len() {
            if let present(nm) = arg_names[j].as_view(), nm.as_slice() == pname.as_slice() {
                matched_idx = present(j)
                break
            }
        }
        if matched_idx.is_none() && ai < arg_vals.len() && arg_names[ai].is_none() {
            matched_idx = present(ai)
        }
        let raw_val: EvalValue? = if let present(idx) = matched_idx {
            present(clone_eval(read arg_vals[idx]))
        } else {
            let pcount = pnode.children.end - pnode.children.begin
            if pcount >= 2u32, node(fn_parsed, child(fn_parsed, pnode, pcount - 1u32)).kind.is(NodeKind.DefaultValue) {
                var def_ret = List<EvalValue>()
                present(try eval_node(sources, declarations, bodies, mut state,
                    none, fn_mod, child(fn_parsed, pnode, pcount - 1u32), mut fn_env, mut def_ret, depth + 1usize))
            } else { none }
        }
        match take raw_val {
            present(rv) => {
                var bound_val = take rv
                if pnode.children.end - pnode.children.begin >= 2u32,
                    let success(ps) = capture scalar_type(fn_bytes, node(fn_parsed, child(fn_parsed, pnode, 1u32))) {
                    match read bound_val {
                        EvalValue.OpenInt(b) => { bound_val = EvalValue.Bits(ps, b & ps.integer_mask()) },
                        EvalValue.Bits(s, b) => {
                            if s.is(Scalar.I128) || s.is(Scalar.U128) {
                                bound_val = EvalValue.Bits(ps, b & ps.integer_mask())
                            }
                        },
                        _ => {}
                    }
                }
                fn_env.push((take pname, take bound_val))
            },
            none => {}
        }
        ai += 1usize
    }
    var fn_ret = List<EvalValue>()
    let body_res = match take capture eval_node(sources, declarations, bodies, mut state,
        none, fn_mod, body_id, mut fn_env, mut fn_ret, depth + 1usize) {
        success(v) => take v,
        failure(err) => {
            while state.type_env.len() > saved_type_env { let _ = state.type_env.pop() }
            if state.panic_direct {
                state.panic_direct = false
                throw CheckError(err.phase, call_span, err.message)
            }
            throw err
        }
    }
    while state.type_env.len() > saved_type_env { let _ = state.type_env.pop() }
    if fn_ret.len() == 2usize {
        returning.clear()
        returning.push(EvalValue.Unit)
        returning.push(fn_ret.pop().or_panic())
        return EvalValue.Unit
    }
    match take fn_ret.pop() {
        present(ret_v) => { return take ret_v },
        none => {}
    }
    body_res
}

fn eval_product_ctor(take field_names: List<List<u8>>, take arg_vals: List<EvalValue>,
    read arg_names: List<List<u8>?>, drop_info: (usize, NodeId)?, call_span: Span): EvalValue throws CheckError {
    var has_named = false
    for nm in arg_names.as_slice() { if nm.is_present() { has_named = true; break } }
    if !has_named {
        return EvalValue.Product(take field_names, take arg_vals, drop_info)
    }
    var ordered = with_capacity<EvalValue>(field_names.len())
    for fi in 0usize..field_names.len() {
        var found_idx: usize? = none
        for j in 0usize..arg_names.len() {
            if let present(nm) = arg_names[j].as_view(), nm.as_slice() == field_names[fi].as_slice() {
                found_idx = present(j)
                break
            }
        }
        if found_idx.is_none() && fi < arg_vals.len() && arg_names[fi].is_none() {
            found_idx = present(fi)
        }
        if let present(idx) = found_idx { ordered.push(clone_eval(read arg_vals[idx])) }
        else { throw CheckError(CheckPhase.Type, call_span, "missing product field in constant constructor") }
    }
    EvalValue.Product(take field_names, take ordered, drop_info)
}

fn eval_enum_variant_fact(read sources: List<SourceModule>, module_index: usize, item: SyntaxNode,
    fact_enum: EnumId?, bits: u128): EvalValue throws CheckError {
    let source = source_file(sources, module_index)
    let parsed = read source.syntax
    let bytes = source.bytes.as_slice()
    let m = if let present(eid) = fact_enum { eid.module_index } else { module_index }
    let var_name = if item.kind.is(NodeKind.Field) {
        try name(bytes, parsed, node(parsed, child(parsed, item, 1u32)))
    } else { List<u8>() }
    EvalValue.Enum(m, take var_name, bits, List<EvalValue>())
}

fn eval_literal_node(read sources: List<SourceModule>, module_index: usize, item: SyntaxNode,
    has_fact: bool): EvalValue throws CheckError {
    let source = source_file(sources, module_index)
    let parsed = read source.syntax
    let bytes = source.bytes.as_slice()
    match item.kind {
        NodeKind.Integer => {
            let (suffix, mag) = try integer(read bytes[item.span.begin as usize..item.span.end as usize], item.span)
            if let present(sc) = suffix { EvalValue.Bits(sc, mag) }
            else if !has_fact { EvalValue.OpenInt(mag) }
            else { EvalValue.Bits(Scalar.I32, mag) }
        },
        NodeKind.Floating => {
            let (sc, bits) = try floating_literal(read bytes[item.span.begin as usize..item.span.end as usize], none, item.span)
            EvalValue.Bits(sc, bits as u128)
        },
        NodeKind.Character | NodeKind.Byte => {
            let is_byte = item.kind.is(NodeKind.Byte)
            var diagnostics = Diagnostics()
            let present(code) = character_value(read bytes[item.span.begin as usize..item.span.end as usize],
                is_byte, item.span, mut diagnostics) else {
                let issue = diagnostics.issues[0usize]
                throw CheckError(CheckPhase.Lex, issue.span, issue.message)
            }
            EvalValue.Bits(if is_byte { Scalar.U8 } else { Scalar.Char }, code as u128)
        },
        _ => {
            if parsed.tokens[item.tokens.begin as usize].kind.is(Kind.PrefixedText) {
                var diagnostics = Diagnostics()
                let present(decoded) = take byte_string(read bytes[item.span.begin as usize..item.span.end as usize],
                    item.span, mut diagnostics) else {
                    throw CheckError(CheckPhase.Lex, item.span, "invalid constant byte literal")
                }
                EvalValue.Bytes(take decoded)
            } else {
                EvalValue.Text(module_index, item.span)
            }
        }
    }
}

fn eval_control_node(read sources: List<SourceModule>, read declarations: List<Constant>, read bodies: List<BodyFacts>,
    mut state: EvalState, const_index: usize?, module_index: usize, item: SyntaxNode,
    mut env: List<(List<u8>, EvalValue)>, mut returning: List<EvalValue>, depth: usize): EvalValue throws CheckError {
    let parsed = read source_file(sources, module_index).syntax
    match item.kind {
        NodeKind.Capture => {
            let v = try eval_node(sources, declarations, bodies, mut state,
                const_index, module_index, child(parsed, item, 0u32), mut env, mut returning, depth)
            if returning.len() == 2usize {
                let err = returning.pop().or_panic()
                returning.clear()
                EvalValue.Outcome(false, alloc.vec.from_array([take err]))
            } else {
                EvalValue.Outcome(true, alloc.vec.from_array([take v]))
            }
        },
        NodeKind.Success => {
            let inner = try eval_node(sources, declarations, bodies, mut state,
                const_index, module_index, child(parsed, item, 0u32), mut env, mut returning, depth)
            EvalValue.Outcome(true, alloc.vec.from_array([take inner]))
        },
        NodeKind.Failure => {
            let inner = try eval_node(sources, declarations, bodies, mut state,
                const_index, module_index, child(parsed, item, 0u32), mut env, mut returning, depth)
            EvalValue.Outcome(false, alloc.vec.from_array([take inner]))
        },
        NodeKind.Throw => {
            let err = try eval_node(sources, declarations, bodies, mut state,
                const_index, module_index, child(parsed, item, 0u32), mut env, mut returning, depth)
            returning.clear()
            returning.push(EvalValue.Unit)
            returning.push(take err)
            EvalValue.Unit
        },
        NodeKind.Try => {
            let v = try eval_node(sources, declarations, bodies, mut state,
                const_index, module_index, child(parsed, item, 0u32), mut env, mut returning, depth)
            if returning.len() == 2usize { return EvalValue.Unit }
            match read v {
                EvalValue.Outcome(true, payload) => {
                    if payload.is_empty() { EvalValue.Unit } else { clone_eval(read payload[0usize]) }
                },
                EvalValue.Outcome(false, payload) => {
                    let err = if payload.is_empty() { EvalValue.Unit } else { clone_eval(read payload[0usize]) }
                    returning.clear()
                    returning.push(EvalValue.Unit)
                    returning.push(take err)
                    EvalValue.Unit
                },
                _ => clone_eval(read v)
            }
        },
        NodeKind.Present => {
            let inner = try eval_node(sources, declarations, bodies, mut state,
                const_index, module_index, child(parsed, item, 0u32), mut env, mut returning, depth)
            EvalValue.Optional(true, alloc.vec.from_array([take inner]))
        },
        NodeKind.Return => {
            let val = if item.children.begin == item.children.end { EvalValue.Unit }
                else {
                    try eval_node(sources, declarations, bodies, mut state,
                        const_index, module_index, child(parsed, item, 0u32), mut env, mut returning, depth)
                }
            returning.clear()
            returning.push(clone_eval(read val))
            val
        },
        _ => {
            let val = if item.children.end > item.children.begin {
                try eval_node(sources, declarations, bodies, mut state,
                    const_index, module_index, child(parsed, item, 0u32), mut env, mut returning, depth)
            } else { EvalValue.Unit }
            if returning.is_empty() {
                returning.push(val)
                returning.push(EvalValue.Unit)
                returning.push(EvalValue.Unit)
            }
            EvalValue.Unit
        }
    }
}

fn eval_collection_node(read sources: List<SourceModule>, read declarations: List<Constant>, read bodies: List<BodyFacts>,
    mut state: EvalState, const_index: usize?, module_index: usize, item: SyntaxNode,
    mut env: List<(List<u8>, EvalValue)>, mut returning: List<EvalValue>, depth: usize): EvalValue throws CheckError {
    let parsed = read source_file(sources, module_index).syntax
    match item.kind {
        NodeKind.Tuple => {
            if item.children.begin == item.children.end { return EvalValue.Unit }
            var elems = with_capacity<EvalValue>((item.children.end - item.children.begin) as usize)
            for pos in item.children.begin..item.children.end {
                elems.push(try eval_node(sources, declarations, bodies, mut state,
                    const_index, module_index, parsed.children[pos as usize], mut env, mut returning, depth))
            }
            EvalValue.Tuple(take elems)
        },
        NodeKind.Array => {
            var elems = with_capacity<EvalValue>((item.children.end - item.children.begin) as usize)
            for pos in item.children.begin..item.children.end {
                elems.push(try eval_node(sources, declarations, bodies, mut state,
                    const_index, module_index, parsed.children[pos as usize], mut env, mut returning, depth))
            }
            EvalValue.Array(take elems)
        },
        _ => {
            let elem = try eval_node(sources, declarations, bodies, mut state,
                const_index, module_index, child(parsed, item, 0u32), mut env, mut returning, depth)
            let cnt_val = try eval_node(sources, declarations, bodies, mut state,
                const_index, module_index, child(parsed, item, 1u32), mut env, mut returning, depth)
            let (_, count) = try eval_bits(read cnt_val, item.span)
            var elems = with_capacity<EvalValue>(count as usize)
            for _ in 0usize..(count as usize) {
                if state.steps == 0usize { throw CheckError(CheckPhase.Limit, item.span, "constant evaluation exceeded the step budget") }
                state.steps -= 1usize
                elems.push(clone_eval(read elem))
            }
            EvalValue.Array(take elems)
        }
    }
}

fn eval_name_node(read sources: List<SourceModule>, read declarations: List<Constant>, read bodies: List<BodyFacts>,
    mut state: EvalState, fact_binding: Binding?, module_index: usize, item: SyntaxNode,
    read env: List<(List<u8>, EvalValue)>, depth: usize): EvalValue throws CheckError {
    let source = source_file(sources, module_index)
    let parsed = read source.syntax
    let bytes = source.bytes.as_slice()
    let spelling = try name(bytes, parsed, item)
    if let present(slot) = resolve_env(env, spelling.as_slice()) {
        return clone_eval(read env[slot].1)
    }
    if let present(Binding.Constant(target)) = fact_binding {
        return try eval_constant(sources, declarations, bodies, mut state, target, item.span, depth)
    }
    if let present(target) = try find_const_in_scope(sources, declarations, module_index, spelling.as_slice()) {
        return try eval_constant(sources, declarations, bodies, mut state, target, item.span, depth)
    }
    throw CheckError(CheckPhase.Name, item.span, "unresolved constant value")
}

fn eval_binding_node(read sources: List<SourceModule>, read declarations: List<Constant>, read bodies: List<BodyFacts>,
    mut state: EvalState, const_index: usize?, module_index: usize, item: SyntaxNode,
    mut env: List<(List<u8>, EvalValue)>, mut returning: List<EvalValue>, depth: usize): EvalValue throws CheckError {
    let source = source_file(sources, module_index)
    let parsed = read source.syntax
    let count = item.children.end - item.children.begin
    if count >= 2u32 {
        let last_id = child(parsed, item, count - 1u32)
        if !node(parsed, last_id).kind.is(NodeKind.LetElse) {
            let init_val = try eval_node(sources, declarations, bodies, mut state,
                const_index, module_index, last_id, mut env, mut returning, depth)
            try bind_eval_pattern(source, child(parsed, item, 0u32), read init_val, mut env)
        }
    }
    EvalValue.Unit
}

fn eval_other_node(read sources: List<SourceModule>, read declarations: List<Constant>, read bodies: List<BodyFacts>,
    mut state: EvalState, const_index: usize?, module_index: usize, id: NodeId, item: SyntaxNode,
    mut env: List<(List<u8>, EvalValue)>, mut returning: List<EvalValue>, depth: usize): EvalValue throws CheckError {
    match item.kind {
        NodeKind.Capture | NodeKind.Success | NodeKind.Failure | NodeKind.Throw | NodeKind.Try | NodeKind.Present | NodeKind.Return | NodeKind.Break =>
            try eval_control_node(sources, declarations, bodies, mut state,
                const_index, module_index, item, mut env, mut returning, depth),
        NodeKind.Tuple | NodeKind.Array | NodeKind.Repeat =>
            try eval_collection_node(sources, declarations, bodies, mut state,
                const_index, module_index, item, mut env, mut returning, depth),
        NodeKind.Binding =>
            try eval_binding_node(sources, declarations, bodies, mut state,
                const_index, module_index, item, mut env, mut returning, depth),
        NodeKind.Field => try eval_field(sources, declarations, bodies, mut state, const_index, module_index, id, mut env, mut returning, depth),
        NodeKind.Index => try eval_index(sources, declarations, bodies, mut state, const_index, module_index, id, mut env, mut returning, depth),
        NodeKind.Unary => try eval_unary(sources, declarations, bodies, mut state, const_index, module_index, id, mut env, mut returning, depth),
        NodeKind.Cast => try eval_cast(sources, declarations, bodies, mut state, const_index, module_index, id, mut env, mut returning, depth),
        NodeKind.Assign => try eval_assign(sources, declarations, bodies, mut state, const_index, module_index, id, mut env, mut returning, depth),
        NodeKind.While => try eval_while(sources, declarations, bodies, mut state, const_index, module_index, id, mut env, mut returning, depth),
        NodeKind.Loop => try eval_loop(sources, declarations, bodies, mut state, const_index, module_index, id, mut env, mut returning, depth),
        NodeKind.For => try eval_for(sources, declarations, bodies, mut state, const_index, module_index, id, mut env, mut returning, depth),
        NodeKind.Match => try eval_match(sources, declarations, bodies, mut state, const_index, module_index, id, mut env, mut returning, depth),
        _ => throw CheckError(CheckPhase.Feature, item.span, "unsupported expression in native required constant")
    }
}

fn eval_node(read sources: List<SourceModule>, read declarations: List<Constant>, read bodies: List<BodyFacts>,
    mut state: EvalState, const_index: usize?, module_index: usize, id: NodeId,
    mut env: List<(List<u8>, EvalValue)>, mut returning: List<EvalValue>, depth: usize): EvalValue throws CheckError {
    let source = source_file(sources, module_index)
    let parsed = read source.syntax
    var cur_id = id
    var item = node(parsed, cur_id)
    while item.kind.is(NodeKind.Group) || item.kind.is(NodeKind.DefaultValue) || item.kind.is(NodeKind.Unsafe) {
        if state.steps == 0usize {
            throw CheckError(CheckPhase.Limit, item.span, "constant evaluation exceeded the step budget")
        }
        state.steps -= 1usize
        cur_id = child(parsed, item, 0u32)
        item = node(parsed, cur_id)
    }
    if state.steps == 0usize {
        throw CheckError(CheckPhase.Limit, item.span, "constant evaluation exceeded the step budget")
    }
    state.steps -= 1usize
    let fact_opt = if let present(ci) = const_index, ci < bodies.len() {
        bodies[ci].expression(cur_id)
    } else { none }
    if let present(fact) = fact_opt {
        if let present(bits) = fact.integer {
            return EvalValue.Bits(fact.scalar.or(Scalar.I32), bits)
        }
        if let present(Binding.TypeIdentity(identity)) = fact.binding {
            return EvalValue.Identity(identity)
        }
        if let present(Binding.EnumVariant(bits)) = fact.binding {
            return try eval_enum_variant_fact(sources, module_index, item, fact.enumeration, bits)
        }
    }
    match item.kind {
        NodeKind.Unit => EvalValue.Unit,
        NodeKind.Boolean => EvalValue.Bits(Scalar.Bool, (source.bytes.as_slice()[item.span.begin as usize] == b't') as u128),
        NodeKind.None => EvalValue.Optional(false, List<EvalValue>()),
        NodeKind.Integer | NodeKind.Floating | NodeKind.Character | NodeKind.Byte | NodeKind.Text =>
            try eval_literal_node(sources, module_index, item, fact_opt.is_present()),
        NodeKind.Name => {
            let binding = if let present(fact) = fact_opt { fact.binding } else { none }
            try eval_name_node(sources, declarations, bodies, mut state, binding, module_index, item, env, depth)
        },
        NodeKind.Binary => try eval_binary(sources, declarations, bodies, mut state, const_index, module_index, cur_id, mut env, mut returning, depth),
        NodeKind.Block => try eval_block(sources, declarations, bodies, mut state, const_index, module_index, cur_id, mut env, mut returning, depth),
        NodeKind.If => try eval_if(sources, declarations, bodies, mut state, const_index, module_index, cur_id, mut env, mut returning, depth),
        NodeKind.Call => try eval_call(sources, declarations, bodies, mut state, const_index, module_index, cur_id, mut env, mut returning, depth),
        _ => try eval_other_node(sources, declarations, bodies, mut state, const_index, module_index, cur_id, item, mut env, mut returning, depth)
    }
}

// Evaluates every constant. Without `recover` the first failure is thrown. With `recover` a constant
// whose evaluation fails leaves its error in `errors` and no value; the others are still evaluated,
// so each independent failure is reported.
pub fn evaluate(read sources: List<SourceModule>, read declarations: List<Constant>,
    read bodies: List<BodyFacts>, recover: bool, mut errors: List<CheckError>): List<Value?> throws CheckError {
    var values = with_capacity<Value?>(declarations.len())
    var eval_cache = with_capacity<EvalValue?>(declarations.len())
    var visiting = List<bool>()
    visiting.resize(declarations.len(), false)
    for _ in 0usize..declarations.len() {
        values.push(none)
        eval_cache.push(none)
    }
    var state = EvalState(take values, take eval_cache, take visiting, 2000000usize, false, List<(List<u8>, List<u8>)>())
    for index in 0usize..declarations.len() {
        state.steps = 2000000usize
        if state.eval_cache[index].as_view().is_present() { continue }
        let declaration = declarations[index]
        if let ConstantType.StaticAtomic(_, _) | ConstantType.StaticOptionalCell(_, _) = declaration.ty { continue }
        let span = node(source_file(sources, declaration.module_index).syntax, declaration.initializer).span
        if !recover {
            if let ConstantType.StaticProduct(_, _) = declaration.ty {
                if let failure(err) = capture eval_constant(sources, declarations, bodies, mut state, index, span, 0usize) {
                    for vi in 0usize..state.visiting.len() { state.visiting[vi] = false }
                    if let CheckPhase.Constant | CheckPhase.Limit = err.phase { throw err }
                }
                continue
            }
            let _ = try eval_constant(sources, declarations, bodies, mut state, index, span, 0usize)
            continue
        }
        let static_product = if let ConstantType.StaticProduct(_, _) = declaration.ty { true } else { false }
        if let failure(err) = capture eval_constant(sources, declarations, bodies, mut state, index, span, 0usize) {
            // Leave no state of the failed evaluation behind for the next constant.
            for vi in 0usize..state.visiting.len() { state.visiting[vi] = false }
            state.panic_direct = false
            state.type_env.clear()
            let shown = !static_product || (if let CheckPhase.Constant | CheckPhase.Limit = err.phase { true } else { false })
            // A constant that reaches an earlier failed one fails with that same error.
            var repeated = false
            for ei in 0usize..errors.len() {
                let earlier = errors[ei]
                if earlier.span.source == err.span.source && earlier.span.begin == err.span.begin &&
                    earlier.span.end == err.span.end && earlier.message == err.message { repeated = true }
            }
            if shown && !repeated { errors.push(err) }
        }
    }
    take state.values
}

internal fn scalar_expression<region r>(read context: super.super.Context<region r>, root: NodeId,
    scalar: Scalar): u128 throws CheckError {
    let checked_res = capture super.super.checking.body_checking.check_body(context, root, ValueType.Concrete(scalar), true, false)
    let facts = match take checked_res {
        success(checked) => {
            let super.super.CheckedDefinition.Body(f, _, _) = take checked else {
                throw CheckError(CheckPhase.Feature, node(context.source.syntax, root).span,
                    "required constant expression did not produce a checked value")
            }
            take f
        },
        failure(err) => {
            if let CheckPhase.Feature = err.phase {
                BodyFacts(List<super.super.ClosureCapture>(), 0usize, List<super.super.Expression?>(),
                    alloc.hash_map.Map<u32, super.super.MutArgument>(), alloc.hash_map.Map<u32, super.super.ErasedArgument>(),
                    Set<usize>(), Set<usize>(), Set<(bool, usize)>(), List<(usize, nylon_types.ScalarArray)>(), List<(usize, ValueType)>(), none)
            } else { throw err }
        }
    }
    var bodies = with_capacity<BodyFacts>(context.constants.len() + 1usize)
    var values = with_capacity<Value?>(context.constants.len())
    var cache = with_capacity<EvalValue?>(context.constants.len())
    var visiting = List<bool>()
    visiting.resize(context.constants.len(), false)
    for _ in 0usize..context.constants.len() {
        bodies.push(BodyFacts(List<super.super.ClosureCapture>(), 0usize, List<super.super.Expression?>(), alloc.hash_map.Map<u32, super.super.MutArgument>(), alloc.hash_map.Map<u32, super.super.ErasedArgument>(),
            Set<usize>(), Set<usize>(), Set<(bool, usize)>(), List<(usize, nylon_types.ScalarArray)>(), List<(usize, ValueType)>(), none))
        values.push(none)
        cache.push(none)
    }
    bodies.push(take facts)
    var pending = List<usize>()
    pending.push(context.constants.len())
    var checked_constants = Set<usize>()
    while let present(current) = pending.pop() {
        var dependencies = List<usize>()
        for expression in bodies[current].expressions.as_slice() {
            if let present(fact) = expression, let present(Binding.Constant(target)) = fact.binding {
                let key = target
                if checked_constants.insert(key) { dependencies.push(target) }
            }
        }
        for target in dependencies.as_slice() {
            let declaration = context.constants[target]
            let empty = List<super.super.GenericArgument>()
            let owner = declaration.module_index
            let definition = super.super.Context(source_file(context.sources, owner), context.sources,
                super.super.FunctionId(owner, 0usize), context.declarations, context.layouts, context.constants,
                read context.package_mounts[context.sources[owner].package_index], context.package_mounts,
                context.libraries, empty.as_slice(), context.tuples, context.types)
            let expected = match declaration.ty {
                ConstantType.Scalar(value) | ConstantType.StaticScalar(value, _) => ValueType.Concrete(value),
                ConstantType.StaticText(_) => ValueType.Text(nylon_types.SliceBacking.Static),
                ConstantType.Deferred(annotation) | ConstantType.StaticProduct(annotation, _) => {
                    let ann = node(definition.source.syntax, annotation)
                    let dt = try super.super.types.nominal_types.signature_type(context.types.store, context.sources,
                        context.declarations, context.layouts, read context.package_mounts[context.sources[owner].package_index],
                        context.libraries, owner, ann, true, true, false, true)
                    ValueType.from_data(context.types.store, dt)
                },
                _ => { throw CheckError(CheckPhase.Feature, node(context.source.syntax, root).span,
                    "required constant expression cannot use this static storage") }
            }
            let dependency = take try super.super.checking.body_checking.check_body(definition, declaration.initializer,
                expected, true, false)
            let super.super.CheckedDefinition.Body(checked_facts, _, _) = take dependency else {
                throw CheckError(CheckPhase.Feature, node(definition.source.syntax, declaration.initializer).span,
                    "required constant initializer did not produce a checked value")
            }
            bodies[target] = take checked_facts
            pending.push(target)
        }
    }
    var env = List<(List<u8>, EvalValue)>()
    var returning = List<EvalValue>()
    var state = EvalState(take values, take cache, take visiting, 2000000usize, false, List<(List<u8>, List<u8>)>())
    let value = match take capture eval_node(context.sources, context.constants, bodies, mut state,
        present(context.constants.len()), context.owner.module_index, root, mut env, mut returning, 0usize) {
        success(value) => take value,
        failure(error) => {
            if let CheckPhase.Constant = error.phase {
                if error.message == "integer overflow in required constant" {
                    throw CheckError(CheckPhase.Type, error.span, "required integer constant overflows")
                }
                throw CheckError(CheckPhase.Type, error.span, error.message)
            }
            throw error
        }
    }
    let (actual, bits) = try eval_bits(read value, node(context.source.syntax, root).span)
    if !actual.is(scalar) {
        throw CheckError(CheckPhase.Type, node(context.source.syntax, root).span, "const argument does not match its declared type")
    }
    bits
}
