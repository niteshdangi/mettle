import alloc.vec.{ List, with_capacity }
import core.text.Text
import nylon_foundation.{ Diagnostics, Span }
import nylon_syntax.{ text_literal }
import nylon_types.{ Scalar }
import super.super.super.{ source_file, CheckError, CheckPhase, SourceModule }
import super.{ EvalValue, Value }

pub parent fn contains_local_view(read val: EvalValue): bool {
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

// Values compared structurally by `==` and `!=` rather than as bits.
pub parent fn is_aggregate_eval(read value: EvalValue): bool {
    match value {
        EvalValue.Identity(_) | EvalValue.Enum(_, _, _, _) | EvalValue.Optional(_, _) => true,
        EvalValue.Text(_, _) | EvalValue.Bytes(_) | EvalValue.Unit => true,
        _ => false
    }
}

pub parent fn clone_eval(read value: EvalValue): EvalValue {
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

pub parent fn eval_to_public(read val: EvalValue): Value? {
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

pub parent fn eval_bits(read val: EvalValue, span: Span): (Scalar, u128) throws CheckError {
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

pub parent fn eval_equal(read sources: List<SourceModule>, read left: EvalValue, read right: EvalValue, span: Span): bool throws CheckError {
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
