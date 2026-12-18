import alloc.vec.List
import nylon_foundation.{ Diagnostics, Span }
import nylon_syntax.{ Kind, NodeId, NodeKind, character_value }
import nylon_types.{ Scalar, ScalarArray, SliceBacking, SliceElement }
import super.super.super.{ Binding, Body, CheckError, CheckPhase, CheckReason, Context, Fact, Local, ValueType, checked_fact, child, integer, name, node, operator_span }
import super.super.super.syntax_access.unsupported_reason
import super.super.store_support.{ require_value_type, store_enum_id, store_index_info, store_product_id, store_scalar, store_to_data_type, store_tuple_components, store_value_type, value_is_non_scalar, value_is_owned, value_scalar }
import super.{ ScalarInterval }
import super.store_patterns.{ bind_copy_tuple_pattern, bind_store_tuple_pattern, check_store_sum_pattern, pattern_variant }
import super.variant_matching.{ bind_variant_payload, optional_pattern }

pub parent fn domain_max(scalar: Scalar): u128 {
    if scalar.is(Scalar.Bool) { return 1u128 }
    if scalar.is(Scalar.Char) { return 0x10ffffu128 }
    scalar.integer_mask()
}

fn ordered_bits(read body: Body, id: NodeId, scalar: Scalar, span: Span): u128 throws CheckError {
    let present(fact) = checked_fact(body, id) else { throw unsupported_reason(span, CheckReason.InvalidPatternLiteral) }
    let present(bits) = fact.integer else { throw unsupported_reason(span, CheckReason.InvalidPatternLiteral) }
    if scalar.is_signed() { bits ^ (1u128 << (scalar.integer_width() - 1u32)) } else { bits }
}

// Merge overlapping or adjacent intervals. Subtract only in increasing
// order so adjacency at the largest endpoint never wraps.
fn cover_interval(mut ranges: List<ScalarInterval>, interval: ScalarInterval): bool {
    var low = interval.low
    var high = interval.high
    var at = 0usize
    while at < ranges.len() {
        let old = ranges[at]
        if old.low <= low && old.high >= high { return false }
        if (old.high < low && low - old.high > 1u128) ||
            (high < old.low && old.low - high > 1u128) {
            at += 1usize
            continue
        }
        if old.low < low { low = old.low }
        if old.high > high { high = old.high }
        let _ = ranges.swap_remove(at)
    }
    ranges.push(ScalarInterval(low, high))
    true
}

pub parent fn cover_pattern<region r>(read context: Context<region r>, read body: Body, id: NodeId,
    scalar: Scalar, mut ranges: List<ScalarInterval>, mut redundant: List<Span>): bool throws CheckError {
    let parsed = read context.source.syntax
    let pattern = node(parsed, id)
    if pattern.kind.is(NodeKind.PatternAt) {
        return try cover_pattern(context, body, child(parsed, pattern, 1u32), scalar, mut ranges, mut redundant)
    }
    if pattern.kind.is(NodeKind.PatternOr) {
        var useful = false
        for i in pattern.children.begin..pattern.children.end {
            let part = parsed.children[i as usize]
            if try cover_pattern(context, body, part, scalar, mut ranges, mut redundant) {
                useful = true
            } else if redundant.is_empty() {
                redundant.push(node(parsed, part).span)
            }
        }
        return useful
    }
    if pattern.kind.is(NodeKind.PatternWildcard) || pattern.kind.is(NodeKind.Name) {
        return cover_interval(mut ranges, ScalarInterval(0u128, domain_max(scalar)))
    }
    if pattern.kind.is(NodeKind.PatternRange) {
        let low = try ordered_bits(body, child(parsed, pattern, 0u32), scalar, pattern.span)
        let high = try ordered_bits(body, child(parsed, pattern, 1u32), scalar, pattern.span)
        let op = try operator_span(parsed, pattern)
        let bytes = context.source.bytes.as_slice()
        let inclusive = read bytes[op.begin as usize..op.end as usize] == b"..="
        return cover_interval(mut ranges, ScalarInterval(low, if inclusive { high } else { high - 1u128 }))
    }
    let bit = try ordered_bits(body, id, scalar, pattern.span)
    cover_interval(mut ranges, ScalarInterval(bit, bit))
}

internal fn check_scalar_pattern<region r>(read context: Context<region r>, mut body: Body,
    id: NodeId, scalar: Scalar, register_bindings: bool = true): Unit throws CheckError {
    let parsed = read context.source.syntax
    let bytes = context.source.bytes.as_slice()
    let pattern = node(parsed, id)
    if pattern.kind.is(NodeKind.PatternOr) {
        for position in pattern.children.begin..pattern.children.end {
            try check_scalar_pattern(context, mut body, parsed.children[position as usize], scalar,
                register_bindings && position == pattern.children.begin)
        }
        return
    }
    if pattern.kind.is(NodeKind.PatternWildcard) { return }
    if pattern.kind.is(NodeKind.Name) {
        let sp = try name(bytes, parsed, pattern)
        let vt = ValueType.Concrete(scalar)
        let slot = if register_bindings {
            let b = Binding.Local(body.local_count)
            body.local_count += 1usize
            body.bind_local(take sp, Local(present(vt), b, false))
            b
        } else {
            let present(existing) = context.resolve(body, sp) else {
                throw CheckError(CheckPhase.Name, pattern.span, "or-pattern alternatives must bind identical names")
            }
            existing.binding
        }
        body.record(id, Fact(present(vt), present(slot), none))
        return
    }
    if pattern.kind.is(NodeKind.PatternAt) {
        let name_id = child(parsed, pattern, 0u32)
        let sub_id = child(parsed, pattern, 1u32)
        let sp = try name(bytes, parsed, node(parsed, name_id))
        let vt = ValueType.Concrete(scalar)
        let slot = if register_bindings {
            let b = Binding.Local(body.local_count)
            body.local_count += 1usize
            body.bind_local(take sp, Local(present(vt), b, false))
            b
        } else {
            let present(existing) = context.resolve(body, sp) else {
                throw CheckError(CheckPhase.Name, node(parsed, name_id).span, "or-pattern alternatives must bind identical names")
            }
            existing.binding
        }
        body.record(name_id, Fact(present(vt), present(slot), none))
        try check_scalar_pattern(context, mut body, sub_id, scalar, register_bindings)
        return
    }
    if pattern.kind.is(NodeKind.PatternRange) {
        if scalar.is(Scalar.Bool) {
            throw CheckError(CheckPhase.Type, pattern.span, "range pattern requires integer or char bounds")
        }
        let child_count = pattern.children.end - pattern.children.begin
        if child_count != 2u32 { throw unsupported_reason(pattern.span, CheckReason.InvalidPatternRange) }
        let lo_id = child(parsed, pattern, 0u32)
        let hi_id = child(parsed, pattern, 1u32)
        try check_scalar_pattern(context, mut body, lo_id, scalar, false)
        try check_scalar_pattern(context, mut body, hi_id, scalar, false)
        let present(lo_fact) = checked_fact(body, lo_id) else { throw unsupported_reason(pattern.span, CheckReason.InvalidPatternRange) }
        let present(hi_fact) = checked_fact(body, hi_id) else { throw unsupported_reason(pattern.span, CheckReason.InvalidPatternRange) }
        let present(lo_bits) = lo_fact.integer else { throw unsupported_reason(pattern.span, CheckReason.InvalidPatternRange) }
        let present(hi_bits) = hi_fact.integer else { throw unsupported_reason(pattern.span, CheckReason.InvalidPatternRange) }
        let present(op_idx) = pattern.operation else { throw unsupported_reason(pattern.span, CheckReason.InvalidPatternRange) }
        let op_sp = parsed.tokens[op_idx as usize].span
        let inclusive = read bytes[op_sp.begin as usize..op_sp.end as usize] == b"..="
        let greater = if scalar.is_signed() {
            let w = scalar.integer_width()
            let sign_bit = 1u128 << (w - 1u32)
            let lo_neg = (lo_bits & sign_bit) != 0u128
            let hi_neg = (hi_bits & sign_bit) != 0u128
            (!lo_neg && hi_neg) || (lo_neg == hi_neg && lo_bits > hi_bits)
        } else {
            lo_bits > hi_bits
        }
        if greater || (!inclusive && lo_bits == hi_bits) {
            throw CheckError(CheckPhase.Type, pattern.span, "empty or reversed range pattern")
        }
        body.record(id, Fact(present(ValueType.Concrete(scalar)), none, none))
        return
    }
    if !pattern.kind.is(NodeKind.PatternLiteral) && !pattern.kind.is(NodeKind.Integer) &&
        !pattern.kind.is(NodeKind.Character) && !pattern.kind.is(NodeKind.Byte) &&
        !pattern.kind.is(NodeKind.Boolean) && !pattern.kind.is(NodeKind.Unary) {
        throw CheckError(CheckPhase.Type, pattern.span, "incompatible aggregate shape")
    }
    let token = parsed.tokens[(pattern.tokens.end - 1u32) as usize]
    let spelling = read context.source.bytes.as_slice()[token.span.begin as usize..token.span.end as usize]
    let bits = if token.kind.is(Kind.Byte) || token.kind.is(Kind.Character) {
        let byte = token.kind.is(Kind.Byte)
        if !scalar.is(if byte { Scalar.U8 } else { Scalar.Char }) {
            throw CheckError(CheckPhase.Type, pattern.span, "literal pattern type does not match the scrutinee")
        }
        var diagnostics = Diagnostics()
        let present(value) = character_value(spelling, byte, token.span, mut diagnostics) else { throw unsupported_reason(pattern.span, CheckReason.InvalidPatternLiteral) }
        value as u128
    } else if token.kind.is(Kind.Integer) && scalar.integer_width() != 0u32 {
        let (suffix, magnitude) = try integer(spelling, token.span)
        let negative = pattern.tokens.end - pattern.tokens.begin == 2u32
        let mask = scalar.integer_mask()
        let limit = if scalar.is_signed() { (mask >> 1u32) + (negative as u128) } else { mask }
        let mismatched_suffix = if let present(declared) = suffix { !declared.is(scalar) } else { false }
        if mismatched_suffix || (negative && !scalar.is_signed()) || magnitude > limit {
            let msg = match scalar {
                Scalar.I8 => "pattern literal is outside the i8 range",
                Scalar.I16 => "pattern literal is outside the i16 range",
                Scalar.I32 => "pattern literal is outside the i32 range",
                Scalar.I64 => "pattern literal is outside the i64 range",
                Scalar.I128 => "pattern literal is outside the i128 range",
                Scalar.Isize => "pattern literal is outside the isize range",
                Scalar.U8 => "pattern literal is outside the u8 range",
                Scalar.U16 => "pattern literal is outside the u16 range",
                Scalar.U32 => "pattern literal is outside the u32 range",
                Scalar.U64 => "pattern literal is outside the u64 range",
                Scalar.U128 => "pattern literal is outside the u128 range",
                Scalar.Usize => "pattern literal is outside the usize range",
                _ => "pattern literal is outside the integer range"
            }
            throw CheckError(CheckPhase.Type, pattern.span, msg)
        }
        if negative { 0u128.wrapping_sub(magnitude) & mask } else { magnitude }
    } else if scalar.is(Scalar.Bool) && (spelling == b"true" || spelling == b"false") {
        (spelling == b"true") as u128
    } else { throw unsupported_reason(pattern.span, CheckReason.InvalidPatternLiteral) }
    body.record(id, Fact(present(ValueType.Concrete(scalar)), none, present(bits)))
}

internal fn is_array_or_slice_value(ty: ValueType): bool {
    match ty {
        ValueType.Array(_) | ValueType.TrackedSlice(SliceElement.Byte, SliceBacking.Anonymous) | ValueType.TrackedSlice(SliceElement.Byte, SliceBacking.Static) | ValueType.ByteArray(_) => true,
        ValueType.MutableBytes(_) | ValueType.TrackedSlice(_, _) => true,
        _ => false
    }
}

internal fn is_store_array_or_slice<region r>(read context: Context<region r>, ty: ValueType): bool {
    if is_array_or_slice_value(ty) { return true }
    if let ValueType.Store(tid) = ty {
        return store_index_info(context, tid).is_present()
    }
    false
}

internal fn check_array_pattern<region r>(read context: Context<region r>, mut body: Body,
    id: NodeId, scrutinee: ValueType, taking: bool, register_bindings: bool = true,
    writable: bool = false): bool throws CheckError {
    let parsed = read context.source.syntax
    let bytes = context.source.bytes.as_slice()
    let pattern = node(parsed, id)
    if !pattern.kind.is(NodeKind.PatternArray) { throw unsupported_reason(pattern.span, CheckReason.InvalidPatternShape) }
    let (elem_ty, slice_rest_ty, static_len) = match scrutinee {
        ValueType.Array(arr) => (ValueType.Concrete(arr.element), scrutinee, present(arr.count)),
        ValueType.TrackedSlice(SliceElement.Byte, SliceBacking.Anonymous) | ValueType.MutableBytes(_) => (ValueType.Concrete(Scalar.U8), ValueType.TrackedSlice(SliceElement.Byte, SliceBacking.Anonymous), none),
        ValueType.TrackedSlice(SliceElement.Byte, SliceBacking.Static) | ValueType.ByteArray(_) => (ValueType.Concrete(Scalar.U8), ValueType.TrackedSlice(SliceElement.Byte, SliceBacking.Static), none),
        ValueType.TrackedSlice(SliceElement.Product(p), SliceBacking.Anonymous) => {
            let el = if context.declarations[p.module_index].products[p.index].copyable {
                ValueType.Product(p)
            } else { ValueType.ReadProduct(p) }
            (el, ValueType.TrackedSlice(SliceElement.Product(p), SliceBacking.Anonymous), none)
        },
        ValueType.TrackedSlice(se, backing) => (ValueType.from_data(context.types.store, context.types.store.slice_element_value_type(se)), ValueType.TrackedSlice(se, backing), none),
        ValueType.Store(tid) => {
            if let present((elem_tid, len_opt, _)) = store_index_info(context, tid) {
                let slen = if let present(cnt) = len_opt { present(cnt as usize) } else { none }
                (store_value_type(context, elem_tid), scrutinee, slen)
            } else {
                throw CheckError(CheckPhase.Type, pattern.span, "array pattern requires an array or slice scrutinee")
            }
        },
        _ => {
            throw CheckError(CheckPhase.Type, pattern.span, "array pattern requires an array or slice scrutinee")
        }
    }
    let n = (pattern.children.end - pattern.children.begin) as usize
    var rest_idx: usize? = none
    for ci in 0usize..n {
        let cn = node(parsed, child(parsed, pattern, ci as u32))
        let is_rest = cn.kind.is(NodeKind.PatternRest) ||
            (cn.kind.is(NodeKind.PatternAt) && node(parsed, child(parsed, cn, 1u32)).kind.is(NodeKind.PatternRest))
        if is_rest {
            if rest_idx.is_present() {
                throw CheckError(CheckPhase.Type, cn.span, "a slice pattern has only one rest")
            }
            rest_idx = present(ci)
        }
    }
    if let present(slen) = static_len {
        if rest_idx.is_none() && slen != n {
            throw CheckError(CheckPhase.Type, pattern.span, "pattern length does not match")
        }
        if rest_idx.is_present() && slen + 1usize < n {
            throw CheckError(CheckPhase.Type, pattern.span, "pattern length does not match")
        }
    }
    var irrefutable = if static_len.is_present() { true }
        else { rest_idx.is_present() && n == 1usize }
    for ci in 0usize..n {
        let cid = child(parsed, pattern, ci as u32)
        let cnode = node(parsed, cid)
        if rest_idx == present(ci) {
            if cnode.kind.is(NodeKind.PatternAt) {
                let name_id = child(parsed, cnode, 0u32)
                let bound_rest_ty = if let ValueType.Array(arr) = scrutinee {
                    ValueType.Array(ScalarArray(arr.element, arr.count - (n - 1usize)))
                } else if let ValueType.Store(tid) = scrutinee,
                    let present((elem_tid, count)) = context.types.store.array_parts(tid),
                    let present(elem_sc) = store_scalar(elem_tid) {
                    ValueType.Array(ScalarArray(elem_sc, (count as usize) - (n - 1usize)))
                } else { slice_rest_ty }
                let sp = try name(bytes, parsed, node(parsed, name_id))
                let slot = if register_bindings {
                    let idx = body.local_count
                    let b = Binding.Local(idx)
                    body.local_count += 1usize
                    if writable {
                        let _ = body.mut_slice_locals.insert(idx + 0usize)
                    }
                    body.bind_local(take sp, Local(present(bound_rest_ty), b, writable))
                    b
                } else {
                    let present(existing) = context.resolve(body, sp) else {
                        throw CheckError(CheckPhase.Name, node(parsed, name_id).span, "or-pattern alternatives must bind identical names")
                    }
                    existing.binding
                }
                body.record(name_id, Fact(present(bound_rest_ty), present(slot), none))
                body.record(cid, Fact(present(bound_rest_ty), none, none))
            }
            continue
        }
        let child_irref = try check_subpattern(context, mut body, cid, elem_ty, taking, register_bindings, writable)
        if !child_irref { irrefutable = false }
    }
    body.record(id, Fact(present(scrutinee), none, none))
    irrefutable
}

internal fn check_subpattern<region r>(read context: Context<region r>, mut body: Body,
    id: NodeId, ty: ValueType, taking: bool, register_bindings: bool = true,
    writable: bool = false): bool throws CheckError {
    let parsed = read context.source.syntax
    let bytes = context.source.bytes.as_slice()
    let pattern = node(parsed, id)
    if pattern.kind.is(NodeKind.PatternWildcard) { return true }
    if pattern.kind.is(NodeKind.PatternRest) {
        throw CheckError(CheckPhase.Type, pattern.span, "rest pattern requires an array context")
    }
    if pattern.kind.is(NodeKind.Name) {
        let sp = try name(bytes, parsed, pattern)
        if let present(cidx) = try super.super.super.constant_target(context, context.owner.module_index, sp, pattern.span) {
            let c = context.constants[cidx]
            match c.ty {
                super.super.super.ConstantType.Scalar(sc) if sc.integer_width() != 0u32 || sc.is(Scalar.Bool) => {},
                _ => { throw CheckError(CheckPhase.Type, pattern.span, "constant pattern supports only integer and bool constants") }
            }
        }
        let slot = if register_bindings {
            let b = Binding.Local(body.local_count)
            body.local_count += 1usize
            body.bind_local(take sp, Local(present(ty), b, writable))
            b
        } else {
            let present(existing) = context.resolve(body, sp) else {
                throw CheckError(CheckPhase.Name, pattern.span, "or-pattern alternatives must bind identical names")
            }
            existing.binding
        }
        body.record(id, Fact(present(ty), present(slot), none))
        return true
    }
    if pattern.kind.is(NodeKind.PatternAt) {
        let name_id = child(parsed, pattern, 0u32)
        let sub_id = child(parsed, pattern, 1u32)
        if taking && value_is_owned(context, present(ty)) && !node(parsed, sub_id).kind.is(NodeKind.PatternWildcard) {
            throw CheckError(CheckPhase.Ownership, pattern.span, "non-Copy at-pattern cannot move both whole value and payload")
        }
        let sp = try name(bytes, parsed, node(parsed, name_id))
        let slot = if register_bindings {
            let b = Binding.Local(body.local_count)
            body.local_count += 1usize
            body.bind_local(take sp, Local(present(ty), b, writable))
            b
        } else {
            let present(existing) = context.resolve(body, sp) else {
                throw CheckError(CheckPhase.Name, node(parsed, name_id).span, "or-pattern alternatives must bind identical names")
            }
            existing.binding
        }
        body.record(name_id, Fact(present(ty), present(slot), none))
        return try check_subpattern(context, mut body, sub_id, ty, taking, register_bindings, writable)
    }
    if pattern.kind.is(NodeKind.PatternOr) {
        var any_irref = false
        for position in pattern.children.begin..pattern.children.end {
            let child_irref = try check_subpattern(context, mut body, parsed.children[position as usize], ty,
                taking, register_bindings && position == pattern.children.begin, writable)
            if child_irref { any_irref = true }
        }
        return any_irref
    }
    if pattern.kind.is(NodeKind.PatternArray) {
        return try check_array_pattern(context, mut body, id, ty, taking, register_bindings, writable)
    }
    if pattern.kind.is(NodeKind.PatternTuple) {
        if let ValueType.Product(prod) = ty {
            try bind_copy_tuple_pattern(context, mut body, id, prod, register_bindings)
            return false
        }
        if let ValueType.Store(tid) = ty {
            if let present(prod) = store_product_id(context, tid) {
                try bind_copy_tuple_pattern(context, mut body, id, prod, register_bindings)
                return false
            }
            if let present(elems) = store_tuple_components(context, tid) {
                try bind_store_tuple_pattern(context, mut body, id, tid, elems.as_slice(), register_bindings)
                return false
            }
        }
        throw CheckError(CheckPhase.Type, pattern.span, "tuple pattern requires a tuple value")
    }
    if pattern.kind.is(NodeKind.PatternRange) || pattern.kind.is(NodeKind.PatternLiteral) ||
        pattern.kind.is(NodeKind.Integer) || pattern.kind.is(NodeKind.Character) ||
        pattern.kind.is(NodeKind.Byte) || pattern.kind.is(NodeKind.Boolean) || pattern.kind.is(NodeKind.Unary) {
        if value_is_non_scalar(context, ty) {
            throw CheckError(CheckPhase.Type, pattern.span, "scalar pattern cannot match a non-scalar scrutinee")
        }
        let scalar = value_scalar(context, mut body, ty).or(Scalar.I32)
        try require_value_type(context, mut body, present(ty), ValueType.Concrete(scalar), pattern.span)
        try check_scalar_pattern(context, mut body, id, scalar, register_bindings)
        return false
    }
    if pattern.kind.is(NodeKind.PatternVariant) || pattern.kind.is(NodeKind.PatternProduct) || pattern.kind.is(NodeKind.None) {
        let read_payload = !taking && value_is_owned(context, present(ty))
        if let ValueType.Enumeration(owner) = ty {
            let _ = try pattern_variant(context, mut body, id, owner, true, read_payload, register_bindings, writable)
            return false
        }
        if let ValueType.Optional(payload) = ty {
            let arity = pattern.children.end - pattern.children.begin
            if pattern.kind.is(NodeKind.None) || arity == 1u32 { return false }
            let tag = node(parsed, child(parsed, pattern, 0u32)).span
            let alt = try optional_pattern(read bytes[tag.begin as usize..tag.end as usize], arity, pattern.span)
            if !alt {
                let _ = try bind_variant_payload(context, mut body, pattern, context.types.store.copy_value_type(payload), true, writable, register_bindings, read_payload)
            }
            return false
        }
        if let ValueType.Outcome(outcome) = ty {
            let arity = pattern.children.end - pattern.children.begin
            if arity != 2u32 { throw unsupported_reason(pattern.span, CheckReason.InvalidOutcomePattern) }
            let tag = node(parsed, child(parsed, pattern, 0u32)).span
            let spelling = read bytes[tag.begin as usize..tag.end as usize]
            if spelling != b"success" && spelling != b"failure" { throw unsupported_reason(pattern.span, CheckReason.InvalidOutcomePattern) }
            let payload = if spelling == b"failure" { outcome.err } else { outcome.ok }
            let _ = try bind_variant_payload(context, mut body, pattern, context.types.store.effect_value_type(payload), true, writable, register_bindings, read_payload)
            return false
        }
        if let ValueType.Store(tid) = ty {
            if let present(owner) = store_enum_id(context, tid) {
                let _ = try pattern_variant(context, mut body, id, owner, true, read_payload, register_bindings, writable)
                return false
            }
            if let present(payload_tid) = context.types.store.optional_payload(tid) {
                let arity = pattern.children.end - pattern.children.begin
                if pattern.kind.is(NodeKind.None) || arity == 1u32 { return false }
                let tag = node(parsed, child(parsed, pattern, 0u32)).span
                let alt = try optional_pattern(read bytes[tag.begin as usize..tag.end as usize], arity, pattern.span)
                if !alt {
                    let _ = try bind_variant_payload(context, mut body, pattern, store_to_data_type(context, payload_tid), true, writable, register_bindings, read_payload)
                }
                return false
            }
            if let present((ok_tid, err_tid)) = context.types.store.outcome_parts(tid) {
                let arity = pattern.children.end - pattern.children.begin
                if arity != 2u32 { throw unsupported_reason(pattern.span, CheckReason.InvalidOutcomePattern) }
                let tag = node(parsed, child(parsed, pattern, 0u32)).span
                let sp = read bytes[tag.begin as usize..tag.end as usize]
                if sp != b"success" && sp != b"failure" { throw unsupported_reason(pattern.span, CheckReason.InvalidOutcomePattern) }
                let pay_tid = if sp == b"failure" { err_tid } else { ok_tid }
                let _ = try bind_variant_payload(context, mut body, pattern, store_to_data_type(context, pay_tid), true, writable, register_bindings, read_payload)
                return false
            }
            if context.types.store.is_sum(tid) {
                let _ = try check_store_sum_pattern(context, mut body, id, tid, true, read_payload, register_bindings, writable)
                return false
            }
        }
    }
    throw unsupported_reason(pattern.span, CheckReason.UnsupportedPattern)
}
