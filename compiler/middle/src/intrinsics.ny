import alloc.vec.{ List, with_capacity }
import nylon_foundation.{ Span }
import nylon_frontend.{ Binding, BodyFacts, CheckedModule, MutArgument, SourceFile }
import nylon_ir.{ Arithmetic, Bitwise, Comparison, ExtOp, FunctionId, Instruction, Operation, Shift, Terminator }
import nylon_syntax.{ NodeId, NodeKind, Parsed }
import nylon_types.{ CopyPayload, DataType, EffectPayload, EnumId, FieldType, Pointee, PointerAccess, ProductId, Scalar, ScalarArray, SliceBacking, SliceElement, TypeId }
import nylon_frontend as frontend
import super.{ Builder, LocalEvent, LoweringError, Value, Work, address_value, child, emit_zero_value, owns_value, parameter_value, spill_store_value, store_builtin_scalar, unwrap_byte_list_chain, value_type, binary, operator }
import super.places.{ cell_like, cell_payload_place, list_element_pointer, lower_read_slice_element, storage_place }
import super.coercions.{ coerce_call_arg, coerce_value_to }
import super.patterns.{ field_data_type, split_owned_product }
import super.values.lower_value_eq

pub parent fn lower_pointer_method<region r>(mut builder: Builder<region r>, read parsed: Parsed,
    read expressions: BodyFacts, id: NodeId): Unit throws LoweringError {
    let span = parsed.nodes[id.index as usize].span
    let present(fact) = expressions.expression(id) else { throw LoweringError.Inconsistent(span) }
    match fact.binding {
        present(Binding.AtomicLoad(_)) => {
            let order = try builder.pop_value(span)
            let address = try builder.pop_value(span)
            let present(pointer) = fact.pointer else { throw LoweringError.Inconsistent(span) }
            builder.emit_value(Operation.AtomicLoad(address.slot, order.slot), builder.types.thin_pointer(pointer), span)
        },
        present(Binding.AtomicCompareExchange(_)) => {
            let failure_order = try builder.pop_value(span)
            let success_order = try builder.pop_value(span)
            let desired = try builder.pop_value(span)
            let expected = try builder.pop_value(span)
            let address = try builder.pop_value(span)
            let present(outcome) = fact.outcome else { throw LoweringError.Inconsistent(span) }
            let out_ty = builder.types.outcome_data(outcome)
            builder.emit_value(Operation.AtomicCompareExchange(address.slot, expected.slot, desired.slot, success_order.slot, failure_order.slot),
                out_ty, span)
        },
        present(Binding.PointerAdd) => {
            let offset = try builder.pop_value(span)
            let base = try builder.pop_value(span)
            let present(pointer) = fact.pointer else { throw LoweringError.Inconsistent(span) }
            if let present(scalar) = pointer.scalar() {
                builder.emit_value(Operation.PointerAdd(scalar, base.slot, offset.slot), builder.types.thin_pointer(pointer), span)
            } else {
                let elem_ty = builder.types.pointee_value_type(pointer.pointee)
                builder.emit_value(Operation.Ext(ExtOp.make(4u8, elem_ty, base.slot, offset.slot)), builder.types.thin_pointer(pointer), span)
            }
        },
        present(Binding.PointerCast) => {
            let operand = try builder.pop_value(span)
            let present(pointer) = fact.pointer else { throw LoweringError.Inconsistent(span) }
            if builder.types.erased_of(operand.value_type).is_present() {
                builder.emit_value(Operation.ErasedData(operand.slot, pointer), builder.types.thin_pointer(pointer), span)
            } else if let present(scalar) = pointer.scalar() {
                builder.emit_value(Operation.PointerCast(scalar, operand.slot), builder.types.thin_pointer(pointer), span)
            } else {
                builder.emit_value(Operation.Ext(ExtOp.make(3u8, builder.types.thin_pointer(pointer), operand.slot)), builder.types.thin_pointer(pointer), span)
            }
        },
        present(Binding.PointerReadUnaligned) => {
            let operand = try builder.pop_value(span)
            let present(scalar) = fact.scalar else { throw LoweringError.Inconsistent(span) }
            builder.emit(Operation.PointerReadUnaligned(scalar, operand.slot), scalar, span)
        },
        _ => { throw LoweringError.Inconsistent(span) }
    }
}

pub parent fn schedule_ptr_intrinsic<region r>(mut builder: Builder<region r>, read parsed: Parsed, id: NodeId, binding: Binding?, span: Span): bool {
    let present(b_val) = binding else { return false }
    match b_val {
        Binding.HashWrite(_, val_node, _) => {
            builder.work.push(Work.PtrIntrinsic(id))
            builder.work.push(Work.Evaluate(val_node))
            return true
        },
        Binding.MapIndex(_, a, b) => {
            builder.work.push(Work.PtrIntrinsic(id))
            let an = parsed.nodes[a.index as usize]
            builder.work.push(Work.Evaluate(b))
            if !(an.kind.is(NodeKind.Name) || an.kind.is(NodeKind.Field) || an.kind.is(NodeKind.Index)) {
                builder.work.push(Work.Evaluate(a))
            }
            return true
        },
        Binding.OptionalFieldCell(_, _, _) => {
            builder.work.push(Work.PtrIntrinsic(id))
            return true
        },
        Binding.ScalarMethod(_, recv, arg0, arg1) => {
            builder.work.push(Work.PtrIntrinsic(id))
            if arg1.index != 0u32 { builder.work.push(Work.Evaluate(arg1)) }
            if arg0.index != 0u32 { builder.work.push(Work.Evaluate(arg0)) }
            builder.work.push(Work.Evaluate(recv))
            return true
        },
        Binding.ScalarMulAdd(recv, factor, addend, carry) => {
            builder.work.push(Work.PtrIntrinsic(id))
            builder.work.push(Work.Evaluate(carry))
            builder.work.push(Work.Evaluate(addend))
            builder.work.push(Work.Evaluate(factor))
            builder.work.push(Work.Evaluate(recv))
            return true
        },
        Binding.AsciiCase(_, _) => {
            builder.work.push(Work.PtrIntrinsic(id))
            return true
        },
        Binding.TextSplit(kind, recv, arg) => {
            builder.work.push(Work.PtrIntrinsic(id))
            if kind == 0u8 || kind == 3u8 { builder.work.push(Work.Evaluate(arg)) }
            builder.work.push(Work.Evaluate(recv))
            return true
        },
        Binding.TextIterNext(recv) => {
            builder.work.push(Work.PtrIntrinsic(id))
            var target_r = recv
            while parsed.nodes[target_r.index as usize].kind.is(NodeKind.Group) {
                target_r = child(parsed, parsed.nodes[target_r.index as usize], 0usize)
            }
            let rn = parsed.nodes[target_r.index as usize]
            if !(rn.kind.is(NodeKind.Name) || rn.kind.is(NodeKind.Field) || rn.kind.is(NodeKind.Index)) {
                builder.work.push(Work.Evaluate(recv))
            }
            return true
        },
        Binding.SizeOfVal(_, operand) => {
            builder.work.push(Work.PtrIntrinsic(id))
            builder.work.push(Work.Evaluate(operand))
            return true
        },
        _ => {}
    }
    let Binding.Ext(k, flags, a, b, c) = b_val else { return false }
    if k == 20u8 {
        builder.work.push(Work.PtrIntrinsic(id))
        if flags == 1u8 || flags == 2u8 { builder.work.push(Work.Evaluate(a)) }
        return true
    }
    if k == 21u8 {
        builder.emit(Operation.Boolean(flags != 0u8), Scalar.Bool, span)
        return true
    }
    if k == 25u8 || k == 27u8 || k == 28u8 || k == 39u8 {
        builder.work.push(Work.PtrIntrinsic(id))
        return true
    }
    if k == 15u8 && (flags == 7u8 || flags == 8u8 || flags == 9u8 || flags == 10u8) {
        builder.work.push(Work.PtrIntrinsic(id))
        // The stored value is evaluated before the receiver, so a use of the cell inside the
        // value (`c.set(c.get() + 2)`) completes before the receiver is read.
        builder.work.push(Work.Evaluate(a))
        if flags == 8u8 || flags == 9u8 || flags == 10u8 { builder.work.push(Work.Evaluate(b)) }
        return true
    }
    if k == 15u8 && flags == 6u8 {
        builder.work.push(Work.PtrIntrinsic(id))
        var target_a = a
        while parsed.nodes[target_a.index as usize].kind.is(NodeKind.Group) {
            target_a = child(parsed, parsed.nodes[target_a.index as usize], 0usize)
        }
        let an = parsed.nodes[target_a.index as usize]
        if an.kind.is(NodeKind.Name) || an.kind.is(NodeKind.Field) || an.kind.is(NodeKind.Index) {
            return true
        }
        if an.kind.is(NodeKind.Unary) {
            builder.work.push(Work.Evaluate(child(parsed, an, 0usize)))
            return true
        }
        builder.work.push(Work.Evaluate(a))
        return true
    }
    if k == 54u8 {
        builder.work.push(Work.PtrIntrinsic(id))
        builder.work.push(Work.Evaluate(a))
        return true
    }
    if k == 55u8 {
        builder.work.push(Work.PtrIntrinsic(id))
        if flags == 0u8 || flags == 16u8 {
            builder.work.push(Work.Evaluate(b))
        } else if flags == 17u8 {
            // `as_ptr()` reads only the atomic's address.
        } else if (flags >= 1u8 && flags <= 4u8) || flags >= 10u8 {
            builder.work.push(Work.Evaluate(c))
            builder.work.push(Work.Evaluate(b))
        } else if flags == 5u8 {
            let item = parsed.nodes[id.index as usize]
            let arguments = parsed.nodes[child(parsed, item, 1usize).index as usize]
            var position = arguments.children.end
            while position > arguments.children.begin {
                position -= 1u32
                builder.work.push(Work.Evaluate(parsed.children[position as usize]))
            }
        }
        var target_a = a
        while parsed.nodes[target_a.index as usize].kind.is(NodeKind.Group) {
            target_a = child(parsed, parsed.nodes[target_a.index as usize], 0usize)
        }
        let ak = parsed.nodes[target_a.index as usize].kind
        if !(ak.is(NodeKind.Name) || ak.is(NodeKind.Field) || ak.is(NodeKind.Index) || ak.is(NodeKind.Unary)) {
            builder.work.push(Work.Evaluate(a))
        }
        return true
    }
    builder.work.push(Work.PtrIntrinsic(id))
    if k == 18u8 && flags == 1u8 {
        var target_a = a
        while parsed.nodes[target_a.index as usize].kind.is(NodeKind.Group) {
            target_a = child(parsed, parsed.nodes[target_a.index as usize], 0usize)
        }
        let an = parsed.nodes[target_a.index as usize]
        if an.kind.is(NodeKind.Unary) {
            let inner = child(parsed, an, 0usize)
            let in_n = parsed.nodes[inner.index as usize]
            if in_n.kind.is(NodeKind.Name) || in_n.kind.is(NodeKind.Field) { return true }
        }
        if an.kind.is(NodeKind.Name) { return true }
        if an.kind.is(NodeKind.Field) {
            var base_id = child(parsed, an, 0usize)
            while parsed.nodes[base_id.index as usize].kind.is(NodeKind.Group) {
                base_id = child(parsed, parsed.nodes[base_id.index as usize], 0usize)
            }
            let bn = parsed.nodes[base_id.index as usize]
            if bn.kind.is(NodeKind.Unary) {
                builder.work.push(Work.Evaluate(child(parsed, bn, 0usize)))
                return true
            }
            return true
        }
    }
    if k == 30u8 && flags == 1u8 {
        builder.work.push(Work.Evaluate(b))
        return true
    }
    if k == 31u8 {
        var base_a = a
        while parsed.nodes[base_a.index as usize].kind.is(NodeKind.Group) {
            base_a = child(parsed, parsed.nodes[base_a.index as usize], 0usize)
        }
        let an = parsed.nodes[base_a.index as usize]
        builder.work.push(Work.Evaluate(b))
        if !(an.kind.is(NodeKind.Name) || an.kind.is(NodeKind.Field) || an.kind.is(NodeKind.Index)) {
            builder.work.push(Work.Evaluate(a))
        }
        return true
    }
    if k == 35u8 {
        let an = parsed.nodes[a.index as usize]
        builder.work.push(Work.Evaluate(b))
        if !(an.kind.is(NodeKind.Name) || an.kind.is(NodeKind.Field) || an.kind.is(NodeKind.Index)) {
            builder.work.push(Work.Evaluate(a))
        }
        return true
    }
    if k == 36u8 {
        builder.work.push(Work.Evaluate(a))
        return true
    }
    if k == 7u8 || k == 43u8 || (k == 44u8 && c.index != 0u32) {
        builder.work.push(Work.Evaluate(c))
        builder.work.push(Work.Evaluate(b))
        builder.work.push(Work.Evaluate(a))
    } else if k == 33u8 && flags == 2u8 {
        builder.work.push(Work.Evaluate(b))
    } else if k == 4u8 || k == 56u8 || k == 6u8 || k == 8u8 || (k >= 9u8 && k <= 14u8) || k == 16u8 || k == 23u8 || k == 24u8 || k == 30u8 || k == 33u8 || k == 34u8 || k == 37u8 || k == 38u8 || k == 40u8 || (k == 44u8 && b.index != 0u32) {
        builder.work.push(Work.Evaluate(b))
        builder.work.push(Work.Evaluate(a))
    } else {
        builder.work.push(Work.Evaluate(a))
    }
    true
}

fn scalar_byte_size(sc: Scalar): usize {
    match sc {
        Scalar.Bool | Scalar.U8 | Scalar.I8 => 1usize,
        Scalar.U16 | Scalar.I16 => 2usize,
        Scalar.U32 | Scalar.I32 | Scalar.Char | Scalar.F32 => 4usize,
        Scalar.U64 | Scalar.I64 | Scalar.Usize | Scalar.Isize | Scalar.F64 => 8usize,
        Scalar.U128 | Scalar.I128 => 16usize,
        _ => 0usize
    }
}

fn scalar_min_bits(sc: Scalar): u128 {
    if sc.is_signed() { 1u128 << (sc.integer_width() - 1u32) } else { 0u128 }
}

fn scalar_max_bits(sc: Scalar): u128 {
    sc.integer_mask() >> (sc.is_signed() as u32)
}

fn unsigned_counterpart(sc: Scalar): Scalar {
    match sc {
        Scalar.I8 => Scalar.U8,
        Scalar.I16 => Scalar.U16,
        Scalar.I32 => Scalar.U32,
        Scalar.I64 => Scalar.U64,
        Scalar.Isize => Scalar.Usize,
        Scalar.I128 => Scalar.U128,
        _ => sc
    }
}

fn signed_counterpart(sc: Scalar): Scalar {
    match sc {
        Scalar.U8 => Scalar.I8,
        Scalar.U16 => Scalar.I16,
        Scalar.U32 => Scalar.I32,
        Scalar.U64 => Scalar.I64,
        Scalar.Usize => Scalar.Isize,
        Scalar.U128 => Scalar.I128,
        _ => sc
    }
}

// UTF-8 encodes a char without branching, so callers' values stay live in the current block.
// Length L = 1 + (cp >= 0x80) + (cp >= 0x800) + (cp >= 0x10000); byte k > 0 is
// 0x80 | ((cp >> 6 * (L - 1 - k)) & 0x3f), and byte 0 adds the (0xff00 >> L) lead bits.
fn encode_char_utf8_bytes<region r>(mut builder: Builder<region r>, ch: Value, at: Span): Value throws LoweringError {
    builder.emit(Operation.Cast(Scalar.Char, Scalar.U32, ch.slot), Scalar.U32, at)
    let cp = try builder.pop_value(at)
    let n2 = try utf8_at_least(mut builder, cp, 0x80u128, at)
    let n3 = try utf8_at_least(mut builder, cp, 0x800u128, at)
    let n4 = try utf8_at_least(mut builder, cp, 0x10000u128, at)
    let n34 = try utf8_binary(mut builder, Arithmetic.Add, n3, n4, at)
    let rest = try utf8_binary(mut builder, Arithmetic.Add, n2, n34, at)
    let one = try utf8_constant(mut builder, 1u128, at)
    let length = try utf8_binary(mut builder, Arithmetic.Add, rest, one, at)
    let lead_bits = try utf8_constant(mut builder, 0xff00u128, at)
    builder.emit(Operation.Shift(Shift.Right, Scalar.U32, Scalar.U32, lead_bits.slot, length.slot), Scalar.U32, at)
    let lead_wide = try builder.pop_value(at)
    let low_byte = try utf8_constant(mut builder, 0xffu128, at)
    builder.emit(Operation.Bitwise(Bitwise.And, Scalar.U32, lead_wide.slot, low_byte.slot), Scalar.U32, at)
    let lead_masked = try builder.pop_value(at)
    let lead = try utf8_binary(mut builder, Arithmetic.Multiply, lead_masked, n2, at)
    let first = try utf8_byte(mut builder, cp, rest, lead, false, at)
    let second = try utf8_byte(mut builder, cp, n34, lead, true, at)
    let third = try utf8_byte(mut builder, cp, n4, lead, true, at)
    let zero = try utf8_constant(mut builder, 0u128, at)
    let fourth = try utf8_byte(mut builder, cp, zero, lead, true, at)
    let arr_ty = ScalarArray(Scalar.U8, 4usize)
    let arr_dt = builder.types.array_data(arr_ty)
    builder.emit_value(Operation.ConstructArray(arr_ty, alloc.vec.from_array([first.slot, second.slot, third.slot, fourth.slot])), arr_dt, at)
    let array = try builder.pop_value(at)
    builder.emit(Operation.Cast(Scalar.U32, Scalar.Usize, length.slot), Scalar.Usize, at)
    let count = try builder.pop_value(at)
    builder.emit(Operation.Integer(Scalar.Usize, 0u128), Scalar.Usize, at)
    let origin = try builder.pop_value(at)
    let anon_bytes = builder.types.tracked_slice(SliceElement.Byte, SliceBacking.Anonymous)
    builder.emit_value(Operation.SliceRange(array.slot, origin.slot, present(count.slot), false, DataType.from_scalar(Scalar.U8)), anon_bytes, at)
    try builder.pop_value(at)
}

fn utf8_constant<region r>(mut builder: Builder<region r>, value: u128, at: Span): Value throws LoweringError {
    builder.emit(Operation.Integer(Scalar.U32, value), Scalar.U32, at)
    try builder.pop_value(at)
}

fn utf8_binary<region r>(mut builder: Builder<region r>, op: Arithmetic, left: Value, right: Value, at: Span): Value throws LoweringError {
    builder.emit(Operation.Arithmetic(op, Scalar.U32, left.slot, right.slot), Scalar.U32, at)
    try builder.pop_value(at)
}

// 1 when cp >= bound, else 0.
fn utf8_at_least<region r>(mut builder: Builder<region r>, cp: Value, bound: u128, at: Span): Value throws LoweringError {
    let limit = try utf8_constant(mut builder, bound, at)
    builder.emit(Operation.Compare(Comparison.GreaterEqual, Scalar.U32, cp.slot, limit.slot), Scalar.Bool, at)
    let flag = try builder.pop_value(at)
    builder.emit(Operation.Cast(Scalar.Bool, Scalar.U32, flag.slot), Scalar.U32, at)
    try builder.pop_value(at)
}

// One encoded byte: cp >> (6 * groups), masked to six bits and tagged 0x80 when
// continuation, or combined with the lead bits when first.
fn utf8_byte<region r>(mut builder: Builder<region r>, cp: Value, groups: Value, lead: Value, continuation: bool, at: Span): Value throws LoweringError {
    let six = try utf8_constant(mut builder, 6u128, at)
    let amount = try utf8_binary(mut builder, Arithmetic.Multiply, groups, six, at)
    builder.emit(Operation.Shift(Shift.Right, Scalar.U32, Scalar.U32, cp.slot, amount.slot), Scalar.U32, at)
    let shifted = try builder.pop_value(at)
    let combined = if continuation {
        let mask = try utf8_constant(mut builder, 0x3fu128, at)
        builder.emit(Operation.Bitwise(Bitwise.And, Scalar.U32, shifted.slot, mask.slot), Scalar.U32, at)
        let low = try builder.pop_value(at)
        let tag = try utf8_constant(mut builder, 0x80u128, at)
        builder.emit(Operation.Bitwise(Bitwise.Or, Scalar.U32, low.slot, tag.slot), Scalar.U32, at)
        try builder.pop_value(at)
    } else {
        builder.emit(Operation.Bitwise(Bitwise.Or, Scalar.U32, shifted.slot, lead.slot), Scalar.U32, at)
        try builder.pop_value(at)
    }
    builder.emit(Operation.Cast(Scalar.U32, Scalar.U8, combined.slot), Scalar.U8, at)
    try builder.pop_value(at)
}

fn lower_byte_view_op<region r>(mut builder: Builder<region r>, haystack: Value, needle_in: Value, flags: u8, fact_res: DataType?, at: Span): Unit throws LoweringError {
    let anon_bytes = builder.types.tracked_slice(SliceElement.Byte, SliceBacking.Anonymous)
    let hay = if builder.types.is_text_data(haystack.value_type) {
        builder.emit_value(Operation.TextBytes(haystack.slot), anon_bytes, at)
        try builder.pop_value(at)
    } else { haystack }
    let needle = if needle_in.value_type.is_scalar(Scalar.Char) {
        try encode_char_utf8_bytes(mut builder, needle_in, at)
    } else { needle_in }
    if flags == 2u8 || flags == 3u8 || flags == 5u8 {
        if needle.value_type.is_scalar(Scalar.U8) {
            builder.emit(Operation.SliceLength(hay.slot), Scalar.Usize, at)
            let hlen = try builder.pop_value(at)
            let res_ty = if flags == 2u8 { DataType.from_scalar(Scalar.Bool) } else { builder.types.optional_data(CopyPayload.Scalar(Scalar.Usize)) }
            let base_vals = builder.values.len()
            let done = builder.continuation(present(res_ty), at)
            if flags == 5u8 {
                builder.values.push(hlen)
                builder.values.push(hay)
                builder.values.push(needle)
                let header = builder.continuation(none, at)
                let enter_e = builder.edge(header)
                builder.close(Terminator.Jump(take enter_e))
                builder.enter(header)
                let cur_i = builder.values[base_vals]
                builder.emit(Operation.Integer(Scalar.Usize, 0u128), Scalar.Usize, at)
                let zero = try builder.pop_value(at)
                builder.emit(Operation.Compare(Comparison.Greater, Scalar.Usize, cur_i.slot, zero.slot), Scalar.Bool, at)
                let has_more = try builder.pop_value(at)
                let step_blk = builder.continuation(none, at)
                let go_step = builder.edge(step_blk)
                builder.values.truncate(base_vals)
                let miss_blk = builder.continuation(none, at)
                let go_miss = builder.edge(miss_blk)
                builder.close(Terminator.Branch(has_more.slot, take go_step, take go_miss))
                builder.enter(step_blk)
                let s_i = builder.values[base_vals]
                let s_hay = builder.values[base_vals + 1usize]
                let s_ndl = builder.values[base_vals + 2usize]
                builder.emit(Operation.Integer(Scalar.Usize, 1u128), Scalar.Usize, at)
                let one = try builder.pop_value(at)
                builder.emit(Operation.Arithmetic(Arithmetic.Subtract, Scalar.Usize, s_i.slot, one.slot), Scalar.Usize, at)
                let prev_i = try builder.pop_value(at)
                builder.emit_value(Operation.SliceIndex(s_hay.slot, prev_i.slot, Scalar.Usize, DataType.from_scalar(Scalar.U8), false), DataType.from_scalar(Scalar.U8), at)
                let hb = try builder.pop_value(at)
                builder.emit(Operation.Compare(Comparison.Equal, Scalar.U8, hb.slot, s_ndl.slot), Scalar.Bool, at)
                let matched = try builder.pop_value(at)
                builder.values.truncate(base_vals)
                let prev_i2 = prev_i
                builder.values.push(prev_i)
                let hb2 = builder.continuation(none, at)
                let e_hit = builder.edge(hb2)
                builder.values.truncate(base_vals)
                builder.values.push(prev_i2)
                builder.values.push(s_hay)
                builder.values.push(s_ndl)
                let go_next = builder.edge(header)
                builder.close(Terminator.Branch(matched.slot, take e_hit, take go_next))
                builder.enter(hb2)
                let found_i = builder.values[base_vals]
                builder.values.truncate(base_vals)
                builder.emit_value(Operation.ConstructOptional(CopyPayload.Scalar(Scalar.Usize), present(found_i.slot)), res_ty, at)
                let j_hit = builder.edge(done)
                builder.close(Terminator.Jump(take j_hit))
                builder.enter(miss_blk)
                builder.emit_value(Operation.ConstructOptional(CopyPayload.Scalar(Scalar.Usize), none), res_ty, at)
                let j_miss = builder.edge(done)
                builder.close(Terminator.Jump(take j_miss))
                builder.enter(done)
                return
            }
            builder.emit(Operation.Integer(Scalar.Usize, 0u128), Scalar.Usize, at)
            let zero = try builder.pop_value(at)
            builder.values.push(zero)
            builder.values.push(hlen)
            builder.values.push(hay)
            builder.values.push(needle)
            let header = builder.continuation(none, at)
            let enter_e = builder.edge(header)
            builder.close(Terminator.Jump(take enter_e))
            builder.enter(header)
            let cur_i = builder.values[base_vals]
            let cur_len = builder.values[base_vals + 1usize]
            builder.emit(Operation.Compare(Comparison.Less, Scalar.Usize, cur_i.slot, cur_len.slot), Scalar.Bool, at)
            let in_bounds = try builder.pop_value(at)
            let step_blk = builder.continuation(none, at)
            let go_step = builder.edge(step_blk)
            builder.values.truncate(base_vals)
            let miss_blk = builder.continuation(none, at)
            let go_miss = builder.edge(miss_blk)
            builder.close(Terminator.Branch(in_bounds.slot, take go_step, take go_miss))
            builder.enter(step_blk)
            let s_i = builder.values[base_vals]
            let s_len = builder.values[base_vals + 1usize]
            let s_hay = builder.values[base_vals + 2usize]
            let s_ndl = builder.values[base_vals + 3usize]
            builder.emit_value(Operation.SliceIndex(s_hay.slot, s_i.slot, Scalar.Usize, DataType.from_scalar(Scalar.U8), false), DataType.from_scalar(Scalar.U8), at)
            let hb = try builder.pop_value(at)
            builder.emit(Operation.Compare(Comparison.Equal, Scalar.U8, hb.slot, s_ndl.slot), Scalar.Bool, at)
            let matched = try builder.pop_value(at)
            builder.emit(Operation.Integer(Scalar.Usize, 1u128), Scalar.Usize, at)
            let one = try builder.pop_value(at)
            builder.emit(Operation.Arithmetic(Arithmetic.Add, Scalar.Usize, s_i.slot, one.slot), Scalar.Usize, at)
            let next_i = try builder.pop_value(at)
            builder.values.truncate(base_vals)
            if flags == 2u8 {
                let hit_blk = builder.continuation(none, at)
                let go_hit = builder.edge(hit_blk)
                builder.values.push(next_i)
                builder.values.push(s_len)
                builder.values.push(s_hay)
                builder.values.push(s_ndl)
                let go_next = builder.edge(header)
                builder.close(Terminator.Branch(matched.slot, take go_hit, take go_next))
                builder.enter(hit_blk)
                builder.emit(Operation.Boolean(true), Scalar.Bool, at)
                let e_h = builder.edge(done)
                builder.close(Terminator.Jump(take e_h))
                builder.enter(miss_blk)
                builder.emit(Operation.Boolean(false), Scalar.Bool, at)
                let e_m = builder.edge(done)
                builder.close(Terminator.Jump(take e_m))
                builder.enter(done)
            } else {
                builder.values.push(s_i)
                let hb2 = builder.continuation(none, at)
                let e_hit = builder.edge(hb2)
                builder.values.truncate(base_vals)
                builder.values.push(next_i)
                builder.values.push(s_len)
                builder.values.push(s_hay)
                builder.values.push(s_ndl)
                let go_next = builder.edge(header)
                builder.close(Terminator.Branch(matched.slot, take e_hit, take go_next))
                builder.enter(hb2)
                let found_i = builder.values[base_vals]
                builder.values.truncate(base_vals)
                builder.emit_value(Operation.ConstructOptional(CopyPayload.Scalar(Scalar.Usize), present(found_i.slot)), res_ty, at)
                let j_hit = builder.edge(done)
                builder.close(Terminator.Jump(take j_hit))
                builder.enter(miss_blk)
                builder.emit_value(Operation.ConstructOptional(CopyPayload.Scalar(Scalar.Usize), none), res_ty, at)
                let j_miss = builder.edge(done)
                builder.close(Terminator.Jump(take j_miss))
                builder.enter(done)
            }
            return
        }
        let ndl = if builder.types.is_text_data(needle.value_type) {
            builder.emit_value(Operation.TextBytes(needle.slot), anon_bytes, at)
            try builder.pop_value(at)
        } else { needle }
        builder.emit(Operation.SliceLength(hay.slot), Scalar.Usize, at)
        let hlen = try builder.pop_value(at)
        builder.emit(Operation.SliceLength(ndl.slot), Scalar.Usize, at)
        let nlen = try builder.pop_value(at)
        let res_ty = if flags == 2u8 { DataType.from_scalar(Scalar.Bool) } else { builder.types.optional_data(CopyPayload.Scalar(Scalar.Usize)) }
        let base_vals = builder.values.len()
        let done = builder.continuation(present(res_ty), at)
        let miss_blk = builder.continuation(none, at)
        builder.emit(Operation.Compare(Comparison.Less, Scalar.Usize, hlen.slot, nlen.slot), Scalar.Bool, at)
        let too_short = try builder.pop_value(at)
        builder.values.push(hlen)
        builder.values.push(nlen)
        builder.values.push(hay)
        builder.values.push(ndl)
        let check_blk = builder.continuation(none, at)
        let go_check = builder.edge(check_blk)
        builder.values.truncate(base_vals)
        let go_short = builder.edge(miss_blk)
        builder.close(Terminator.Branch(too_short.slot, take go_short, take go_check))
        builder.enter(check_blk)
        let chk_hlen = builder.values[base_vals]
        let chk_nlen = builder.values[base_vals + 1usize]
        let chk_hay = builder.values[base_vals + 2usize]
        let chk_ndl = builder.values[base_vals + 3usize]
        builder.values.truncate(base_vals)
        builder.emit(Operation.Arithmetic(Arithmetic.Subtract, Scalar.Usize, chk_hlen.slot, chk_nlen.slot), Scalar.Usize, at)
        let max_pos = try builder.pop_value(at)
        if flags == 5u8 {
            let max_pos2 = max_pos
            builder.values.push(max_pos)
            builder.values.push(max_pos2)
        } else {
            builder.emit(Operation.Integer(Scalar.Usize, 0u128), Scalar.Usize, at)
            let zero = try builder.pop_value(at)
            builder.values.push(zero)
            builder.values.push(max_pos)
        }
        builder.values.push(chk_nlen)
        builder.values.push(chk_hay)
        builder.values.push(chk_ndl)
        let outer = builder.continuation(none, at)
        let go_outer = builder.edge(outer)
        builder.close(Terminator.Jump(take go_outer))
        builder.enter(outer)
        let o_pos = builder.values[base_vals]
        let o_max = builder.values[base_vals + 1usize]
        let o_nlen = builder.values[base_vals + 2usize]
        let o_hay = builder.values[base_vals + 3usize]
        let o_ndl = builder.values[base_vals + 4usize]
        builder.emit(Operation.Integer(Scalar.Usize, 0u128), Scalar.Usize, at)
        let j_zero = try builder.pop_value(at)
        let inner = if flags == 5u8 {
            builder.values.push(j_zero)
            let blk = builder.continuation(none, at)
            let go_inner = builder.edge(blk)
            builder.values.truncate(base_vals)
            builder.close(Terminator.Jump(take go_inner))
            blk
        } else {
            builder.emit(Operation.Compare(Comparison.LessEqual, Scalar.Usize, o_pos.slot, o_max.slot), Scalar.Bool, at)
            let outer_ok = try builder.pop_value(at)
            builder.values.push(j_zero)
            let blk = builder.continuation(none, at)
            let go_inner = builder.edge(blk)
            builder.values.truncate(base_vals)
            let go_end = builder.edge(miss_blk)
            builder.close(Terminator.Branch(outer_ok.slot, take go_inner, take go_end))
            blk
        }
        builder.enter(inner)
        let i_pos = builder.values[base_vals]
        let i_max = builder.values[base_vals + 1usize]
        let i_nlen = builder.values[base_vals + 2usize]
        let i_hay = builder.values[base_vals + 3usize]
        let i_ndl = builder.values[base_vals + 4usize]
        let i_j = builder.values[base_vals + 5usize]
        builder.emit(Operation.Compare(Comparison.Less, Scalar.Usize, i_j.slot, i_nlen.slot), Scalar.Bool, at)
        let inner_ok = try builder.pop_value(at)
        let cmp_blk = builder.continuation(none, at)
        let go_cmp = builder.edge(cmp_blk)
        builder.values.truncate(base_vals)
        if flags == 3u8 || flags == 5u8 { builder.values.push(i_pos) }
        let hit_blk = builder.continuation(none, at)
        let go_hit = builder.edge(hit_blk)
        builder.close(Terminator.Branch(inner_ok.slot, take go_cmp, take go_hit))
        builder.enter(cmp_blk)
        let c_pos = builder.values[base_vals]
        let c_max = builder.values[base_vals + 1usize]
        let c_nlen = builder.values[base_vals + 2usize]
        let c_hay = builder.values[base_vals + 3usize]
        let c_ndl = builder.values[base_vals + 4usize]
        let c_j = builder.values[base_vals + 5usize]
        builder.emit(Operation.Arithmetic(Arithmetic.Add, Scalar.Usize, c_pos.slot, c_j.slot), Scalar.Usize, at)
        let h_idx = try builder.pop_value(at)
        builder.emit_value(Operation.SliceIndex(c_hay.slot, h_idx.slot, Scalar.Usize, DataType.from_scalar(Scalar.U8), false), DataType.from_scalar(Scalar.U8), at)
        let hb = try builder.pop_value(at)
        builder.emit_value(Operation.SliceIndex(c_ndl.slot, c_j.slot, Scalar.Usize, DataType.from_scalar(Scalar.U8), false), DataType.from_scalar(Scalar.U8), at)
        let nb = try builder.pop_value(at)
        builder.emit(Operation.Compare(Comparison.Equal, Scalar.U8, hb.slot, nb.slot), Scalar.Bool, at)
        let b_eq = try builder.pop_value(at)
        builder.emit(Operation.Integer(Scalar.Usize, 1u128), Scalar.Usize, at)
        let one = try builder.pop_value(at)
        builder.emit(Operation.Arithmetic(Arithmetic.Add, Scalar.Usize, c_j.slot, one.slot), Scalar.Usize, at)
        let next_j = try builder.pop_value(at)
        builder.values.truncate(base_vals)
        let c_pos_slot = c_pos.slot
        let c_pos2 = c_pos
        let c_max2 = c_max
        let c_nlen2 = c_nlen
        let c_hay2 = c_hay
        let c_ndl2 = c_ndl
        builder.values.push(c_pos)
        builder.values.push(c_max)
        builder.values.push(c_nlen)
        builder.values.push(c_hay)
        builder.values.push(c_ndl)
        builder.values.push(next_j)
        let go_next_j = builder.edge(inner)
        builder.values.truncate(base_vals)
        if flags == 5u8 {
            builder.values.push(c_pos2)
            builder.values.push(c_max2)
            builder.values.push(c_nlen2)
            builder.values.push(c_hay2)
            builder.values.push(c_ndl2)
            let rev_step = builder.continuation(none, at)
            let go_rev_step = builder.edge(rev_step)
            builder.values.truncate(base_vals)
            builder.close(Terminator.Branch(b_eq.slot, take go_next_j, take go_rev_step))
            builder.enter(rev_step)
            let rs_pos = builder.values[base_vals]
            let rs_max = builder.values[base_vals + 1usize]
            let rs_nlen = builder.values[base_vals + 2usize]
            let rs_hay = builder.values[base_vals + 3usize]
            let rs_ndl = builder.values[base_vals + 4usize]
            builder.emit(Operation.Integer(Scalar.Usize, 0u128), Scalar.Usize, at)
            let z_r = try builder.pop_value(at)
            builder.emit(Operation.Compare(Comparison.Equal, Scalar.Usize, rs_pos.slot, z_r.slot), Scalar.Bool, at)
            let at_zero = try builder.pop_value(at)
            builder.values.truncate(base_vals)
            let go_miss_r = builder.edge(miss_blk)
            builder.values.push(rs_pos)
            builder.values.push(rs_max)
            builder.values.push(rs_nlen)
            builder.values.push(rs_hay)
            builder.values.push(rs_ndl)
            let rev_dec = builder.continuation(none, at)
            let go_rev_dec = builder.edge(rev_dec)
            builder.values.truncate(base_vals)
            builder.close(Terminator.Branch(at_zero.slot, take go_miss_r, take go_rev_dec))
            builder.enter(rev_dec)
            let rd_pos = builder.values[base_vals]
            let rd_max = builder.values[base_vals + 1usize]
            let rd_nlen = builder.values[base_vals + 2usize]
            let rd_hay = builder.values[base_vals + 3usize]
            let rd_ndl = builder.values[base_vals + 4usize]
            builder.emit(Operation.Integer(Scalar.Usize, 1u128), Scalar.Usize, at)
            let one_r = try builder.pop_value(at)
            builder.emit(Operation.Arithmetic(Arithmetic.Subtract, Scalar.Usize, rd_pos.slot, one_r.slot), Scalar.Usize, at)
            let prev_pos = try builder.pop_value(at)
            builder.values.truncate(base_vals)
            builder.values.push(prev_pos)
            builder.values.push(rd_max)
            builder.values.push(rd_nlen)
            builder.values.push(rd_hay)
            builder.values.push(rd_ndl)
            let go_prev = builder.edge(outer)
            builder.close(Terminator.Jump(take go_prev))
        } else {
            builder.emit(Operation.Arithmetic(Arithmetic.Add, Scalar.Usize, c_pos_slot, one.slot), Scalar.Usize, at)
            let next_pos = try builder.pop_value(at)
            builder.values.push(next_pos)
            builder.values.push(c_max2)
            builder.values.push(c_nlen2)
            builder.values.push(c_hay2)
            builder.values.push(c_ndl2)
            let go_next_pos = builder.edge(outer)
            builder.values.truncate(base_vals)
            builder.close(Terminator.Branch(b_eq.slot, take go_next_j, take go_next_pos))
        }
        builder.enter(hit_blk)
        if flags == 2u8 {
            builder.emit(Operation.Boolean(true), Scalar.Bool, at)
        } else {
            let found_pos = builder.values[base_vals]
            builder.values.truncate(base_vals)
            builder.emit_value(Operation.ConstructOptional(CopyPayload.Scalar(Scalar.Usize), present(found_pos.slot)), res_ty, at)
        }
        let j_hit = builder.edge(done)
        builder.close(Terminator.Jump(take j_hit))
        builder.enter(miss_blk)
        if flags == 2u8 {
            builder.emit(Operation.Boolean(false), Scalar.Bool, at)
        } else {
            builder.emit_value(Operation.ConstructOptional(CopyPayload.Scalar(Scalar.Usize), none), res_ty, at)
        }
        let j_miss = builder.edge(done)
        builder.close(Terminator.Jump(take j_miss))
        builder.enter(done)
        return
    }
    let pat = if builder.types.is_text_data(needle.value_type) {
        builder.emit_value(Operation.TextBytes(needle.slot), anon_bytes, at)
        try builder.pop_value(at)
    } else { needle }
    builder.emit(Operation.SliceLength(hay.slot), Scalar.Usize, at)
    let hlen = try builder.pop_value(at)
    builder.emit(Operation.SliceLength(pat.slot), Scalar.Usize, at)
    let plen = try builder.pop_value(at)
    let is_strip = flags == 4u8
    let is_text_recv = builder.types.is_text_data(haystack.value_type)
    let res_ty = if !is_strip {
        DataType.from_scalar(Scalar.Bool)
    } else if is_text_recv {
        builder.types.optional_data(CopyPayload.Text)
    } else if let present(fr) = fact_res {
        if builder.types.byte_slice_pointer_of(fr).is_present() || builder.types.optional_payload_of(fr).is_present() { fr }
        else if builder.types.is_static_bytes_data(fr) { fr }
        else if let present((SliceElement.Byte, SliceBacking.Anonymous)) = builder.types.tracked_slice_of(fr) { fr }
        else { builder.types.byte_slice_pointer(PointerAccess.Read) }
    } else {
        builder.types.byte_slice_pointer(PointerAccess.Read)
    }
    let base_vals = builder.values.len()
    let done = builder.continuation(present(res_ty), at)
    let mismatch = builder.continuation(none, at)
    builder.emit(Operation.Compare(Comparison.Less, Scalar.Usize, hlen.slot, plen.slot), Scalar.Bool, at)
    let too_short = try builder.pop_value(at)
    builder.values.push(hlen)
    builder.values.push(plen)
    builder.values.push(hay)
    builder.values.push(pat)
    let start_blk = builder.continuation(none, at)
    let go_start = builder.edge(start_blk)
    builder.values.truncate(base_vals)
    let no_len = builder.edge(mismatch)
    builder.close(Terminator.Branch(too_short.slot, take no_len, take go_start))
    builder.enter(start_blk)
    let st_hlen = builder.values[base_vals]
    let st_plen = builder.values[base_vals + 1usize]
    let st_hay = builder.values[base_vals + 2usize]
    let st_pat = builder.values[base_vals + 3usize]
    builder.values.truncate(base_vals)
    let offset = if flags == 1u8 {
        builder.emit(Operation.Arithmetic(Arithmetic.Subtract, Scalar.Usize, st_hlen.slot, st_plen.slot), Scalar.Usize, at)
        try builder.pop_value(at)
    } else {
        builder.emit(Operation.Integer(Scalar.Usize, 0u128), Scalar.Usize, at)
        try builder.pop_value(at)
    }
    builder.emit(Operation.Integer(Scalar.Usize, 0u128), Scalar.Usize, at)
    let zero = try builder.pop_value(at)
    builder.values.push(zero)
    builder.values.push(st_plen)
    builder.values.push(offset)
    builder.values.push(st_hay)
    builder.values.push(st_pat)
    let header = builder.continuation(none, at)
    let go_loop = builder.edge(header)
    builder.close(Terminator.Jump(take go_loop))
    builder.enter(header)
    let cur_i = builder.values[base_vals]
    let cur_plen = builder.values[base_vals + 1usize]
    let cur_off = builder.values[base_vals + 2usize]
    let cur_hay = builder.values[base_vals + 3usize]
    builder.emit(Operation.Compare(Comparison.Less, Scalar.Usize, cur_i.slot, cur_plen.slot), Scalar.Bool, at)
    let in_bounds = try builder.pop_value(at)
    let step_blk = builder.continuation(none, at)
    let go_step = builder.edge(step_blk)
    builder.values.truncate(base_vals)
    if is_strip {
        builder.values.push(cur_hay)
        builder.values.push(cur_plen)
    }
    let ok_blk = builder.continuation(none, at)
    let go_ok = builder.edge(ok_blk)
    builder.close(Terminator.Branch(in_bounds.slot, take go_step, take go_ok))
    builder.enter(step_blk)
    let s_i = builder.values[base_vals]
    let s_plen = builder.values[base_vals + 1usize]
    let s_off = builder.values[base_vals + 2usize]
    let s_hay = builder.values[base_vals + 3usize]
    let s_pat = builder.values[base_vals + 4usize]
    builder.emit(Operation.Arithmetic(Arithmetic.Add, Scalar.Usize, s_off.slot, s_i.slot), Scalar.Usize, at)
    let h_idx = try builder.pop_value(at)
    builder.emit_value(Operation.SliceIndex(s_hay.slot, h_idx.slot, Scalar.Usize, DataType.from_scalar(Scalar.U8), false), DataType.from_scalar(Scalar.U8), at)
    let hb = try builder.pop_value(at)
    builder.emit_value(Operation.SliceIndex(s_pat.slot, s_i.slot, Scalar.Usize, DataType.from_scalar(Scalar.U8), false), DataType.from_scalar(Scalar.U8), at)
    let pb = try builder.pop_value(at)
    builder.emit(Operation.Compare(Comparison.Equal, Scalar.U8, hb.slot, pb.slot), Scalar.Bool, at)
    let b_eq = try builder.pop_value(at)
    builder.emit(Operation.Integer(Scalar.Usize, 1u128), Scalar.Usize, at)
    let one = try builder.pop_value(at)
    builder.emit(Operation.Arithmetic(Arithmetic.Add, Scalar.Usize, s_i.slot, one.slot), Scalar.Usize, at)
    let next_i = try builder.pop_value(at)
    builder.values.truncate(base_vals)
    let go_bad = builder.edge(mismatch)
    builder.values.push(next_i)
    builder.values.push(s_plen)
    builder.values.push(s_off)
    builder.values.push(s_hay)
    builder.values.push(s_pat)
    let go_next = builder.edge(header)
    builder.close(Terminator.Branch(b_eq.slot, take go_next, take go_bad))
    builder.enter(mismatch)
    if is_strip {
        if let present(acc) = builder.types.byte_slice_pointer_of(res_ty) {
            let ptr_ty = nylon_types.ThinPointer(acc, Pointee.Scalar(Scalar.U8))
            builder.emit_value(Operation.NullPointer(ptr_ty), builder.types.thin_pointer(ptr_ty), at)
            let np = try builder.pop_value(at)
            builder.emit(Operation.Integer(Scalar.Usize, 0u128), Scalar.Usize, at)
            let z = try builder.pop_value(at)
            builder.emit_value(Operation.Ext(ExtOp.make(8u8, res_ty, np.slot, z.slot, 0usize, 1u8)), res_ty, at)
        } else if let present(cp) = builder.types.optional_payload_of(res_ty) {
            builder.emit_value(Operation.ConstructOptional(cp, none), res_ty, at)
        } else if builder.types.is_static_bytes_data(res_ty) {
            let static_bytes = builder.types.tracked_slice(SliceElement.Byte, SliceBacking.Static)
            builder.emit_value(Operation.StaticView(List<u8>(), false), static_bytes, at)
        } else {
            let static_bytes = builder.types.tracked_slice(SliceElement.Byte, SliceBacking.Static)
            builder.emit_value(Operation.StaticView(List<u8>(), false), static_bytes, at)
            let sv = try builder.pop_value(at)
            builder.emit_value(Operation.Ext(ExtOp.make(3u8, res_ty, sv.slot)), res_ty, at)
        }
    } else {
        builder.emit(Operation.Boolean(false), Scalar.Bool, at)
    }
    let e1 = builder.edge(done)
    builder.close(Terminator.Jump(take e1))
    builder.enter(ok_blk)
    if is_strip {
        let ok_hay = builder.values[base_vals]
        let ok_plen = builder.values[base_vals + 1usize]
        builder.values.truncate(base_vals)
        builder.emit_value(Operation.SliceRange(ok_hay.slot, ok_plen.slot, none, false, DataType.from_scalar(Scalar.U8)), anon_bytes, at)
        let tail_slice = try builder.pop_value(at)
        if let present(acc) = builder.types.byte_slice_pointer_of(res_ty) {
            builder.emit_value(Operation.ByteSliceToRaw(acc, tail_slice.slot), res_ty, at)
        } else if let present(cp) = builder.types.optional_payload_of(res_ty) {
            let pay_ty = builder.types.copy_value_type(cp)
            builder.emit_value(Operation.Ext(ExtOp.make(3u8, pay_ty, tail_slice.slot)), pay_ty, at)
            let pay_val = try builder.pop_value(at)
            builder.emit_value(Operation.ConstructOptional(cp, present(pay_val.slot)), res_ty, at)
        } else if res_ty.is(anon_bytes) {
            builder.values.push(tail_slice)
        } else {
            builder.emit_value(Operation.Ext(ExtOp.make(3u8, res_ty, tail_slice.slot)), res_ty, at)
        }
    } else {
        builder.emit(Operation.Boolean(true), Scalar.Bool, at)
    }
    let e2 = builder.edge(done)
    builder.close(Terminator.Jump(take e2))
    builder.enter(done)
}

pub parent fn lower_bytes_eq<region r>(mut builder: Builder<region r>, left: Value, right: Value, want_eq: bool, at: Span): Unit throws LoweringError {
    let anon_bytes = builder.types.tracked_slice(SliceElement.Byte, SliceBacking.Anonymous)
    let lhs = if builder.types.is_text_data(left.value_type) {
        builder.emit_value(Operation.TextBytes(left.slot), anon_bytes, at)
        try builder.pop_value(at)
    } else { left }
    let rhs = if builder.types.is_text_data(right.value_type) {
        builder.emit_value(Operation.TextBytes(right.slot), anon_bytes, at)
        try builder.pop_value(at)
    } else { right }
    builder.emit(Operation.SliceLength(lhs.slot), Scalar.Usize, at)
    let llen = try builder.pop_value(at)
    builder.emit(Operation.SliceLength(rhs.slot), Scalar.Usize, at)
    let rlen = try builder.pop_value(at)
    builder.emit(Operation.Compare(Comparison.Equal, Scalar.Usize, llen.slot, rlen.slot), Scalar.Bool, at)
    let same_len = try builder.pop_value(at)
    let done = builder.continuation(present(DataType.from_scalar(Scalar.Bool)), at)
    let mismatch = builder.continuation(none, at)
    builder.emit(Operation.Integer(Scalar.Usize, 0u128), Scalar.Usize, at)
    let zero = try builder.pop_value(at)
    let base_vals = builder.values.len()
    let no_len = builder.edge(mismatch)
    builder.values.push(zero)
    builder.values.push(llen)
    builder.values.push(lhs)
    builder.values.push(rhs)
    let header = builder.continuation(none, at)
    let go_loop = builder.edge(header)
    builder.close(Terminator.Branch(same_len.slot, take go_loop, take no_len))
    builder.enter(header)
    let cur_i = builder.values[base_vals]
    let cur_len = builder.values[base_vals + 1usize]
    builder.emit(Operation.Compare(Comparison.Less, Scalar.Usize, cur_i.slot, cur_len.slot), Scalar.Bool, at)
    let in_bounds = try builder.pop_value(at)
    let step_blk = builder.continuation(none, at)
    let go_step = builder.edge(step_blk)
    builder.values.truncate(base_vals)
    let eq_blk = builder.continuation(none, at)
    let go_eq = builder.edge(eq_blk)
    builder.close(Terminator.Branch(in_bounds.slot, take go_step, take go_eq))
    builder.enter(step_blk)
    let s_i = builder.values[base_vals]
    let s_len = builder.values[base_vals + 1usize]
    let s_lhs = builder.values[base_vals + 2usize]
    let s_rhs = builder.values[base_vals + 3usize]
    builder.emit_value(Operation.SliceIndex(s_lhs.slot, s_i.slot, Scalar.Usize, DataType.from_scalar(Scalar.U8), false), DataType.from_scalar(Scalar.U8), at)
    let lb = try builder.pop_value(at)
    builder.emit_value(Operation.SliceIndex(s_rhs.slot, s_i.slot, Scalar.Usize, DataType.from_scalar(Scalar.U8), false), DataType.from_scalar(Scalar.U8), at)
    let rb = try builder.pop_value(at)
    builder.emit(Operation.Compare(Comparison.Equal, Scalar.U8, lb.slot, rb.slot), Scalar.Bool, at)
    let b_eq = try builder.pop_value(at)
    builder.emit(Operation.Integer(Scalar.Usize, 1u128), Scalar.Usize, at)
    let one = try builder.pop_value(at)
    builder.emit(Operation.Arithmetic(Arithmetic.Add, Scalar.Usize, s_i.slot, one.slot), Scalar.Usize, at)
    let next_i = try builder.pop_value(at)
    builder.values.truncate(base_vals)
    let go_bad = builder.edge(mismatch)
    builder.values.push(next_i)
    builder.values.push(s_len)
    builder.values.push(s_lhs)
    builder.values.push(s_rhs)
    let go_next = builder.edge(header)
    builder.close(Terminator.Branch(b_eq.slot, take go_next, take go_bad))
    builder.enter(mismatch)
    builder.emit(Operation.Boolean(!want_eq), Scalar.Bool, at)
    let e1 = builder.edge(done)
    builder.close(Terminator.Jump(take e1))
    builder.enter(eq_blk)
    builder.emit(Operation.Boolean(want_eq), Scalar.Bool, at)
    let e2 = builder.edge(done)
    builder.close(Terminator.Jump(take e2))
    builder.enter(done)
}

fn find_c_allocator(read checked: List<CheckedModule>): FunctionId? {
    for mi in 0usize..checked.len() {
        let fns = read checked[mi].functions
        for fi in 0usize..fns.len() {
            if let present(sym) = fns[fi].c_symbol.as_view(), sym.name.as_slice() == b"nylon_rt_alloc" {
                return present(FunctionId(mi, fi))
            }
        }
    }
    for mi in 0usize..checked.len() {
        let fns = read checked[mi].functions
        for fi in 0usize..fns.len() {
            if let present(sym) = fns[fi].c_symbol.as_view(), sym.name.as_slice() == b"malloc" {
                return present(FunctionId(mi, fi))
            }
        }
    }
    none
}

fn emit_ilog2<region r>(mut builder: Builder<region r>, sc: Scalar, x: Value, checked_mode: bool, at: Span): Unit throws LoweringError {
    let width = sc.integer_width()
    builder.emit(Operation.Integer(sc, 0u128), sc, at)
    let zero = try builder.pop_value(at)
    builder.emit(Operation.Compare(Comparison.LessEqual, sc, x.slot, zero.slot), Scalar.Bool, at)
    let bad = try builder.pop_value(at)
    let res_ty = if checked_mode { builder.types.optional_data(CopyPayload.Scalar(Scalar.U32)) } else { DataType.from_scalar(Scalar.U32) }
    let base_vals = builder.values.len()
    let done = builder.continuation(present(res_ty), at)
    builder.values.push(x)
    let bad_blk = builder.continuation(none, at)
    let ok_blk = builder.continuation(none, at)
    let go_bad = builder.edge(bad_blk)
    let go_ok = builder.edge(ok_blk)
    builder.values.truncate(base_vals)
    builder.close(Terminator.Branch(bad.slot, take go_bad, take go_ok))
    builder.enter(bad_blk)
    let _ = try builder.pop_value(at)
    if checked_mode {
        builder.emit_value(Operation.ConstructOptional(CopyPayload.Scalar(Scalar.U32), none), res_ty, at)
        let j1 = builder.edge(done)
        builder.close(Terminator.Jump(take j1))
    } else {
        let static_text = builder.types.text_data(SliceBacking.Static)
        builder.emit_value(Operation.StaticView(b"argument of integer logarithm must be positive".to_vec(), true), static_text, at)
        let msg = try builder.pop_value(at)
        builder.close(Terminator.Panic(msg.slot))
    }
    builder.enter(ok_blk)
    let cur_x = try builder.pop_value(at)
    builder.emit(Operation.Ext(ExtOp.make(15u8, DataType.from_scalar(sc), cur_x.slot, 0usize, 0usize, 1u8)), Scalar.U32, at)
    let lz = try builder.pop_value(at)
    builder.emit(Operation.Integer(Scalar.U32, (width - 1u32) as u128), Scalar.U32, at)
    let wm1 = try builder.pop_value(at)
    builder.emit(Operation.Arithmetic(Arithmetic.Subtract, Scalar.U32, wm1.slot, lz.slot), Scalar.U32, at)
    let ans = try builder.pop_value(at)
    if checked_mode {
        builder.emit_value(Operation.ConstructOptional(CopyPayload.Scalar(Scalar.U32), present(ans.slot)), res_ty, at)
    } else {
        builder.values.push(ans)
    }
    let j2 = builder.edge(done)
    builder.close(Terminator.Jump(take j2))
    builder.enter(done)
}

fn emit_set_bit_index<region r>(mut builder: Builder<region r>, sc: Scalar, x: Value, highest: bool, at: Span): Unit throws LoweringError {
    let width = sc.integer_width()
    builder.emit(Operation.Integer(sc, 0u128), sc, at)
    let zero = try builder.pop_value(at)
    builder.emit(Operation.Compare(Comparison.Equal, sc, x.slot, zero.slot), Scalar.Bool, at)
    let is_zero = try builder.pop_value(at)
    let res_ty = builder.types.optional_data(CopyPayload.Scalar(Scalar.U32))
    let base_vals = builder.values.len()
    let done = builder.continuation(present(res_ty), at)
    builder.values.push(x)
    let none_blk = builder.continuation(none, at)
    let some_blk = builder.continuation(none, at)
    let go_none = builder.edge(none_blk)
    let go_some = builder.edge(some_blk)
    builder.values.truncate(base_vals)
    builder.close(Terminator.Branch(is_zero.slot, take go_none, take go_some))
    builder.enter(none_blk)
    let _ = try builder.pop_value(at)
    builder.emit_value(Operation.ConstructOptional(CopyPayload.Scalar(Scalar.U32), none), res_ty, at)
    let j_none = builder.edge(done)
    builder.close(Terminator.Jump(take j_none))
    builder.enter(some_blk)
    let cur = try builder.pop_value(at)
    if highest {
        builder.emit(Operation.Ext(ExtOp.make(15u8, DataType.from_scalar(sc), cur.slot, 0usize, 0usize, 1u8)), Scalar.U32, at)
        let lz = try builder.pop_value(at)
        builder.emit(Operation.Integer(Scalar.U32, (width - 1u32) as u128), Scalar.U32, at)
        let top = try builder.pop_value(at)
        builder.emit(Operation.Arithmetic(Arithmetic.Subtract, Scalar.U32, top.slot, lz.slot), Scalar.U32, at)
    } else {
        builder.emit(Operation.TrailingZeros(sc, cur.slot), Scalar.U32, at)
    }
    let index = try builder.pop_value(at)
    builder.emit_value(Operation.ConstructOptional(CopyPayload.Scalar(Scalar.U32), present(index.slot)), res_ty, at)
    let j_some = builder.edge(done)
    builder.close(Terminator.Jump(take j_some))
    builder.enter(done)
}

// The exact double-width product of two unsigned digits as (low, high), by schoolbook halves. Straight-line.
fn emit_wide_multiply<region r>(mut builder: Builder<region r>, sc: Scalar, a: Value, b: Value, at: Span): (Value, Value) throws LoweringError {
    let half = sc.integer_width() / 2u32
    builder.emit(Operation.Integer(Scalar.U32, half as u128), Scalar.U32, at)
    let shift = try builder.pop_value(at)
    builder.emit(Operation.Integer(sc, (1u128 << half) - 1u128), sc, at)
    let mask = try builder.pop_value(at)
    builder.emit(Operation.Bitwise(Bitwise.And, sc, a.slot, mask.slot), sc, at)
    let a0 = try builder.pop_value(at)
    builder.emit(Operation.Shift(Shift.Right, sc, Scalar.U32, a.slot, shift.slot), sc, at)
    let a1 = try builder.pop_value(at)
    builder.emit(Operation.Bitwise(Bitwise.And, sc, b.slot, mask.slot), sc, at)
    let b0 = try builder.pop_value(at)
    builder.emit(Operation.Shift(Shift.Right, sc, Scalar.U32, b.slot, shift.slot), sc, at)
    let b1 = try builder.pop_value(at)
    builder.emit(Operation.WrappingMul(sc, a0.slot, b0.slot), sc, at)
    let p00 = try builder.pop_value(at)
    builder.emit(Operation.WrappingMul(sc, a0.slot, b1.slot), sc, at)
    let p01 = try builder.pop_value(at)
    builder.emit(Operation.WrappingMul(sc, a1.slot, b0.slot), sc, at)
    let p10 = try builder.pop_value(at)
    builder.emit(Operation.WrappingMul(sc, a1.slot, b1.slot), sc, at)
    let p11 = try builder.pop_value(at)
    builder.emit(Operation.Shift(Shift.Right, sc, Scalar.U32, p00.slot, shift.slot), sc, at)
    let p00_high = try builder.pop_value(at)
    builder.emit(Operation.Bitwise(Bitwise.And, sc, p01.slot, mask.slot), sc, at)
    let p01_low = try builder.pop_value(at)
    builder.emit(Operation.Bitwise(Bitwise.And, sc, p10.slot, mask.slot), sc, at)
    let p10_low = try builder.pop_value(at)
    builder.emit(Operation.WrappingAdd(sc, p00_high.slot, p01_low.slot), sc, at)
    let mid_partial = try builder.pop_value(at)
    builder.emit(Operation.WrappingAdd(sc, mid_partial.slot, p10_low.slot), sc, at)
    let mid = try builder.pop_value(at)
    builder.emit(Operation.Bitwise(Bitwise.And, sc, p00.slot, mask.slot), sc, at)
    let low_part = try builder.pop_value(at)
    builder.emit(Operation.Bitwise(Bitwise.And, sc, mid.slot, mask.slot), sc, at)
    let mid_low = try builder.pop_value(at)
    builder.emit(Operation.Shift(Shift.Left, sc, Scalar.U32, mid_low.slot, shift.slot), sc, at)
    let mid_shifted = try builder.pop_value(at)
    builder.emit(Operation.Bitwise(Bitwise.Or, sc, low_part.slot, mid_shifted.slot), sc, at)
    let low = try builder.pop_value(at)
    builder.emit(Operation.Shift(Shift.Right, sc, Scalar.U32, p01.slot, shift.slot), sc, at)
    let p01_high = try builder.pop_value(at)
    builder.emit(Operation.Shift(Shift.Right, sc, Scalar.U32, p10.slot, shift.slot), sc, at)
    let p10_high = try builder.pop_value(at)
    builder.emit(Operation.Shift(Shift.Right, sc, Scalar.U32, mid.slot, shift.slot), sc, at)
    let mid_high = try builder.pop_value(at)
    builder.emit(Operation.WrappingAdd(sc, p11.slot, p01_high.slot), sc, at)
    let high_a = try builder.pop_value(at)
    builder.emit(Operation.WrappingAdd(sc, high_a.slot, p10_high.slot), sc, at)
    let high_b = try builder.pop_value(at)
    builder.emit(Operation.WrappingAdd(sc, high_b.slot, mid_high.slot), sc, at)
    let high = try builder.pop_value(at)
    (low, high)
}

fn emit_ilog_base<region r>(mut builder: Builder<region r>, sc: Scalar, x: Value, base_v: Value, checked_mode: bool, at: Span): Unit throws LoweringError {
    builder.emit(Operation.Integer(sc, 0u128), sc, at)
    let zero = try builder.pop_value(at)
    builder.emit(Operation.Integer(sc, 1u128), sc, at)
    let one = try builder.pop_value(at)
    builder.emit(Operation.Compare(Comparison.LessEqual, sc, x.slot, zero.slot), Scalar.Bool, at)
    let bad_x = try builder.pop_value(at)
    builder.emit(Operation.Compare(Comparison.LessEqual, sc, base_v.slot, one.slot), Scalar.Bool, at)
    let bad_b = try builder.pop_value(at)
    builder.emit(Operation.Bitwise(Bitwise.Or, Scalar.Bool, bad_x.slot, bad_b.slot), Scalar.Bool, at)
    let bad = try builder.pop_value(at)
    let res_ty = if checked_mode { builder.types.optional_data(CopyPayload.Scalar(Scalar.U32)) } else { DataType.from_scalar(Scalar.U32) }
    let base_vals = builder.values.len()
    let done = builder.continuation(present(res_ty), at)
    builder.values.push(x)
    builder.values.push(base_v)
    let bad_blk = builder.continuation(none, at)
    let ok_blk = builder.continuation(none, at)
    let go_bad = builder.edge(bad_blk)
    let go_ok = builder.edge(ok_blk)
    builder.values.truncate(base_vals)
    builder.close(Terminator.Branch(bad.slot, take go_bad, take go_ok))
    builder.enter(bad_blk)
    let _ = try builder.pop_value(at)
    let _ = try builder.pop_value(at)
    if checked_mode {
        builder.emit_value(Operation.ConstructOptional(CopyPayload.Scalar(Scalar.U32), none), res_ty, at)
        let j1 = builder.edge(done)
        builder.close(Terminator.Jump(take j1))
    } else {
        let static_text = builder.types.text_data(SliceBacking.Static)
        builder.emit_value(Operation.StaticView(b"argument of integer logarithm must be positive".to_vec(), true), static_text, at)
        let msg = try builder.pop_value(at)
        builder.close(Terminator.Panic(msg.slot))
    }
    builder.enter(ok_blk)
    let ok_b = try builder.pop_value(at)
    let ok_x = try builder.pop_value(at)
    builder.emit(Operation.Integer(Scalar.U32, 0u128), Scalar.U32, at)
    let cnt0 = try builder.pop_value(at)
    builder.values.push(ok_x)
    builder.values.push(ok_b)
    builder.values.push(cnt0)
    let hdr = builder.continuation(none, at)
    let go_hdr = builder.edge(hdr)
    builder.values.truncate(base_vals)
    builder.close(Terminator.Jump(take go_hdr))
    builder.enter(hdr)
    let c_x = builder.values[base_vals]
    let c_b = builder.values[base_vals + 1usize]
    let c_cnt = builder.values[base_vals + 2usize]
    builder.emit(Operation.Compare(Comparison.GreaterEqual, sc, c_x.slot, c_b.slot), Scalar.Bool, at)
    let keep_going = try builder.pop_value(at)
    let step_blk = builder.continuation(none, at)
    let go_step = builder.edge(step_blk)
    builder.values.truncate(base_vals)
    builder.values.push(c_cnt)
    let fin_blk = builder.continuation(none, at)
    let go_fin = builder.edge(fin_blk)
    builder.values.truncate(base_vals)
    builder.close(Terminator.Branch(keep_going.slot, take go_step, take go_fin))
    builder.enter(step_blk)
    let s_x = builder.values[base_vals]
    let s_b = builder.values[base_vals + 1usize]
    let s_cnt = builder.values[base_vals + 2usize]
    builder.emit(Operation.Arithmetic(Arithmetic.Divide, sc, s_x.slot, s_b.slot), sc, at)
    let next_x = try builder.pop_value(at)
    builder.emit(Operation.Integer(Scalar.U32, 1u128), Scalar.U32, at)
    let one32 = try builder.pop_value(at)
    builder.emit(Operation.Arithmetic(Arithmetic.Add, Scalar.U32, s_cnt.slot, one32.slot), Scalar.U32, at)
    let next_cnt = try builder.pop_value(at)
    builder.values.truncate(base_vals)
    builder.values.push(next_x)
    builder.values.push(s_b)
    builder.values.push(next_cnt)
    let back_e = builder.edge(hdr)
    builder.close(Terminator.Jump(take back_e))
    builder.enter(fin_blk)
    let fin_cnt = try builder.pop_value(at)
    if checked_mode {
        builder.emit_value(Operation.ConstructOptional(CopyPayload.Scalar(Scalar.U32), present(fin_cnt.slot)), res_ty, at)
    } else {
        builder.values.push(fin_cnt)
    }
    let j2 = builder.edge(done)
    builder.close(Terminator.Jump(take j2))
    builder.enter(done)
}

fn emit_pow<region r>(mut builder: Builder<region r>, sc: Scalar, base_in: Value, exp_in: Value, mode: u8, at: Span): Unit throws LoweringError {
    let exp_u32 = if let present(es) = exp_in.value_type.scalar(), !es.is(Scalar.U32) {
        builder.emit(Operation.Cast(es, Scalar.U32, exp_in.slot), Scalar.U32, at)
        try builder.pop_value(at)
    } else { exp_in }
    let signed = sc.is_signed()
    let is_opt = mode == 3u8
    let res_ty = if is_opt { builder.types.optional_data(CopyPayload.Scalar(sc)) } else { DataType.from_scalar(sc) }
    builder.emit(Operation.Integer(sc, 1u128), sc, at)
    let acc0 = try builder.pop_value(at)
    let base_vals = builder.values.len()
    let done = builder.continuation(present(res_ty), at)
    let hit_blk = builder.continuation(present(DataType.from_scalar(sc)), at)
    let base_in_slot = base_in.slot
    let exp_u32_slot = exp_u32.slot
    if mode == 2u8 {
        builder.values.push(Value(base_in_slot, DataType.from_scalar(sc), none))
        builder.values.push(Value(exp_u32_slot, DataType.from_scalar(Scalar.U32), none))
    }
    let ovf_blk = builder.continuation(none, at)
    builder.values.truncate(base_vals)
    builder.values.push(acc0)
    builder.values.push(base_in)
    builder.values.push(exp_u32)
    if mode == 2u8 {
        builder.values.push(Value(base_in_slot, DataType.from_scalar(sc), none))
        builder.values.push(Value(exp_u32_slot, DataType.from_scalar(Scalar.U32), none))
    }
    let hdr = builder.continuation(none, at)
    let go_hdr = builder.edge(hdr)
    builder.values.truncate(base_vals)
    builder.close(Terminator.Jump(take go_hdr))
    builder.enter(hdr)
    let c_acc = builder.values[base_vals]
    let c_b = builder.values[base_vals + 1usize]
    let c_e = builder.values[base_vals + 2usize]
    builder.emit(Operation.Integer(Scalar.U32, 0u128), Scalar.U32, at)
    let z32 = try builder.pop_value(at)
    builder.emit(Operation.Compare(Comparison.Equal, Scalar.U32, c_e.slot, z32.slot), Scalar.Bool, at)
    let is_zero = try builder.pop_value(at)
    let loop_body = builder.continuation(none, at)
    let go_body = builder.edge(loop_body)
    builder.values.truncate(base_vals)
    builder.values.push(c_acc)
    let go_hit = builder.edge(hit_blk)
    builder.close(Terminator.Branch(is_zero.slot, take go_hit, take go_body))

    builder.enter(loop_body)
    let l_acc = builder.values[base_vals]
    let l_b = builder.values[base_vals + 1usize]
    let l_e = builder.values[base_vals + 2usize]
    let orig_extra = if mode == 2u8 { 2usize } else { 0usize }
    builder.emit(Operation.Integer(Scalar.U32, 1u128), Scalar.U32, at)
    let one32 = try builder.pop_value(at)
    builder.emit(Operation.Bitwise(Bitwise.And, Scalar.U32, l_e.slot, one32.slot), Scalar.U32, at)
    let lsb = try builder.pop_value(at)
    builder.emit(Operation.Integer(Scalar.U32, 0u128), Scalar.U32, at)
    let z32_2 = try builder.pop_value(at)
    builder.emit(Operation.Compare(Comparison.NotEqual, Scalar.U32, lsb.slot, z32_2.slot), Scalar.Bool, at)
    let is_odd = try builder.pop_value(at)
    let mul_acc_blk = builder.continuation(none, at)
    let after_mul_blk = builder.continuation(none, at)
    let go_ma = builder.edge(mul_acc_blk)
    builder.values.truncate(base_vals + 3usize + orig_extra)
    let go_skip_ma = builder.edge(after_mul_blk)
    builder.close(Terminator.Branch(is_odd.slot, take go_ma, take go_skip_ma))

    builder.enter(mul_acc_blk)
    let m_acc = builder.values[base_vals]
    let m_b = builder.values[base_vals + 1usize]
    let m_e = builder.values[base_vals + 2usize]
    if mode == 0u8 || mode == 1u8 {
        if mode == 1u8 {
            builder.emit(Operation.WrappingMul(sc, m_acc.slot, m_b.slot), sc, at)
        } else {
            builder.emit(Operation.Arithmetic(Arithmetic.Multiply, sc, m_acc.slot, m_b.slot), sc, at)
        }
        builder.values[base_vals] = try builder.pop_value(at)
        let e_next = builder.edge(after_mul_blk)
        builder.close(Terminator.Jump(take e_next))
    } else {
        let chk_opt_ty = builder.types.optional_data(CopyPayload.Scalar(sc))
        builder.emit_value(Operation.Ext(ExtOp.make(11u8, DataType.from_scalar(sc), m_acc.slot, m_b.slot)), chk_opt_ty, at)
        let chk_m = try builder.pop_value(at)
        let m_ok = builder.continuation(present(DataType.from_scalar(sc)), at)
        let e_mok = builder.edge(m_ok)
        builder.values.truncate(base_vals + 3usize + orig_extra)
        if mode == 2u8 {
            let ob = builder.values[base_vals + 3usize]
            let oe = builder.values[base_vals + 4usize]
            builder.values.truncate(base_vals)
            builder.values.push(ob)
            builder.values.push(oe)
        } else {
            builder.values.truncate(base_vals)
        }
        let e_movf = builder.edge(ovf_blk)
        builder.close(Terminator.SwitchOptional(CopyPayload.Scalar(sc), chk_m.slot, take e_mok, take e_movf))
        builder.enter(m_ok)
        let new_acc = try builder.pop_value(at)
        builder.values[base_vals] = new_acc
        let e_next = builder.edge(after_mul_blk)
        builder.close(Terminator.Jump(take e_next))
    }

    builder.enter(after_mul_blk)
    let a_acc = builder.values[base_vals]
    let a_b = builder.values[base_vals + 1usize]
    let a_e = builder.values[base_vals + 2usize]
    builder.emit(Operation.Integer(Scalar.U32, 1u128), Scalar.U32, at)
    let sh1 = try builder.pop_value(at)
    builder.emit(Operation.Shift(Shift.Right, Scalar.U32, Scalar.U32, a_e.slot, sh1.slot), Scalar.U32, at)
    let next_e = try builder.pop_value(at)
    builder.emit(Operation.Integer(Scalar.U32, 0u128), Scalar.U32, at)
    let z32_3 = try builder.pop_value(at)
    builder.emit(Operation.Compare(Comparison.Greater, Scalar.U32, next_e.slot, z32_3.slot), Scalar.Bool, at)
    let more_e = try builder.pop_value(at)
    let sq_blk = builder.continuation(none, at)
    builder.values[base_vals + 2usize] = next_e
    let go_sq = builder.edge(sq_blk)
    builder.values.truncate(base_vals)
    builder.values.push(a_acc)
    let go_fin = builder.edge(hit_blk)
    builder.close(Terminator.Branch(more_e.slot, take go_sq, take go_fin))

    builder.enter(sq_blk)
    let sq_b = builder.values[base_vals + 1usize]
    if mode == 0u8 || mode == 1u8 {
        if mode == 1u8 {
            builder.emit(Operation.WrappingMul(sc, sq_b.slot, sq_b.slot), sc, at)
        } else {
            builder.emit(Operation.Arithmetic(Arithmetic.Multiply, sc, sq_b.slot, sq_b.slot), sc, at)
        }
        builder.values[base_vals + 1usize] = try builder.pop_value(at)
        let back_e = builder.edge(hdr)
        builder.close(Terminator.Jump(take back_e))
    } else {
        let sq_opt_ty = builder.types.optional_data(CopyPayload.Scalar(sc))
        builder.emit_value(Operation.Ext(ExtOp.make(11u8, DataType.from_scalar(sc), sq_b.slot, sq_b.slot)), sq_opt_ty, at)
        let chk_sq = try builder.pop_value(at)
        let sq_ok = builder.continuation(present(DataType.from_scalar(sc)), at)
        let e_sqok = builder.edge(sq_ok)
        builder.values.truncate(base_vals + 3usize + orig_extra)
        if mode == 2u8 {
            let ob = builder.values[base_vals + 3usize]
            let oe = builder.values[base_vals + 4usize]
            builder.values.truncate(base_vals)
            builder.values.push(ob)
            builder.values.push(oe)
        } else {
            builder.values.truncate(base_vals)
        }
        let e_sqovf = builder.edge(ovf_blk)
        builder.close(Terminator.SwitchOptional(CopyPayload.Scalar(sc), chk_sq.slot, take e_sqok, take e_sqovf))
        builder.enter(sq_ok)
        let new_b = try builder.pop_value(at)
        builder.values[base_vals + 1usize] = new_b
        let back_e = builder.edge(hdr)
        builder.close(Terminator.Jump(take back_e))
    }

    builder.enter(hit_blk)
    let final_acc = try builder.pop_value(at)
    builder.values.truncate(base_vals)
    if is_opt {
        builder.emit_value(Operation.ConstructOptional(CopyPayload.Scalar(sc), present(final_acc.slot)), res_ty, at)
    } else {
        builder.values.push(final_acc)
    }
    let j_hit = builder.edge(done)
    builder.close(Terminator.Jump(take j_hit))

    builder.enter(ovf_blk)
    if mode == 3u8 {
        builder.values.truncate(base_vals)
        builder.emit_value(Operation.ConstructOptional(CopyPayload.Scalar(sc), none), res_ty, at)
    } else if mode == 2u8 {
        let orig_e = try builder.pop_value(at)
        let orig_b = try builder.pop_value(at)
        builder.values.truncate(base_vals)
        if signed {
            builder.emit(Operation.Integer(sc, 0u128), sc, at)
            let z_s = try builder.pop_value(at)
            builder.emit(Operation.Compare(Comparison.Less, sc, orig_b.slot, z_s.slot), Scalar.Bool, at)
            let b_neg = try builder.pop_value(at)
            builder.emit(Operation.Integer(Scalar.U32, 1u128), Scalar.U32, at)
            let o32 = try builder.pop_value(at)
            builder.emit(Operation.Bitwise(Bitwise.And, Scalar.U32, orig_e.slot, o32.slot), Scalar.U32, at)
            let e_bit = try builder.pop_value(at)
            builder.emit(Operation.Integer(Scalar.U32, 0u128), Scalar.U32, at)
            let z32_s = try builder.pop_value(at)
            builder.emit(Operation.Compare(Comparison.NotEqual, Scalar.U32, e_bit.slot, z32_s.slot), Scalar.Bool, at)
            let e_odd = try builder.pop_value(at)
            builder.emit(Operation.Bitwise(Bitwise.And, Scalar.Bool, b_neg.slot, e_odd.slot), Scalar.Bool, at)
            let is_neg_sat = try builder.pop_value(at)
            let sat_min = builder.continuation(none, at)
            let sat_max = builder.continuation(none, at)
            let gm = builder.edge(sat_min)
            let gx = builder.edge(sat_max)
            builder.close(Terminator.Branch(is_neg_sat.slot, take gm, take gx))
            builder.enter(sat_min)
            builder.emit(Operation.Integer(sc, scalar_min_bits(sc)), sc, at)
            let jm = builder.edge(done)
            builder.close(Terminator.Jump(take jm))
            builder.enter(sat_max)
            builder.emit(Operation.Integer(sc, scalar_max_bits(sc)), sc, at)
            let jx = builder.edge(done)
            builder.close(Terminator.Jump(take jx))
            builder.enter(done)
            return
        } else {
            builder.emit(Operation.Integer(sc, scalar_max_bits(sc)), sc, at)
        }
    } else {
        builder.values.truncate(base_vals)
        builder.emit(Operation.Integer(sc, 0u128), sc, at)
    }
    let j_ovf = builder.edge(done)
    builder.close(Terminator.Jump(take j_ovf))
    builder.enter(done)
}

fn emit_div_or_rem<region r>(mut builder: Builder<region r>, sc: Scalar, recv: Value, arg0: Value, is_rem: bool, is_euclid: bool, mode: u8, at: Span): Unit throws LoweringError {
    // mode: 0 = wrapping, 1 = saturating, 2 = checked (Optional), 3 = panicking euclid
    let signed = sc.is_signed()
    let is_opt = mode == 2u8
    let res_ty = if is_opt { builder.types.optional_data(CopyPayload.Scalar(sc)) } else { DataType.from_scalar(sc) }
    builder.emit(Operation.Integer(sc, 0u128), sc, at)
    let zero = try builder.pop_value(at)
    builder.emit(Operation.Compare(Comparison.Equal, sc, arg0.slot, zero.slot), Scalar.Bool, at)
    let is_zero = try builder.pop_value(at)
    let base_vals = builder.values.len()
    let done = builder.continuation(present(res_ty), at)
    builder.values.push(recv)
    builder.values.push(arg0)
    let div_zero_blk = builder.continuation(none, at)
    let non_zero_blk = builder.continuation(none, at)
    let go_dz = builder.edge(div_zero_blk)
    let go_nz = builder.edge(non_zero_blk)
    builder.values.truncate(base_vals)
    builder.close(Terminator.Branch(is_zero.slot, take go_dz, take go_nz))

    builder.enter(div_zero_blk)
    let _ = try builder.pop_value(at)
    let _ = try builder.pop_value(at)
    if is_opt {
        builder.emit_value(Operation.ConstructOptional(CopyPayload.Scalar(sc), none), res_ty, at)
        let j_dz = builder.edge(done)
        builder.close(Terminator.Jump(take j_dz))
    } else {
        try emit_arithmetic_trap(mut builder, at)
    }

    builder.enter(non_zero_blk)
    let nz_arg = try builder.pop_value(at)
    let nz_recv = try builder.pop_value(at)
    let nz_recv_slot = nz_recv.slot
    let nz_arg_slot = nz_arg.slot
    builder.values.push(Value(nz_recv_slot, DataType.from_scalar(sc), none))
    builder.values.push(Value(nz_arg_slot, DataType.from_scalar(sc), none))
    let compute_blk = builder.continuation(none, at)
    builder.values.truncate(base_vals)
    if signed {
        builder.emit(Operation.Integer(sc, scalar_min_bits(sc)), sc, at)
        let min_v = try builder.pop_value(at)
        builder.emit(Operation.Integer(sc, sc.integer_mask()), sc, at)
        let neg_one = try builder.pop_value(at)
        builder.emit(Operation.Compare(Comparison.Equal, sc, nz_recv_slot, min_v.slot), Scalar.Bool, at)
        let eq_min = try builder.pop_value(at)
        builder.emit(Operation.Compare(Comparison.Equal, sc, nz_arg_slot, neg_one.slot), Scalar.Bool, at)
        let eq_neg1 = try builder.pop_value(at)
        builder.emit(Operation.Bitwise(Bitwise.And, Scalar.Bool, eq_min.slot, eq_neg1.slot), Scalar.Bool, at)
        let is_min_neg1 = try builder.pop_value(at)
        let min_neg1_blk = builder.continuation(none, at)
        builder.values.push(Value(nz_recv_slot, DataType.from_scalar(sc), none))
        builder.values.push(Value(nz_arg_slot, DataType.from_scalar(sc), none))
        let go_cmp = builder.edge(compute_blk)
        builder.values.truncate(base_vals)
        let go_ovf = builder.edge(min_neg1_blk)
        builder.close(Terminator.Branch(is_min_neg1.slot, take go_ovf, take go_cmp))

        builder.enter(min_neg1_blk)
        if is_opt {
            builder.emit_value(Operation.ConstructOptional(CopyPayload.Scalar(sc), none), res_ty, at)
            let j_o = builder.edge(done)
            builder.close(Terminator.Jump(take j_o))
        } else if mode == 3u8 {
            try emit_arithmetic_trap(mut builder, at)
        } else {
            let bits = if is_rem { 0u128 } else if mode == 1u8 { scalar_max_bits(sc) } else { scalar_min_bits(sc) }
            builder.emit(Operation.Integer(sc, bits), sc, at)
            let j_w = builder.edge(done)
            builder.close(Terminator.Jump(take j_w))
        }
    } else {
        builder.values.push(Value(nz_recv_slot, DataType.from_scalar(sc), none))
        builder.values.push(Value(nz_arg_slot, DataType.from_scalar(sc), none))
        let go_cmp = builder.edge(compute_blk)
        builder.values.truncate(base_vals)
        builder.close(Terminator.Jump(take go_cmp))
    }

    builder.enter(compute_blk)
    let c_arg = try builder.pop_value(at)
    let c_recv = try builder.pop_value(at)
    if !is_euclid || !signed {
        let arith = if is_rem { Arithmetic.Remainder } else { Arithmetic.Divide }
        builder.emit(Operation.Arithmetic(arith, sc, c_recv.slot, c_arg.slot), sc, at)
        let ans = try builder.pop_value(at)
        if is_opt {
            builder.emit_value(Operation.ConstructOptional(CopyPayload.Scalar(sc), present(ans.slot)), res_ty, at)
        } else {
            builder.values.push(ans)
        }
        let j_ok = builder.edge(done)
        builder.close(Terminator.Jump(take j_ok))
        builder.enter(done)
        return
    }
    builder.emit(Operation.Arithmetic(Arithmetic.Remainder, sc, c_recv.slot, c_arg.slot), sc, at)
    let rem_v = try builder.pop_value(at)
    builder.emit(Operation.Integer(sc, 0u128), sc, at)
    let z_e = try builder.pop_value(at)
    builder.emit(Operation.Compare(Comparison.Less, sc, rem_v.slot, z_e.slot), Scalar.Bool, at)
    let rem_neg = try builder.pop_value(at)
    if is_rem {
        let rem_v2 = rem_v
        builder.values.push(rem_v)
        builder.values.push(c_arg)
        let adj_blk = builder.continuation(none, at)
        let go_adj = builder.edge(adj_blk)
        builder.values.truncate(base_vals)
        builder.values.push(rem_v2)
        let keep_blk = builder.continuation(none, at)
        let go_keep = builder.edge(keep_blk)
        builder.values.truncate(base_vals)
        builder.close(Terminator.Branch(rem_neg.slot, take go_adj, take go_keep))
        builder.enter(adj_blk)
        let a_arg = try builder.pop_value(at)
        let a_rem = try builder.pop_value(at)
        builder.emit(Operation.Integer(sc, 0u128), sc, at)
        let z_a = try builder.pop_value(at)
        builder.emit(Operation.Compare(Comparison.Greater, sc, a_arg.slot, z_a.slot), Scalar.Bool, at)
        let arg_pos = try builder.pop_value(at)
        builder.values.push(a_rem)
        builder.values.push(a_arg)
        let pos_b = builder.continuation(none, at)
        let neg_b = builder.continuation(none, at)
        let gp = builder.edge(pos_b)
        let gn = builder.edge(neg_b)
        builder.values.truncate(base_vals)
        builder.close(Terminator.Branch(arg_pos.slot, take gp, take gn))
        builder.enter(pos_b)
        let pa = try builder.pop_value(at)
        let pr = try builder.pop_value(at)
        builder.emit(Operation.WrappingAdd(sc, pr.slot, pa.slot), sc, at)
        let p_ans = try builder.pop_value(at)
        if is_opt { builder.emit_value(Operation.ConstructOptional(CopyPayload.Scalar(sc), present(p_ans.slot)), res_ty, at) }
        else { builder.values.push(p_ans) }
        let jp = builder.edge(done)
        builder.close(Terminator.Jump(take jp))
        builder.enter(neg_b)
        let na = try builder.pop_value(at)
        let nr = try builder.pop_value(at)
        builder.emit(Operation.WrappingSub(sc, nr.slot, na.slot), sc, at)
        let n_ans = try builder.pop_value(at)
        if is_opt { builder.emit_value(Operation.ConstructOptional(CopyPayload.Scalar(sc), present(n_ans.slot)), res_ty, at) }
        else { builder.values.push(n_ans) }
        let jn = builder.edge(done)
        builder.close(Terminator.Jump(take jn))
        builder.enter(keep_blk)
        let kr = try builder.pop_value(at)
        if is_opt { builder.emit_value(Operation.ConstructOptional(CopyPayload.Scalar(sc), present(kr.slot)), res_ty, at) }
        else { builder.values.push(kr) }
        let jk = builder.edge(done)
        builder.close(Terminator.Jump(take jk))
        builder.enter(done)
        return
    }
    builder.emit(Operation.Arithmetic(Arithmetic.Divide, sc, c_recv.slot, c_arg.slot), sc, at)
    let q_v = try builder.pop_value(at)
    let q_v2 = q_v
    builder.values.push(q_v)
    builder.values.push(c_arg)
    let adj_q_blk = builder.continuation(none, at)
    let go_aq = builder.edge(adj_q_blk)
    builder.values.truncate(base_vals)
    builder.values.push(q_v2)
    let keep_q_blk = builder.continuation(none, at)
    let go_kq = builder.edge(keep_q_blk)
    builder.values.truncate(base_vals)
    builder.close(Terminator.Branch(rem_neg.slot, take go_aq, take go_kq))
    builder.enter(adj_q_blk)
    let aq_arg = try builder.pop_value(at)
    let aq_q = try builder.pop_value(at)
    builder.emit(Operation.Integer(sc, 0u128), sc, at)
    let z_aq = try builder.pop_value(at)
    builder.emit(Operation.Compare(Comparison.Greater, sc, aq_arg.slot, z_aq.slot), Scalar.Bool, at)
    let aq_pos = try builder.pop_value(at)
    builder.values.push(aq_q)
    let qp_b = builder.continuation(none, at)
    let qn_b = builder.continuation(none, at)
    let gqp = builder.edge(qp_b)
    let gqn = builder.edge(qn_b)
    builder.values.truncate(base_vals)
    builder.close(Terminator.Branch(aq_pos.slot, take gqp, take gqn))
    builder.enter(qp_b)
    let qp_q = try builder.pop_value(at)
    builder.emit(Operation.Integer(sc, 1u128), sc, at)
    let one_qp = try builder.pop_value(at)
    builder.emit(Operation.WrappingSub(sc, qp_q.slot, one_qp.slot), sc, at)
    let qp_ans = try builder.pop_value(at)
    if is_opt { builder.emit_value(Operation.ConstructOptional(CopyPayload.Scalar(sc), present(qp_ans.slot)), res_ty, at) }
    else { builder.values.push(qp_ans) }
    let jqp = builder.edge(done)
    builder.close(Terminator.Jump(take jqp))
    builder.enter(qn_b)
    let qn_q = try builder.pop_value(at)
    builder.emit(Operation.Integer(sc, 1u128), sc, at)
    let one_qn = try builder.pop_value(at)
    builder.emit(Operation.WrappingAdd(sc, qn_q.slot, one_qn.slot), sc, at)
    let qn_ans = try builder.pop_value(at)
    if is_opt { builder.emit_value(Operation.ConstructOptional(CopyPayload.Scalar(sc), present(qn_ans.slot)), res_ty, at) }
    else { builder.values.push(qn_ans) }
    let jqn = builder.edge(done)
    builder.close(Terminator.Jump(take jqn))
    builder.enter(keep_q_blk)
    let kq = try builder.pop_value(at)
    if is_opt { builder.emit_value(Operation.ConstructOptional(CopyPayload.Scalar(sc), present(kq.slot)), res_ty, at) }
    else { builder.values.push(kq) }
    let jkq = builder.edge(done)
    builder.close(Terminator.Jump(take jkq))
    builder.enter(done)
}

fn emit_arithmetic_trap<region r>(mut builder: Builder<region r>, at: Span): Unit throws LoweringError {
    builder.emit(Operation.Integer(Scalar.U8, 0u128), Scalar.U8, at)
    let z = try builder.pop_value(at)
    builder.emit(Operation.Arithmetic(Arithmetic.Divide, Scalar.U8, z.slot, z.slot), Scalar.U8, at)
    let _ = try builder.pop_value(at)
    builder.close(Terminator.Abort)
}

fn unwrap_scalar_or_panic<region r>(mut builder: Builder<region r>, sc: Scalar, opt: Value, at: Span): Unit throws LoweringError {
    let matched = builder.continuation(present(DataType.from_scalar(sc)), at)
    let missed = builder.continuation(none, at)
    let taken = builder.edge(matched)
    let skipped = builder.edge(missed)
    builder.close(Terminator.SwitchOptional(CopyPayload.Scalar(sc), opt.slot, take taken, take skipped))
    builder.enter(missed)
    try emit_arithmetic_trap(mut builder, at)
    builder.enter(matched)
}

fn emit_u8_in_range<region r>(mut builder: Builder<region r>, v: Value, lo: u128, hi: u128, at: Span): Value throws LoweringError {
    builder.emit(Operation.Integer(Scalar.U8, lo), Scalar.U8, at)
    let vlo = try builder.pop_value(at)
    builder.emit(Operation.Compare(Comparison.GreaterEqual, Scalar.U8, v.slot, vlo.slot), Scalar.Bool, at)
    let ge = try builder.pop_value(at)
    builder.emit(Operation.Integer(Scalar.U8, hi), Scalar.U8, at)
    let vhi = try builder.pop_value(at)
    builder.emit(Operation.Compare(Comparison.LessEqual, Scalar.U8, v.slot, vhi.slot), Scalar.Bool, at)
    let le = try builder.pop_value(at)
    builder.emit(Operation.Bitwise(nylon_ir.Bitwise.And, Scalar.Bool, ge.slot, le.slot), Scalar.Bool, at)
    try builder.pop_value(at)
}

fn emit_u8_to_ascii_case<region r>(mut builder: Builder<region r>, v: Value, to_upper: bool, at: Span): Value throws LoweringError {
    let lo: u128 = if to_upper { 97u128 } else { 65u128 }
    let hi: u128 = if to_upper { 122u128 } else { 90u128 }
    let v_slot = v.slot
    let cond = try emit_u8_in_range(mut builder, Value(v_slot, DataType.from_scalar(Scalar.U8), none), lo, hi, at)
    let base_vals = builder.values.len()
    let done = builder.continuation(present(DataType.from_scalar(Scalar.U8)), at)
    builder.values.push(Value(v_slot, DataType.from_scalar(Scalar.U8), none))
    let conv_blk = builder.continuation(none, at)
    let go_conv = builder.edge(conv_blk)
    builder.values.truncate(base_vals)
    builder.values.push(Value(v_slot, DataType.from_scalar(Scalar.U8), none))
    let keep_blk = builder.continuation(none, at)
    let go_keep = builder.edge(keep_blk)
    builder.values.truncate(base_vals)
    builder.close(Terminator.Branch(cond.slot, take go_conv, take go_keep))
    builder.enter(conv_blk)
    let cv = try builder.pop_value(at)
    builder.emit(Operation.Integer(Scalar.U8, 32u128), Scalar.U8, at)
    let d32 = try builder.pop_value(at)
    if to_upper { builder.emit(Operation.WrappingSub(Scalar.U8, cv.slot, d32.slot), Scalar.U8, at) }
    else { builder.emit(Operation.WrappingAdd(Scalar.U8, cv.slot, d32.slot), Scalar.U8, at) }
    let j1 = builder.edge(done)
    builder.close(Terminator.Jump(take j1))
    builder.enter(keep_blk)
    let j2 = builder.edge(done)
    builder.close(Terminator.Jump(take j2))
    builder.enter(done)
    try builder.pop_value(at)
}

// recv * factor + addend + carry as a (low, high) digit pair; the sum always fits two digits.
fn lower_carrying_mul_add<region r>(mut builder: Builder<region r>, recv: Value, factor: Value,
    addend: Value, carry: Value, result_ty: DataType, at: Span): Unit throws LoweringError {
    let present(sc) = recv.value_type.scalar() else { throw LoweringError.Inconsistent(at) }
    let (wide_low, wide_high) = try emit_wide_multiply(mut builder, sc, recv, factor, at)
    var low = wide_low
    var high = wide_high
    for digit in [addend, carry] {
        builder.emit(Operation.WrappingAdd(sc, low.slot, digit.slot), sc, at)
        let sum = try builder.pop_value(at)
        builder.emit(Operation.Compare(Comparison.Less, sc, sum.slot, low.slot), Scalar.Bool, at)
        let wrapped = try builder.pop_value(at)
        builder.emit(Operation.Cast(Scalar.Bool, sc, wrapped.slot), sc, at)
        let carried = try builder.pop_value(at)
        builder.emit(Operation.WrappingAdd(sc, high.slot, carried.slot), sc, at)
        high = try builder.pop_value(at)
        low = sum
    }
    let present(tuple_id) = builder.types.product_of(result_ty) else { throw LoweringError.Inconsistent(at) }
    builder.emit_value(Operation.Construct(tuple_id, alloc.vec.from_array([low.slot, high.slot])), result_ty, at)
}

// Branch-free so the receiver's local value stays in the current block.
fn emit_u8_case_flip<region r>(mut builder: Builder<region r>, v: Value, to_upper: bool, at: Span): Value throws LoweringError {
    let lo: u128 = if to_upper { 97u128 } else { 65u128 }
    let hi: u128 = if to_upper { 122u128 } else { 90u128 }
    let inside = try emit_u8_in_range(mut builder, v, lo, hi, at)
    builder.emit(Operation.Cast(Scalar.Bool, Scalar.U8, inside.slot), Scalar.U8, at)
    let flag = try builder.pop_value(at)
    builder.emit(Operation.Integer(Scalar.U8, 32u128), Scalar.U8, at)
    let width = try builder.pop_value(at)
    builder.emit(Operation.WrappingMul(Scalar.U8, flag.slot, width.slot), Scalar.U8, at)
    let delta = try builder.pop_value(at)
    builder.emit(Operation.Bitwise(nylon_ir.Bitwise.Xor, Scalar.U8, v.slot, delta.slot), Scalar.U8, at)
    try builder.pop_value(at)
}

fn lower_ascii_case_in_place<region r>(mut builder: Builder<region r>, read source: SourceFile, read parsed: Parsed,
    read checked: List<CheckedModule>, read expressions: BodyFacts, read signature: frontend.Function,
    target_id: NodeId, to_upper: bool, at: Span): Unit throws LoweringError {
    var target = target_id
    while parsed.nodes[target.index as usize].kind.is(NodeKind.Group) {
        target = child(parsed, parsed.nodes[target.index as usize], 0usize)
    }
    var local_slot: usize? = none
    if parsed.nodes[target.index as usize].kind.is(NodeKind.Name), let present(fact) = expressions.expression(target) {
        match fact.binding {
            present(Binding.Local(slot)) => { local_slot = present(slot) },
            present(Binding.Parameter(index)) => {
                if builder.local_indices[signature.local_count + index].is_present() {
                    local_slot = present(signature.local_count + index)
                }
            },
            _ => {}
        }
    }
    if let present(slot) = local_slot {
        let position = try builder.local_position(slot, at)
        let current = builder.locals[position].value
        builder.blocks[builder.current].locals.push(LocalEvent.Read(slot, at))
        if builder.types.stored_type(current.value_type).is_present() {
            let byte = try builder.load(current, at)
            let converted = try emit_u8_case_flip(mut builder, byte, to_upper, at)
            builder.emit(Operation.Ext(ExtOp.make(6u8, byte.value_type, current.slot, converted.slot)), Scalar.Unit, at)
            let _ = try builder.pop_value(at)
        } else {
            builder.locals[position].value = try emit_u8_case_flip(mut builder, current, to_upper, at)
        }
        builder.blocks[builder.current].locals.push(LocalEvent.Initialize(slot))
    } else {
        let place = try storage_place(mut builder, source, parsed, checked, expressions, signature, target, true)
        let byte_type = builder.types.stored_type(place.value_type).or(place.value_type)
        builder.emit_value(Operation.Ext(ExtOp.make(5u8, byte_type, place.slot)), byte_type, at)
        let byte = try builder.pop_value(at)
        let converted = try emit_u8_case_flip(mut builder, byte, to_upper, at)
        builder.emit(Operation.Ext(ExtOp.make(6u8, byte_type, place.slot, converted.slot)), Scalar.Unit, at)
        let _ = try builder.pop_value(at)
    }
    builder.emit_value(Operation.Unit, DataType.from_scalar(Scalar.Unit), at)
}

fn lower_scalar_method<region r>(mut builder: Builder<region r>, op: u8, recv: Value, arg0_opt: Value?, arg1_opt: Value?, result_ty: DataType?, at: Span): Unit throws LoweringError {
    let sc = try recv.scalar(at)
    if op >= 130u8 && op <= 135u8 {
        // Unsafe unchecked arithmetic: the caller guarantees the result fits, so the wrapping form is exact.
        if op == 133u8 {
            builder.emit(Operation.Integer(sc, 0u128), sc, at)
            let zero = try builder.pop_value(at)
            builder.emit(Operation.WrappingSub(sc, zero.slot, recv.slot), sc, at)
            return
        }
        let present(operand) = arg0_opt else { throw LoweringError.Inconsistent(at) }
        if op == 130u8 { builder.emit(Operation.WrappingAdd(sc, recv.slot, operand.slot), sc, at); return }
        if op == 131u8 { builder.emit(Operation.WrappingSub(sc, recv.slot, operand.slot), sc, at); return }
        if op == 132u8 { builder.emit(Operation.WrappingMul(sc, recv.slot, operand.slot), sc, at); return }
        let amount_sc = try operand.scalar(at)
        let direction = if op == 134u8 { Shift.Left } else { Shift.Right }
        builder.emit(Operation.Shift(direction, sc, amount_sc, recv.slot, operand.slot), sc, at)
        return
    }
    if op == 112u8 || op == 113u8 {
        let int_sc: Scalar = if sc.is(Scalar.F32) { Scalar.U32 } else if sc.is(Scalar.F64) { Scalar.U64 } else { sc }
        let width = int_sc.integer_width()
        let byte_len = (width / 8u32) as usize
        let arr_ty = builder.types.array_data(nylon_types.ScalarArray(Scalar.U8, byte_len))
        var bits = recv
        if sc.is_float() {
            builder.emit(Operation.Ext(ExtOp.make(22u8, DataType.from_scalar(int_sc), recv.slot)), int_sc, at)
            bits = try builder.pop_value(at)
        }
        if op == 113u8 && width > 8u32 {
            builder.emit(Operation.Ext(ExtOp.make(15u8, DataType.from_scalar(int_sc), bits.slot, 0usize, 0usize, 2u8)), int_sc, at)
            bits = try builder.pop_value(at)
        }
        builder.emit_value(Operation.IntegerBigEndianBytes(int_sc, bits.slot), arr_ty, at)
        return
    }
    if op == 50u8 {
        let present(min_v) = arg0_opt else { throw LoweringError.Inconsistent(at) }
        let present(max_v) = arg1_opt else { throw LoweringError.Inconsistent(at) }
        builder.emit(Operation.Compare(Comparison.Greater, sc, min_v.slot, max_v.slot), Scalar.Bool, at)
        let bad_bounds = try builder.pop_value(at)
        let base_vals = builder.values.len()
        let done = builder.continuation(present(DataType.from_scalar(sc)), at)
        let bad_blk = builder.continuation(none, at)
        let go_bad = builder.edge(bad_blk)
        builder.values.push(recv)
        builder.values.push(min_v)
        builder.values.push(max_v)
        let ok_blk = builder.continuation(none, at)
        let go_ok = builder.edge(ok_blk)
        builder.values.truncate(base_vals)
        builder.close(Terminator.Branch(bad_bounds.slot, take go_bad, take go_ok))
        builder.enter(bad_blk)
        let static_text = builder.types.text_data(SliceBacking.Static)
        builder.emit_value(Operation.StaticView(b"min > max in clamp".to_vec(), true), static_text, at)
        let msg = try builder.pop_value(at)
        builder.close(Terminator.Panic(msg.slot))
        builder.enter(ok_blk)
        let c_max = try builder.pop_value(at)
        let c_min = try builder.pop_value(at)
        let c_recv = try builder.pop_value(at)
        builder.emit(Operation.Compare(Comparison.Less, sc, c_recv.slot, c_min.slot), Scalar.Bool, at)
        let lt_min = try builder.pop_value(at)
        builder.values.push(c_min)
        let ret_min = builder.continuation(none, at)
        let gm = builder.edge(ret_min)
        builder.values.truncate(base_vals)
        builder.values.push(c_recv)
        builder.values.push(c_max)
        let chk_max = builder.continuation(none, at)
        let gcm = builder.edge(chk_max)
        builder.values.truncate(base_vals)
        builder.close(Terminator.Branch(lt_min.slot, take gm, take gcm))
        builder.enter(ret_min)
        let jm = builder.edge(done)
        builder.close(Terminator.Jump(take jm))
        builder.enter(chk_max)
        let m_max = try builder.pop_value(at)
        let m_recv = try builder.pop_value(at)
        builder.emit(Operation.Compare(Comparison.Greater, sc, m_recv.slot, m_max.slot), Scalar.Bool, at)
        let gt_max = try builder.pop_value(at)
        builder.values.push(m_max)
        let ret_max = builder.continuation(none, at)
        let gx = builder.edge(ret_max)
        builder.values.truncate(base_vals)
        builder.values.push(m_recv)
        let ret_self = builder.continuation(none, at)
        let gs = builder.edge(ret_self)
        builder.values.truncate(base_vals)
        builder.close(Terminator.Branch(gt_max.slot, take gx, take gs))
        builder.enter(ret_max)
        let jx = builder.edge(done)
        builder.close(Terminator.Jump(take jx))
        builder.enter(ret_self)
        let js = builder.edge(done)
        builder.close(Terminator.Jump(take js))
        builder.enter(done)
        return
    }
    let width = sc.integer_width()
    if width == 0u32 { throw LoweringError.Inconsistent(at) }
    let signed = sc.is_signed()
    let full_mask = sc.integer_mask()
    let sign_bit = 1u128 << (width - 1u32)
    let signed_max = sign_bit - 1u128
    if op == 144u8 {
        builder.emit(Operation.Ext(ExtOp.make(15u8, DataType.from_scalar(sc), recv.slot, 0usize, 0usize, 1u8)), Scalar.U32, at)
        let leading = try builder.pop_value(at)
        builder.emit(Operation.Integer(Scalar.U32, width as u128), Scalar.U32, at)
        let total = try builder.pop_value(at)
        builder.emit(Operation.Arithmetic(Arithmetic.Subtract, Scalar.U32, total.slot, leading.slot), Scalar.U32, at)
        return
    }
    if op == 147u8 || op == 148u8 {
        try emit_set_bit_index(mut builder, sc, recv, op == 148u8, at)
        return
    }
    if op == 0u8 {
        builder.emit(Operation.Ext(ExtOp.make(15u8, DataType.from_scalar(sc), recv.slot, 0usize, 0usize, 0u8)), Scalar.U32, at)
        let ones = try builder.pop_value(at)
        builder.emit(Operation.Integer(Scalar.U32, width as u128), Scalar.U32, at)
        let w32 = try builder.pop_value(at)
        builder.emit(Operation.Arithmetic(Arithmetic.Subtract, Scalar.U32, w32.slot, ones.slot), Scalar.U32, at)
        return
    }
    if op == 1u8 || op == 2u8 {
        builder.emit(Operation.Integer(sc, sc.integer_mask()), sc, at)
        let mask = try builder.pop_value(at)
        builder.emit(Operation.Bitwise(Bitwise.Xor, sc, recv.slot, mask.slot), sc, at)
        let inv = try builder.pop_value(at)
        if op == 1u8 {
            builder.emit(Operation.Ext(ExtOp.make(15u8, DataType.from_scalar(sc), inv.slot, 0usize, 0usize, 1u8)), Scalar.U32, at)
        } else {
            builder.emit(Operation.TrailingZeros(sc, inv.slot), Scalar.U32, at)
        }
        return
    }
    if op == 3u8 || op == 20u8 {
        try emit_ilog2(mut builder, sc, recv, op == 20u8, at)
        return
    }
    if op == 4u8 || op == 21u8 {
        builder.emit(Operation.Integer(sc, 10u128), sc, at)
        let ten = try builder.pop_value(at)
        try emit_ilog_base(mut builder, sc, recv, ten, op == 21u8, at)
        return
    }
    if op == 5u8 {
        if signed {
            builder.emit(Operation.Integer(sc, 0u128), sc, at)
            let zero = try builder.pop_value(at)
            builder.emit(Operation.Compare(Comparison.Less, sc, recv.slot, zero.slot), Scalar.Bool, at)
        } else {
            builder.emit(Operation.Boolean(false), Scalar.Bool, at)
        }
        return
    }
    if op == 6u8 {
        builder.emit(Operation.Integer(sc, 0u128), sc, at)
        let zero = try builder.pop_value(at)
        builder.emit(Operation.Compare(Comparison.Greater, sc, recv.slot, zero.slot), Scalar.Bool, at)
        return
    }
    if op == 7u8 {
        builder.emit(Operation.Integer(sc, 0u128), sc, at)
        let zero = try builder.pop_value(at)
        builder.emit(Operation.Integer(sc, 1u128), sc, at)
        let one = try builder.pop_value(at)
        builder.emit(Operation.Compare(Comparison.Greater, sc, recv.slot, zero.slot), Scalar.Bool, at)
        let gt0 = try builder.pop_value(at)
        builder.emit(Operation.WrappingSub(sc, recv.slot, one.slot), sc, at)
        let xm1 = try builder.pop_value(at)
        builder.emit(Operation.Bitwise(Bitwise.And, sc, recv.slot, xm1.slot), sc, at)
        let masked = try builder.pop_value(at)
        builder.emit(Operation.Compare(Comparison.Equal, sc, masked.slot, zero.slot), Scalar.Bool, at)
        let zero_bits = try builder.pop_value(at)
        builder.emit(Operation.Bitwise(Bitwise.And, Scalar.Bool, gt0.slot, zero_bits.slot), Scalar.Bool, at)
        return
    }
    if op == 8u8 {
        builder.emit(Operation.Integer(sc, 0u128), sc, at)
        let zero = try builder.pop_value(at)
        builder.emit(Operation.Compare(Comparison.Greater, sc, recv.slot, zero.slot), Scalar.Bool, at)
        let is_pos = try builder.pop_value(at)
        let base_vals = builder.values.len()
        let done = builder.continuation(present(DataType.from_scalar(sc)), at)
        let pos_b = builder.continuation(none, at)
        let gp = builder.edge(pos_b)
        builder.values.push(recv)
        let non_pos_b = builder.continuation(none, at)
        let gnp = builder.edge(non_pos_b)
        builder.values.truncate(base_vals)
        builder.close(Terminator.Branch(is_pos.slot, take gp, take gnp))
        builder.enter(pos_b)
        builder.emit(Operation.Integer(sc, 1u128), sc, at)
        let jp = builder.edge(done)
        builder.close(Terminator.Jump(take jp))
        builder.enter(non_pos_b)
        let np_r = try builder.pop_value(at)
        if signed {
            builder.emit(Operation.Integer(sc, 0u128), sc, at)
            let z2 = try builder.pop_value(at)
            builder.emit(Operation.Compare(Comparison.Less, sc, np_r.slot, z2.slot), Scalar.Bool, at)
            let is_neg = try builder.pop_value(at)
            let neg_b = builder.continuation(none, at)
            let zero_b = builder.continuation(none, at)
            let gn = builder.edge(neg_b)
            let gz = builder.edge(zero_b)
            builder.close(Terminator.Branch(is_neg.slot, take gn, take gz))
            builder.enter(neg_b)
            builder.emit(Operation.Integer(sc, sc.integer_mask()), sc, at)
            let jn = builder.edge(done)
            builder.close(Terminator.Jump(take jn))
            builder.enter(zero_b)
            builder.emit(Operation.Integer(sc, 0u128), sc, at)
            let jz = builder.edge(done)
            builder.close(Terminator.Jump(take jz))
        } else {
            builder.emit(Operation.Integer(sc, 0u128), sc, at)
            let jz = builder.edge(done)
            builder.close(Terminator.Jump(take jz))
        }
        builder.enter(done)
        return
    }
    if op == 9u8 || op == 10u8 || op == 11u8 || op == 14u8 {
        if !signed {
            if op == 14u8 {
                let u_sc = unsigned_counterpart(sc)
                if !u_sc.is(sc) { builder.emit(Operation.Cast(sc, u_sc, recv.slot), u_sc, at) }
                else { builder.values.push(recv) }
            } else {
                builder.values.push(recv)
            }
            return
        }
        builder.emit(Operation.Integer(sc, 0u128), sc, at)
        let zero = try builder.pop_value(at)
        builder.emit(Operation.Compare(Comparison.Less, sc, recv.slot, zero.slot), Scalar.Bool, at)
        let is_neg = try builder.pop_value(at)
        let out_sc = if op == 14u8 { unsigned_counterpart(sc) } else { sc }
        let base_vals = builder.values.len()
        let done = builder.continuation(present(DataType.from_scalar(out_sc)), at)
        builder.values.push(recv)
        let neg_b = builder.continuation(none, at)
        let pos_b = builder.continuation(none, at)
        let gn = builder.edge(neg_b)
        let gp = builder.edge(pos_b)
        builder.values.truncate(base_vals)
        builder.close(Terminator.Branch(is_neg.slot, take gn, take gp))
        builder.enter(neg_b)
        let nr = try builder.pop_value(at)
        if op == 9u8 {
            builder.emit(Operation.Integer(sc, 0u128), sc, at)
            let z_n = try builder.pop_value(at)
            builder.emit(Operation.Arithmetic(Arithmetic.Subtract, sc, z_n.slot, nr.slot), sc, at)
        } else if op == 10u8 {
            builder.emit(Operation.Integer(sc, scalar_min_bits(sc)), sc, at)
            let min_v = try builder.pop_value(at)
            builder.emit(Operation.Compare(Comparison.Equal, sc, nr.slot, min_v.slot), Scalar.Bool, at)
            let is_min = try builder.pop_value(at)
            let sat_b = builder.continuation(none, at)
            let gs = builder.edge(sat_b)
            builder.values.push(nr)
            let sub_b = builder.continuation(none, at)
            let gsub = builder.edge(sub_b)
            builder.values.truncate(base_vals)
            builder.close(Terminator.Branch(is_min.slot, take gs, take gsub))
            builder.enter(sat_b)
            builder.emit(Operation.Integer(sc, scalar_max_bits(sc)), sc, at)
            let js = builder.edge(done)
            builder.close(Terminator.Jump(take js))
            builder.enter(sub_b)
            let sr = try builder.pop_value(at)
            builder.emit(Operation.Integer(sc, 0u128), sc, at)
            let z_s = try builder.pop_value(at)
            builder.emit(Operation.WrappingSub(sc, z_s.slot, sr.slot), sc, at)
        } else {
            builder.emit(Operation.Integer(sc, 0u128), sc, at)
            let z_w = try builder.pop_value(at)
            builder.emit(Operation.WrappingSub(sc, z_w.slot, nr.slot), sc, at)
            if op == 14u8 {
                let wr = try builder.pop_value(at)
                builder.emit(Operation.Cast(sc, out_sc, wr.slot), out_sc, at)
            }
        }
        let jn = builder.edge(done)
        builder.close(Terminator.Jump(take jn))
        builder.enter(pos_b)
        let pr = try builder.pop_value(at)
        if op == 14u8 {
            builder.emit(Operation.Cast(sc, out_sc, pr.slot), out_sc, at)
        } else {
            builder.values.push(pr)
        }
        let jp = builder.edge(done)
        builder.close(Terminator.Jump(take jp))
        builder.enter(done)
        return
    }
    if op == 12u8 {
        if !signed {
            builder.emit(Operation.Integer(sc, 0u128), sc, at)
            return
        }
        builder.emit(Operation.Integer(sc, scalar_min_bits(sc)), sc, at)
        let min_v = try builder.pop_value(at)
        builder.emit(Operation.Compare(Comparison.Equal, sc, recv.slot, min_v.slot), Scalar.Bool, at)
        let is_min = try builder.pop_value(at)
        let base_vals = builder.values.len()
        let done = builder.continuation(present(DataType.from_scalar(sc)), at)
        let sat_b = builder.continuation(none, at)
        let gs = builder.edge(sat_b)
        builder.values.push(recv)
        let sub_b = builder.continuation(none, at)
        let gsub = builder.edge(sub_b)
        builder.values.truncate(base_vals)
        builder.close(Terminator.Branch(is_min.slot, take gs, take gsub))
        builder.enter(sat_b)
        builder.emit(Operation.Integer(sc, scalar_max_bits(sc)), sc, at)
        let js = builder.edge(done)
        builder.close(Terminator.Jump(take js))
        builder.enter(sub_b)
        let sr = try builder.pop_value(at)
        builder.emit(Operation.Integer(sc, 0u128), sc, at)
        let z_s = try builder.pop_value(at)
        builder.emit(Operation.WrappingSub(sc, z_s.slot, sr.slot), sc, at)
        let jn = builder.edge(done)
        builder.close(Terminator.Jump(take jn))
        builder.enter(done)
        return
    }
    if op == 13u8 || op == 19u8 {
        let is_chk = op == 19u8
        let res_ty = if is_chk { builder.types.optional_data(CopyPayload.Scalar(sc)) } else { DataType.from_scalar(sc) }
        builder.emit(Operation.Integer(sc, 1u128), sc, at)
        let one = try builder.pop_value(at)
        builder.emit(Operation.Compare(Comparison.LessEqual, sc, recv.slot, one.slot), Scalar.Bool, at)
        let le_one = try builder.pop_value(at)
        let base_vals = builder.values.len()
        let done = builder.continuation(present(res_ty), at)
        let one_blk = builder.continuation(none, at)
        let go_one = builder.edge(one_blk)
        builder.values.push(recv)
        let gt_blk = builder.continuation(none, at)
        let go_gt = builder.edge(gt_blk)
        builder.values.truncate(base_vals)
        builder.close(Terminator.Branch(le_one.slot, take go_one, take go_gt))
        builder.enter(one_blk)
        builder.emit(Operation.Integer(sc, 1u128), sc, at)
        let o1 = try builder.pop_value(at)
        if is_chk { builder.emit_value(Operation.ConstructOptional(CopyPayload.Scalar(sc), present(o1.slot)), res_ty, at) }
        else { builder.values.push(o1) }
        let j1 = builder.edge(done)
        builder.close(Terminator.Jump(take j1))
        builder.enter(gt_blk)
        let gr = try builder.pop_value(at)
        builder.emit(Operation.Integer(sc, 1u128), sc, at)
        let one_g = try builder.pop_value(at)
        builder.emit(Operation.WrappingSub(sc, gr.slot, one_g.slot), sc, at)
        let xm1 = try builder.pop_value(at)
        builder.emit(Operation.Ext(ExtOp.make(15u8, DataType.from_scalar(sc), xm1.slot, 0usize, 0usize, 1u8)), Scalar.U32, at)
        let lz = try builder.pop_value(at)
        builder.emit(Operation.Integer(Scalar.U32, 0u128), Scalar.U32, at)
        let z32 = try builder.pop_value(at)
        builder.emit(Operation.Compare(Comparison.Equal, Scalar.U32, lz.slot, z32.slot), Scalar.Bool, at)
        let ovf = try builder.pop_value(at)
        let ovf_blk = builder.continuation(none, at)
        let go_ovf = builder.edge(ovf_blk)
        builder.values.push(lz)
        let ok_blk = builder.continuation(none, at)
        let go_ok = builder.edge(ok_blk)
        builder.values.truncate(base_vals)
        builder.close(Terminator.Branch(ovf.slot, take go_ovf, take go_ok))
        builder.enter(ovf_blk)
        if is_chk {
            builder.emit_value(Operation.ConstructOptional(CopyPayload.Scalar(sc), none), res_ty, at)
            let jo = builder.edge(done)
            builder.close(Terminator.Jump(take jo))
        } else {
            let static_text = builder.types.text_data(SliceBacking.Static)
            builder.emit_value(Operation.StaticView(b"next_power_of_two overflow".to_vec(), true), static_text, at)
            let msg = try builder.pop_value(at)
            builder.close(Terminator.Panic(msg.slot))
        }
        builder.enter(ok_blk)
        let ok_lz = try builder.pop_value(at)
        builder.emit(Operation.Integer(Scalar.U32, width as u128), Scalar.U32, at)
        let w32 = try builder.pop_value(at)
        builder.emit(Operation.Arithmetic(Arithmetic.Subtract, Scalar.U32, w32.slot, ok_lz.slot), Scalar.U32, at)
        let sh = try builder.pop_value(at)
        builder.emit(Operation.Integer(sc, 1u128), sc, at)
        let one_s = try builder.pop_value(at)
        builder.emit(Operation.Shift(Shift.Left, sc, Scalar.U32, one_s.slot, sh.slot), sc, at)
        let p2 = try builder.pop_value(at)
        if is_chk { builder.emit_value(Operation.ConstructOptional(CopyPayload.Scalar(sc), present(p2.slot)), res_ty, at) }
        else { builder.values.push(p2) }
        let j2 = builder.edge(done)
        builder.close(Terminator.Jump(take j2))
        builder.enter(done)
        return
    }
    if op == 15u8 {
        builder.emit(Operation.Integer(sc, 0u128), sc, at)
        let zero = try builder.pop_value(at)
        builder.emit(Operation.WrappingSub(sc, zero.slot, recv.slot), sc, at)
        let neg = try builder.pop_value(at)
        builder.emit(Operation.Bitwise(Bitwise.And, sc, recv.slot, neg.slot), sc, at)
        return
    }
    if op == 16u8 {
        builder.emit(Operation.Integer(sc, 0u128), sc, at)
        let zero = try builder.pop_value(at)
        builder.emit(Operation.Compare(Comparison.Equal, sc, recv.slot, zero.slot), Scalar.Bool, at)
        let is_z = try builder.pop_value(at)
        let base_vals = builder.values.len()
        let done = builder.continuation(present(DataType.from_scalar(sc)), at)
        let z_blk = builder.continuation(none, at)
        let gz = builder.edge(z_blk)
        builder.values.push(recv)
        let nz_blk = builder.continuation(none, at)
        let gnz = builder.edge(nz_blk)
        builder.values.truncate(base_vals)
        builder.close(Terminator.Branch(is_z.slot, take gz, take gnz))
        builder.enter(z_blk)
        builder.emit(Operation.Integer(sc, 0u128), sc, at)
        let jz = builder.edge(done)
        builder.close(Terminator.Jump(take jz))
        builder.enter(nz_blk)
        let nzr = try builder.pop_value(at)
        builder.emit(Operation.Ext(ExtOp.make(15u8, DataType.from_scalar(sc), nzr.slot, 0usize, 0usize, 1u8)), Scalar.U32, at)
        let lz = try builder.pop_value(at)
        let u_sc = unsigned_counterpart(sc)
        builder.emit(Operation.Integer(u_sc, 1u128 << (width - 1u32)), u_sc, at)
        let msb = try builder.pop_value(at)
        builder.emit(Operation.Shift(Shift.Right, u_sc, Scalar.U32, msb.slot, lz.slot), u_sc, at)
        let hi_u = try builder.pop_value(at)
        if !u_sc.is(sc) { builder.emit(Operation.Cast(u_sc, sc, hi_u.slot), sc, at) }
        else { builder.values.push(hi_u) }
        let jnz = builder.edge(done)
        builder.close(Terminator.Jump(take jnz))
        builder.enter(done)
        return
    }
    if op == 17u8 || op == 18u8 {
        let res_ty = builder.types.optional_data(CopyPayload.Scalar(sc))
        if !signed {
            if op == 18u8 {
                builder.emit_value(Operation.ConstructOptional(CopyPayload.Scalar(sc), present(recv.slot)), res_ty, at)
                return
            }
            builder.emit(Operation.Integer(sc, 0u128), sc, at)
            let zero = try builder.pop_value(at)
            builder.emit(Operation.Compare(Comparison.Equal, sc, recv.slot, zero.slot), Scalar.Bool, at)
            let is_z = try builder.pop_value(at)
            let done = builder.continuation(present(res_ty), at)
            let ok_b = builder.continuation(none, at)
            let bad_b = builder.continuation(none, at)
            let go_ok = builder.edge(ok_b)
            let go_bad = builder.edge(bad_b)
            builder.close(Terminator.Branch(is_z.slot, take go_ok, take go_bad))
            builder.enter(ok_b)
            builder.emit(Operation.Integer(sc, 0u128), sc, at)
            let z2 = try builder.pop_value(at)
            builder.emit_value(Operation.ConstructOptional(CopyPayload.Scalar(sc), present(z2.slot)), res_ty, at)
            let j1 = builder.edge(done)
            builder.close(Terminator.Jump(take j1))
            builder.enter(bad_b)
            builder.emit_value(Operation.ConstructOptional(CopyPayload.Scalar(sc), none), res_ty, at)
            let j2 = builder.edge(done)
            builder.close(Terminator.Jump(take j2))
            builder.enter(done)
            return
        }
        builder.emit(Operation.Integer(sc, scalar_min_bits(sc)), sc, at)
        let min_v = try builder.pop_value(at)
        builder.emit(Operation.Compare(Comparison.Equal, sc, recv.slot, min_v.slot), Scalar.Bool, at)
        let is_min = try builder.pop_value(at)
        let base_vals = builder.values.len()
        let done = builder.continuation(present(res_ty), at)
        let bad_b = builder.continuation(none, at)
        let go_bad = builder.edge(bad_b)
        builder.values.push(recv)
        let ok_b = builder.continuation(none, at)
        let go_ok = builder.edge(ok_b)
        builder.values.truncate(base_vals)
        builder.close(Terminator.Branch(is_min.slot, take go_bad, take go_ok))
        builder.enter(bad_b)
        builder.emit_value(Operation.ConstructOptional(CopyPayload.Scalar(sc), none), res_ty, at)
        let j_bad = builder.edge(done)
        builder.close(Terminator.Jump(take j_bad))
        builder.enter(ok_b)
        let ok_r = try builder.pop_value(at)
        if op == 17u8 {
            builder.emit(Operation.Integer(sc, 0u128), sc, at)
            let z_s = try builder.pop_value(at)
            builder.emit(Operation.WrappingSub(sc, z_s.slot, ok_r.slot), sc, at)
            let neg_v = try builder.pop_value(at)
            builder.emit_value(Operation.ConstructOptional(CopyPayload.Scalar(sc), present(neg_v.slot)), res_ty, at)
            let j_ok = builder.edge(done)
            builder.close(Terminator.Jump(take j_ok))
        } else {
            builder.emit(Operation.Integer(sc, 0u128), sc, at)
            let z_a = try builder.pop_value(at)
            builder.emit(Operation.Compare(Comparison.Less, sc, ok_r.slot, z_a.slot), Scalar.Bool, at)
            let r_neg = try builder.pop_value(at)
            builder.values.push(ok_r)
            let neg_b = builder.continuation(none, at)
            let pos_b = builder.continuation(none, at)
            let gn = builder.edge(neg_b)
            let gp = builder.edge(pos_b)
            builder.values.truncate(base_vals)
            builder.close(Terminator.Branch(r_neg.slot, take gn, take gp))
            builder.enter(neg_b)
            let nr = try builder.pop_value(at)
            builder.emit(Operation.Integer(sc, 0u128), sc, at)
            let z_n = try builder.pop_value(at)
            builder.emit(Operation.WrappingSub(sc, z_n.slot, nr.slot), sc, at)
            let abs_n = try builder.pop_value(at)
            builder.emit_value(Operation.ConstructOptional(CopyPayload.Scalar(sc), present(abs_n.slot)), res_ty, at)
            let jn = builder.edge(done)
            builder.close(Terminator.Jump(take jn))
            builder.enter(pos_b)
            let pr = try builder.pop_value(at)
            builder.emit_value(Operation.ConstructOptional(CopyPayload.Scalar(sc), present(pr.slot)), res_ty, at)
            let jp = builder.edge(done)
            builder.close(Terminator.Jump(take jp))
        }
        builder.enter(done)
        return
    }
    if op == 51u8 {
        builder.emit(Operation.Cast(sc, unsigned_counterpart(sc), recv.slot), unsigned_counterpart(sc), at)
        return
    }
    if op == 52u8 {
        builder.emit(Operation.Cast(sc, signed_counterpart(sc), recv.slot), signed_counterpart(sc), at)
        return
    }
    if op == 65u8 {
        try lower_scalar_method(mut builder, 17u8, recv, none, none, none, at)
        let opt = try builder.pop_value(at)
        try unwrap_scalar_or_panic(mut builder, sc, opt, at)
        return
    }
    if op == 66u8 {
        try lower_scalar_method(mut builder, 18u8, recv, none, none, none, at)
        let opt = try builder.pop_value(at)
        try unwrap_scalar_or_panic(mut builder, sc, opt, at)
        return
    }
    if op == 79u8 || op == 80u8 {
        let is_opt = op == 80u8
        let res_ty = if is_opt { builder.types.optional_data(CopyPayload.Scalar(sc)) } else { DataType.from_scalar(sc) }
        let u_sc = unsigned_counterpart(sc)
        let base_vals = builder.values.len()
        let done = builder.continuation(present(res_ty), at)
        var non_neg_val = recv
        if sc.is_signed() {
            builder.emit(Operation.Integer(sc, 0u128), sc, at)
            let z = try builder.pop_value(at)
            builder.emit(Operation.Compare(Comparison.Less, sc, recv.slot, z.slot), Scalar.Bool, at)
            let is_neg = try builder.pop_value(at)
            let neg_b = builder.continuation(none, at)
            let go_neg = builder.edge(neg_b)
            builder.values.push(recv)
            let pos_b = builder.continuation(none, at)
            let go_pos = builder.edge(pos_b)
            builder.values.truncate(base_vals)
            builder.close(Terminator.Branch(is_neg.slot, take go_neg, take go_pos))
            builder.enter(neg_b)
            if is_opt {
                builder.emit_value(Operation.ConstructOptional(CopyPayload.Scalar(sc), none), res_ty, at)
                let jn = builder.edge(done)
                builder.close(Terminator.Jump(take jn))
            } else {
                let static_text = builder.types.text_data(SliceBacking.Static)
                builder.emit_value(Operation.StaticView(b"argument of integer square root cannot be negative".to_vec(), true), static_text, at)
                let msg = try builder.pop_value(at)
                builder.close(Terminator.Panic(msg.slot))
            }
            builder.enter(pos_b)
            non_neg_val = try builder.pop_value(at)
        }
        let u_val = if sc.is_signed() {
            builder.emit(Operation.Cast(sc, u_sc, non_neg_val.slot), u_sc, at)
            try builder.pop_value(at)
        } else { non_neg_val }
        let u_val_slot = u_val.slot
        builder.emit(Operation.Integer(u_sc, 1u128), u_sc, at)
        let one_u = try builder.pop_value(at)
        builder.emit(Operation.Compare(Comparison.LessEqual, u_sc, u_val_slot, one_u.slot), Scalar.Bool, at)
        let small = try builder.pop_value(at)
        builder.values.push(Value(u_val_slot, DataType.from_scalar(u_sc), none))
        let small_b = builder.continuation(none, at)
        let go_sm = builder.edge(small_b)
        builder.values.truncate(base_vals)
        builder.values.push(Value(u_val_slot, DataType.from_scalar(u_sc), none))
        let big_b = builder.continuation(none, at)
        let go_bg = builder.edge(big_b)
        builder.values.truncate(base_vals)
        builder.close(Terminator.Branch(small.slot, take go_sm, take go_bg))
        builder.enter(small_b)
        let su = try builder.pop_value(at)
        let s_ans = if sc.is_signed() {
            builder.emit(Operation.Cast(u_sc, sc, su.slot), sc, at)
            try builder.pop_value(at)
        } else { su }
        if is_opt { builder.emit_value(Operation.ConstructOptional(CopyPayload.Scalar(sc), present(s_ans.slot)), res_ty, at) }
        else { builder.values.push(s_ans) }
        let js = builder.edge(done)
        builder.close(Terminator.Jump(take js))
        builder.enter(big_b)
        let bu = try builder.pop_value(at)
        builder.emit(Operation.Ext(ExtOp.make(15u8, DataType.from_scalar(u_sc), bu.slot, 0usize, 0usize, 1u8)), Scalar.U32, at)
        let lz = try builder.pop_value(at)
        builder.emit(Operation.Integer(Scalar.U32, (width + 1u32) as u128), Scalar.U32, at)
        let wp1 = try builder.pop_value(at)
        builder.emit(Operation.WrappingSub(Scalar.U32, wp1.slot, lz.slot), Scalar.U32, at)
        let bp1 = try builder.pop_value(at)
        builder.emit(Operation.Integer(Scalar.U32, 1u128), Scalar.U32, at)
        let sh1 = try builder.pop_value(at)
        builder.emit(Operation.Shift(Shift.Right, Scalar.U32, Scalar.U32, bp1.slot, sh1.slot), Scalar.U32, at)
        let init_sh = try builder.pop_value(at)
        builder.emit(Operation.Integer(u_sc, 1u128), u_sc, at)
        let u1 = try builder.pop_value(at)
        builder.emit(Operation.Shift(Shift.Left, u_sc, Scalar.U32, u1.slot, init_sh.slot), u_sc, at)
        let x0 = try builder.pop_value(at)
        builder.values.push(bu)
        builder.values.push(x0)
        let loop_hdr = builder.continuation(none, at)
        let enter_lp = builder.edge(loop_hdr)
        builder.values.truncate(base_vals)
        builder.close(Terminator.Jump(take enter_lp))
        builder.enter(loop_hdr)
        let cur_x = try builder.pop_value(at)
        let cur_u = try builder.pop_value(at)
        builder.emit(Operation.Arithmetic(Arithmetic.Divide, u_sc, cur_u.slot, cur_x.slot), u_sc, at)
        let q = try builder.pop_value(at)
        builder.emit(Operation.WrappingAdd(u_sc, cur_x.slot, q.slot), u_sc, at)
        let sum_xq = try builder.pop_value(at)
        builder.emit(Operation.Integer(Scalar.U32, 1u128), Scalar.U32, at)
        let shr1 = try builder.pop_value(at)
        builder.emit(Operation.Shift(Shift.Right, u_sc, Scalar.U32, sum_xq.slot, shr1.slot), u_sc, at)
        let nxt = try builder.pop_value(at)
        builder.emit(Operation.Compare(Comparison.Less, u_sc, nxt.slot, cur_x.slot), Scalar.Bool, at)
        let cont = try builder.pop_value(at)
        builder.values.push(cur_u)
        builder.values.push(nxt)
        let step_e = builder.edge(loop_hdr)
        builder.values.truncate(base_vals)
        builder.values.push(cur_x)
        let fin_b = builder.continuation(none, at)
        let fin_e = builder.edge(fin_b)
        builder.values.truncate(base_vals)
        builder.close(Terminator.Branch(cont.slot, take step_e, take fin_e))
        builder.enter(fin_b)
        let fx = try builder.pop_value(at)
        let f_ans = if sc.is_signed() {
            builder.emit(Operation.Cast(u_sc, sc, fx.slot), sc, at)
            try builder.pop_value(at)
        } else { fx }
        if is_opt { builder.emit_value(Operation.ConstructOptional(CopyPayload.Scalar(sc), present(f_ans.slot)), res_ty, at) }
        else { builder.values.push(f_ans) }
        let jf = builder.edge(done)
        builder.close(Terminator.Jump(take jf))
        builder.enter(done)
        return
    }
    if op >= 81u8 && op <= 93u8 {
        if op == 81u8 {
            builder.emit(Operation.Integer(Scalar.U8, 127u128), Scalar.U8, at)
            let mx = try builder.pop_value(at)
            builder.emit(Operation.Compare(Comparison.LessEqual, Scalar.U8, recv.slot, mx.slot), Scalar.Bool, at)
            return
        }
        if op == 82u8 {
            builder.emit(Operation.Integer(Scalar.U8, 9u128), Scalar.U8, at)
            let c9 = try builder.pop_value(at)
            builder.emit(Operation.Compare(Comparison.Equal, Scalar.U8, recv.slot, c9.slot), Scalar.Bool, at)
            let r0 = try builder.pop_value(at)
            builder.emit(Operation.Integer(Scalar.U8, 10u128), Scalar.U8, at)
            let c10 = try builder.pop_value(at)
            builder.emit(Operation.Compare(Comparison.Equal, Scalar.U8, recv.slot, c10.slot), Scalar.Bool, at)
            let r1 = try builder.pop_value(at)
            builder.emit(Operation.Bitwise(nylon_ir.Bitwise.Or, Scalar.Bool, r0.slot, r1.slot), Scalar.Bool, at)
            let a01 = try builder.pop_value(at)
            builder.emit(Operation.Integer(Scalar.U8, 12u128), Scalar.U8, at)
            let c12 = try builder.pop_value(at)
            builder.emit(Operation.Compare(Comparison.Equal, Scalar.U8, recv.slot, c12.slot), Scalar.Bool, at)
            let r2 = try builder.pop_value(at)
            builder.emit(Operation.Bitwise(nylon_ir.Bitwise.Or, Scalar.Bool, a01.slot, r2.slot), Scalar.Bool, at)
            let a02 = try builder.pop_value(at)
            builder.emit(Operation.Integer(Scalar.U8, 13u128), Scalar.U8, at)
            let c13 = try builder.pop_value(at)
            builder.emit(Operation.Compare(Comparison.Equal, Scalar.U8, recv.slot, c13.slot), Scalar.Bool, at)
            let r3 = try builder.pop_value(at)
            builder.emit(Operation.Bitwise(nylon_ir.Bitwise.Or, Scalar.Bool, a02.slot, r3.slot), Scalar.Bool, at)
            let a03 = try builder.pop_value(at)
            builder.emit(Operation.Integer(Scalar.U8, 32u128), Scalar.U8, at)
            let c32 = try builder.pop_value(at)
            builder.emit(Operation.Compare(Comparison.Equal, Scalar.U8, recv.slot, c32.slot), Scalar.Bool, at)
            let r4 = try builder.pop_value(at)
            builder.emit(Operation.Bitwise(nylon_ir.Bitwise.Or, Scalar.Bool, a03.slot, r4.slot), Scalar.Bool, at)
            return
        }
        if op == 83u8 {
            let up = try emit_u8_in_range(mut builder, recv, 65u128, 90u128, at)
            let lo = try emit_u8_in_range(mut builder, recv, 97u128, 122u128, at)
            builder.emit(Operation.Bitwise(nylon_ir.Bitwise.Or, Scalar.Bool, up.slot, lo.slot), Scalar.Bool, at)
            return
        }
        if op == 84u8 {
            let r = try emit_u8_in_range(mut builder, recv, 65u128, 90u128, at)
            builder.values.push(r)
            return
        }
        if op == 85u8 {
            let r = try emit_u8_in_range(mut builder, recv, 97u128, 122u128, at)
            builder.values.push(r)
            return
        }
        if op == 86u8 {
            let r = try emit_u8_in_range(mut builder, recv, 48u128, 57u128, at)
            builder.values.push(r)
            return
        }
        if op == 87u8 {
            let d = try emit_u8_in_range(mut builder, recv, 48u128, 57u128, at)
            let up = try emit_u8_in_range(mut builder, recv, 65u128, 90u128, at)
            let lo = try emit_u8_in_range(mut builder, recv, 97u128, 122u128, at)
            builder.emit(Operation.Bitwise(nylon_ir.Bitwise.Or, Scalar.Bool, d.slot, up.slot), Scalar.Bool, at)
            let du = try builder.pop_value(at)
            builder.emit(Operation.Bitwise(nylon_ir.Bitwise.Or, Scalar.Bool, du.slot, lo.slot), Scalar.Bool, at)
            return
        }
        if op == 88u8 {
            let d = try emit_u8_in_range(mut builder, recv, 48u128, 57u128, at)
            let up = try emit_u8_in_range(mut builder, recv, 65u128, 70u128, at)
            let lo = try emit_u8_in_range(mut builder, recv, 97u128, 102u128, at)
            builder.emit(Operation.Bitwise(nylon_ir.Bitwise.Or, Scalar.Bool, d.slot, up.slot), Scalar.Bool, at)
            let du = try builder.pop_value(at)
            builder.emit(Operation.Bitwise(nylon_ir.Bitwise.Or, Scalar.Bool, du.slot, lo.slot), Scalar.Bool, at)
            return
        }
        if op == 89u8 {
            builder.emit(Operation.Integer(Scalar.U8, 31u128), Scalar.U8, at)
            let c31 = try builder.pop_value(at)
            builder.emit(Operation.Compare(Comparison.LessEqual, Scalar.U8, recv.slot, c31.slot), Scalar.Bool, at)
            let low = try builder.pop_value(at)
            builder.emit(Operation.Integer(Scalar.U8, 127u128), Scalar.U8, at)
            let c127 = try builder.pop_value(at)
            builder.emit(Operation.Compare(Comparison.Equal, Scalar.U8, recv.slot, c127.slot), Scalar.Bool, at)
            let del = try builder.pop_value(at)
            builder.emit(Operation.Bitwise(nylon_ir.Bitwise.Or, Scalar.Bool, low.slot, del.slot), Scalar.Bool, at)
            return
        }
        if op == 90u8 {
            let r = try emit_u8_in_range(mut builder, recv, 33u128, 126u128, at)
            builder.values.push(r)
            return
        }
        if op == 91u8 {
            let r0 = try emit_u8_in_range(mut builder, recv, 33u128, 47u128, at)
            let r1 = try emit_u8_in_range(mut builder, recv, 58u128, 64u128, at)
            let r2 = try emit_u8_in_range(mut builder, recv, 91u128, 96u128, at)
            let r3 = try emit_u8_in_range(mut builder, recv, 123u128, 126u128, at)
            builder.emit(Operation.Bitwise(nylon_ir.Bitwise.Or, Scalar.Bool, r0.slot, r1.slot), Scalar.Bool, at)
            let a = try builder.pop_value(at)
            builder.emit(Operation.Bitwise(nylon_ir.Bitwise.Or, Scalar.Bool, r2.slot, r3.slot), Scalar.Bool, at)
            let b = try builder.pop_value(at)
            builder.emit(Operation.Bitwise(nylon_ir.Bitwise.Or, Scalar.Bool, a.slot, b.slot), Scalar.Bool, at)
            return
        }
        if op == 92u8 || op == 93u8 {
            let r = try emit_u8_to_ascii_case(mut builder, recv, op == 92u8, at)
            builder.values.push(r)
            return
        }
    }
    if op == 100u8 || op == 101u8 {
        let present(rt) = result_ty else { throw LoweringError.Inconsistent(at) }
        let present(tuple_id) = builder.types.product_of(rt) else { throw LoweringError.Inconsistent(at) }
        let tup_ty = builder.types.product_data(tuple_id)
        if op == 100u8 {
            builder.emit(Operation.Integer(sc, 0u128), sc, at)
            let z = try builder.pop_value(at)
            builder.emit(Operation.WrappingSub(sc, z.slot, recv.slot), sc, at)
            let neg_v = try builder.pop_value(at)
            let ovf = if sc.is_signed() {
                builder.emit(Operation.Integer(sc, sign_bit), sc, at)
                let mn = try builder.pop_value(at)
                builder.emit(Operation.Compare(Comparison.Equal, sc, recv.slot, mn.slot), Scalar.Bool, at)
                try builder.pop_value(at)
            } else {
                builder.emit(Operation.Compare(Comparison.NotEqual, sc, recv.slot, z.slot), Scalar.Bool, at)
                try builder.pop_value(at)
            }
            builder.emit_value(Operation.Construct(tuple_id, alloc.vec.from_array([neg_v.slot, ovf.slot])), tup_ty, at)
            return
        }
        try lower_scalar_method(mut builder, 11u8, recv, none, none, none, at)
        let wabs = try builder.pop_value(at)
        builder.emit(Operation.Integer(sc, sign_bit), sc, at)
        let mn = try builder.pop_value(at)
        builder.emit(Operation.Compare(Comparison.Equal, sc, recv.slot, mn.slot), Scalar.Bool, at)
        let ovf = try builder.pop_value(at)
        builder.emit_value(Operation.Construct(tuple_id, alloc.vec.from_array([wabs.slot, ovf.slot])), tup_ty, at)
        return
    }
    let present(arg0) = arg0_opt else { throw LoweringError.Inconsistent(at) }
    if op == 141u8 {
        let arg_sc = try arg0.scalar(at)
        builder.emit(Operation.Cast(arg_sc, sc, arg0.slot), sc, at)
        let rhs = try builder.pop_value(at)
        builder.emit(Operation.WrappingSub(sc, recv.slot, rhs.slot), sc, at)
        return
    }
    if op == 143u8 {
        try lower_scalar_method(mut builder, 140u8, recv, present(arg0), none, none, at)
        let opt = try builder.pop_value(at)
        try unwrap_scalar_or_panic(mut builder, sc, opt, at)
        return
    }
    if op == 145u8 || op == 146u8 {
        let amount_sc = try arg0.scalar(at)
        builder.emit(Operation.Integer(amount_sc, width as u128), amount_sc, at)
        let limit = try builder.pop_value(at)
        builder.emit(Operation.Compare(Comparison.GreaterEqual, amount_sc, arg0.slot, limit.slot), Scalar.Bool, at)
        let too_big = try builder.pop_value(at)
        let base_vals = builder.values.len()
        let done = builder.continuation(present(DataType.from_scalar(sc)), at)
        builder.values.push(recv)
        builder.values.push(arg0)
        let small_blk = builder.continuation(none, at)
        let big_blk = builder.continuation(none, at)
        let go_small = builder.edge(small_blk)
        let go_big = builder.edge(big_blk)
        builder.values.truncate(base_vals)
        builder.close(Terminator.Branch(too_big.slot, take go_big, take go_small))
        builder.enter(small_blk)
        let count = try builder.pop_value(at)
        let operand = try builder.pop_value(at)
        let direction = if op == 145u8 { Shift.Left } else { Shift.Right }
        builder.emit(Operation.Shift(direction, sc, amount_sc, operand.slot, count.slot), sc, at)
        let j_small = builder.edge(done)
        builder.close(Terminator.Jump(take j_small))
        builder.enter(big_blk)
        let _ = try builder.pop_value(at)
        let kept = try builder.pop_value(at)
        if op == 146u8 && signed {
            // Every bit shifts out; an arithmetic shift by width - 1 leaves the sign fill, 0 or -1.
            builder.emit(Operation.Integer(amount_sc, (width - 1u32) as u128), amount_sc, at)
            let top = try builder.pop_value(at)
            builder.emit(Operation.Shift(Shift.Right, sc, amount_sc, kept.slot, top.slot), sc, at)
        } else {
            builder.emit(Operation.Integer(sc, 0u128), sc, at)
        }
        let j_big = builder.edge(done)
        builder.close(Terminator.Jump(take j_big))
        builder.enter(done)
        return
    }
    if op == 149u8 {
        // The signed difference when it fits: it does exactly when (a >= b) agrees with the wrapped difference being nonnegative.
        let s_sc = signed_counterpart(sc)
        builder.emit(Operation.WrappingSub(sc, recv.slot, arg0.slot), sc, at)
        let wrapped = try builder.pop_value(at)
        builder.emit(Operation.Cast(sc, s_sc, wrapped.slot), s_sc, at)
        let diff = try builder.pop_value(at)
        builder.emit(Operation.Integer(s_sc, 0u128), s_sc, at)
        let zero_s = try builder.pop_value(at)
        builder.emit(Operation.Compare(Comparison.GreaterEqual, s_sc, diff.slot, zero_s.slot), Scalar.Bool, at)
        let nonneg = try builder.pop_value(at)
        builder.emit(Operation.Compare(Comparison.GreaterEqual, sc, recv.slot, arg0.slot), Scalar.Bool, at)
        let ordered = try builder.pop_value(at)
        builder.emit(Operation.Bitwise(Bitwise.Xor, Scalar.Bool, ordered.slot, nonneg.slot), Scalar.Bool, at)
        let disagree = try builder.pop_value(at)
        let res_ty = builder.types.optional_data(CopyPayload.Scalar(s_sc))
        let base_vals = builder.values.len()
        let done = builder.continuation(present(res_ty), at)
        builder.values.push(diff)
        let none_blk = builder.continuation(none, at)
        let some_blk = builder.continuation(none, at)
        let go_none = builder.edge(none_blk)
        let go_some = builder.edge(some_blk)
        builder.values.truncate(base_vals)
        builder.close(Terminator.Branch(disagree.slot, take go_none, take go_some))
        builder.enter(none_blk)
        let _ = try builder.pop_value(at)
        builder.emit_value(Operation.ConstructOptional(CopyPayload.Scalar(s_sc), none), res_ty, at)
        let j_none = builder.edge(done)
        builder.close(Terminator.Jump(take j_none))
        builder.enter(some_blk)
        let fits = try builder.pop_value(at)
        builder.emit_value(Operation.ConstructOptional(CopyPayload.Scalar(s_sc), present(fits.slot)), res_ty, at)
        let j_some = builder.edge(done)
        builder.close(Terminator.Jump(take j_some))
        builder.enter(done)
        return
    }
    if op == 22u8 || op == 23u8 {
        let amt_sc = try arg0.scalar(at)
        builder.emit(Operation.Integer(amt_sc, (width - 1u32) as u128), amt_sc, at)
        let mask = try builder.pop_value(at)
        builder.emit(Operation.Bitwise(Bitwise.And, amt_sc, arg0.slot, mask.slot), amt_sc, at)
        let masked = try builder.pop_value(at)
        let dir = if op == 22u8 { Shift.Left } else { Shift.Right }
        builder.emit(Operation.Shift(dir, sc, amt_sc, recv.slot, masked.slot), sc, at)
        return
    }
    if op == 24u8 { try emit_pow(mut builder, sc, recv, arg0, 0u8, at); return }
    if op == 25u8 { try emit_pow(mut builder, sc, recv, arg0, 2u8, at); return }
    if op == 26u8 { try emit_pow(mut builder, sc, recv, arg0, 1u8, at); return }
    if op == 45u8 { try emit_pow(mut builder, sc, recv, arg0, 3u8, at); return }
    if op == 27u8 { try emit_div_or_rem(mut builder, sc, recv, arg0, false, false, 0u8, at); return }
    if op == 28u8 { try emit_div_or_rem(mut builder, sc, recv, arg0, true, false, 0u8, at); return }
    if op == 29u8 { try emit_div_or_rem(mut builder, sc, recv, arg0, false, true, 0u8, at); return }
    if op == 30u8 { try emit_div_or_rem(mut builder, sc, recv, arg0, true, true, 0u8, at); return }
    if op == 31u8 { try emit_div_or_rem(mut builder, sc, recv, arg0, false, false, 1u8, at); return }
    if op == 33u8 { try emit_div_or_rem(mut builder, sc, recv, arg0, false, true, 3u8, at); return }
    if op == 34u8 { try emit_div_or_rem(mut builder, sc, recv, arg0, true, true, 3u8, at); return }
    if op == 39u8 { try emit_div_or_rem(mut builder, sc, recv, arg0, false, false, 2u8, at); return }
    if op == 40u8 { try emit_div_or_rem(mut builder, sc, recv, arg0, true, false, 2u8, at); return }
    if op == 41u8 { try emit_div_or_rem(mut builder, sc, recv, arg0, false, true, 2u8, at); return }
    if op == 42u8 { try emit_div_or_rem(mut builder, sc, recv, arg0, true, true, 2u8, at); return }
    if op == 32u8 {
        let u_sc = unsigned_counterpart(sc)
        let u_lhs = if !u_sc.is(sc) {
            builder.emit(Operation.Cast(sc, u_sc, recv.slot), u_sc, at)
            try builder.pop_value(at)
        } else { recv }
        let u_rhs = if !u_sc.is(sc) {
            builder.emit(Operation.Cast(sc, u_sc, arg0.slot), u_sc, at)
            try builder.pop_value(at)
        } else { arg0 }
        builder.emit(Operation.Compare(Comparison.GreaterEqual, sc, recv.slot, arg0.slot), Scalar.Bool, at)
        let ge = try builder.pop_value(at)
        let base_vals = builder.values.len()
        let done = builder.continuation(present(DataType.from_scalar(u_sc)), at)
        builder.values.push(u_lhs)
        builder.values.push(u_rhs)
        let a_blk = builder.continuation(none, at)
        let b_blk = builder.continuation(none, at)
        let ga = builder.edge(a_blk)
        let gb = builder.edge(b_blk)
        builder.values.truncate(base_vals)
        builder.close(Terminator.Branch(ge.slot, take ga, take gb))
        builder.enter(a_blk)
        let ar = try builder.pop_value(at)
        let al = try builder.pop_value(at)
        builder.emit(Operation.WrappingSub(u_sc, al.slot, ar.slot), u_sc, at)
        let ja = builder.edge(done)
        builder.close(Terminator.Jump(take ja))
        builder.enter(b_blk)
        let br = try builder.pop_value(at)
        let bl = try builder.pop_value(at)
        builder.emit(Operation.WrappingSub(u_sc, br.slot, bl.slot), u_sc, at)
        let jb = builder.edge(done)
        builder.close(Terminator.Jump(take jb))
        builder.enter(done)
        return
    }
    if op == 35u8 || op == 36u8 {
        let arg_sc = try arg0.scalar(at)
        let rhs = if !arg_sc.is(sc) {
            builder.emit(Operation.Cast(arg_sc, sc, arg0.slot), sc, at)
            try builder.pop_value(at)
        } else { arg0 }
        builder.emit(Operation.WrappingAdd(sc, recv.slot, rhs.slot), sc, at)
        return
    }
    if op == 37u8 || op == 46u8 || op == 140u8 || op == 142u8 {
        let arg_sc = try arg0.scalar(at)
        let is_chk = op == 46u8 || op == 140u8
        // Subtracting a signed digit adds its magnitude when it is negative and subtracts it otherwise.
        let is_sub = op == 140u8 || op == 142u8
        let toward_neg_ext: u8 = if is_sub { if is_chk { 9u8 } else { 12u8 } } else { if is_chk { 10u8 } else { 13u8 } }
        let toward_pos_ext: u8 = if is_sub { if is_chk { 10u8 } else { 13u8 } } else { if is_chk { 9u8 } else { 12u8 } }
        let res_ty = if is_chk { builder.types.optional_data(CopyPayload.Scalar(sc)) } else { DataType.from_scalar(sc) }
        builder.emit(Operation.Integer(arg_sc, 0u128), arg_sc, at)
        let z_a = try builder.pop_value(at)
        builder.emit(Operation.Compare(Comparison.Less, arg_sc, arg0.slot, z_a.slot), Scalar.Bool, at)
        let is_neg = try builder.pop_value(at)
        let base_vals = builder.values.len()
        let done = builder.continuation(present(res_ty), at)
        builder.values.push(recv)
        builder.values.push(arg0)
        let neg_b = builder.continuation(none, at)
        let pos_b = builder.continuation(none, at)
        let gn = builder.edge(neg_b)
        let gp = builder.edge(pos_b)
        builder.values.truncate(base_vals)
        builder.close(Terminator.Branch(is_neg.slot, take gn, take gp))
        builder.enter(neg_b)
        let na = try builder.pop_value(at)
        let nr = try builder.pop_value(at)
        builder.emit(Operation.Integer(arg_sc, 0u128), arg_sc, at)
        let z_n = try builder.pop_value(at)
        builder.emit(Operation.WrappingSub(arg_sc, z_n.slot, na.slot), arg_sc, at)
        let abs_a = try builder.pop_value(at)
        builder.emit(Operation.Cast(arg_sc, sc, abs_a.slot), sc, at)
        let u_sub = try builder.pop_value(at)
        if is_chk {
            builder.emit_value(Operation.Ext(ExtOp.make(toward_neg_ext, DataType.from_scalar(sc), nr.slot, u_sub.slot)), res_ty, at)
        } else {
            builder.emit(Operation.Ext(ExtOp.make(toward_neg_ext, DataType.from_scalar(sc), nr.slot, u_sub.slot)), sc, at)
        }
        let jn = builder.edge(done)
        builder.close(Terminator.Jump(take jn))
        builder.enter(pos_b)
        let pa = try builder.pop_value(at)
        let pr = try builder.pop_value(at)
        builder.emit(Operation.Cast(arg_sc, sc, pa.slot), sc, at)
        let u_add = try builder.pop_value(at)
        if is_chk {
            builder.emit_value(Operation.Ext(ExtOp.make(toward_pos_ext, DataType.from_scalar(sc), pr.slot, u_add.slot)), res_ty, at)
        } else {
            builder.emit(Operation.Ext(ExtOp.make(toward_pos_ext, DataType.from_scalar(sc), pr.slot, u_add.slot)), sc, at)
        }
        let jp = builder.edge(done)
        builder.close(Terminator.Jump(take jp))
        builder.enter(done)
        return
    }
    if op == 38u8 || op == 47u8 {
        let u_sc = try arg0.scalar(at)
        let is_chk = op == 47u8
        let res_ty = if is_chk { builder.types.optional_data(CopyPayload.Scalar(sc)) } else { DataType.from_scalar(sc) }
        builder.emit(Operation.Cast(sc, u_sc, recv.slot), u_sc, at)
        let recv_u = try builder.pop_value(at)
        builder.emit(Operation.Integer(u_sc, scalar_max_bits(sc)), u_sc, at)
        let max_u = try builder.pop_value(at)
        builder.emit(Operation.WrappingSub(u_sc, max_u.slot, recv_u.slot), u_sc, at)
        let headroom = try builder.pop_value(at)
        builder.emit(Operation.Compare(Comparison.Greater, u_sc, arg0.slot, headroom.slot), Scalar.Bool, at)
        let ovf = try builder.pop_value(at)
        let base_vals = builder.values.len()
        let done = builder.continuation(present(res_ty), at)
        let ovf_b = builder.continuation(none, at)
        let go_ovf = builder.edge(ovf_b)
        builder.values.push(recv_u)
        builder.values.push(arg0)
        let ok_b = builder.continuation(none, at)
        let go_ok = builder.edge(ok_b)
        builder.values.truncate(base_vals)
        builder.close(Terminator.Branch(ovf.slot, take go_ovf, take go_ok))
        builder.enter(ovf_b)
        if is_chk {
            builder.emit_value(Operation.ConstructOptional(CopyPayload.Scalar(sc), none), res_ty, at)
        } else {
            builder.emit(Operation.Integer(sc, scalar_max_bits(sc)), sc, at)
        }
        let j1 = builder.edge(done)
        builder.close(Terminator.Jump(take j1))
        builder.enter(ok_b)
        let ok_a = try builder.pop_value(at)
        let ok_ru = try builder.pop_value(at)
        builder.emit(Operation.WrappingAdd(u_sc, ok_ru.slot, ok_a.slot), u_sc, at)
        let sum_u = try builder.pop_value(at)
        builder.emit(Operation.Cast(u_sc, sc, sum_u.slot), sc, at)
        let sum_s = try builder.pop_value(at)
        if is_chk {
            builder.emit_value(Operation.ConstructOptional(CopyPayload.Scalar(sc), present(sum_s.slot)), res_ty, at)
        } else {
            builder.values.push(sum_s)
        }
        let j2 = builder.edge(done)
        builder.close(Terminator.Jump(take j2))
        builder.enter(done)
        return
    }
    if op == 48u8 {
        let u_sc = try arg0.scalar(at)
        let res_ty = builder.types.optional_data(CopyPayload.Scalar(sc))
        builder.emit(Operation.Cast(sc, u_sc, recv.slot), u_sc, at)
        let recv_u = try builder.pop_value(at)
        builder.emit(Operation.Integer(u_sc, scalar_min_bits(sc)), u_sc, at)
        let min_u = try builder.pop_value(at)
        builder.emit(Operation.WrappingSub(u_sc, recv_u.slot, min_u.slot), u_sc, at)
        let headroom = try builder.pop_value(at)
        builder.emit(Operation.Compare(Comparison.Greater, u_sc, arg0.slot, headroom.slot), Scalar.Bool, at)
        let ovf = try builder.pop_value(at)
        let base_vals = builder.values.len()
        let done = builder.continuation(present(res_ty), at)
        let ovf_b = builder.continuation(none, at)
        let go_ovf = builder.edge(ovf_b)
        builder.values.push(recv_u)
        builder.values.push(arg0)
        let ok_b = builder.continuation(none, at)
        let go_ok = builder.edge(ok_b)
        builder.values.truncate(base_vals)
        builder.close(Terminator.Branch(ovf.slot, take go_ovf, take go_ok))
        builder.enter(ovf_b)
        builder.emit_value(Operation.ConstructOptional(CopyPayload.Scalar(sc), none), res_ty, at)
        let j1 = builder.edge(done)
        builder.close(Terminator.Jump(take j1))
        builder.enter(ok_b)
        let ok_a = try builder.pop_value(at)
        let ok_ru = try builder.pop_value(at)
        builder.emit(Operation.WrappingSub(u_sc, ok_ru.slot, ok_a.slot), u_sc, at)
        let diff_u = try builder.pop_value(at)
        builder.emit(Operation.Cast(u_sc, sc, diff_u.slot), sc, at)
        let diff_s = try builder.pop_value(at)
        builder.emit_value(Operation.ConstructOptional(CopyPayload.Scalar(sc), present(diff_s.slot)), res_ty, at)
        let j2 = builder.edge(done)
        builder.close(Terminator.Jump(take j2))
        builder.enter(done)
        return
    }
    if op == 43u8 || op == 44u8 {
        let amt_sc = try arg0.scalar(at)
        let res_ty = builder.types.optional_data(CopyPayload.Scalar(sc))
        builder.emit(Operation.Integer(amt_sc, width as u128), amt_sc, at)
        let w_amt = try builder.pop_value(at)
        builder.emit(Operation.Compare(Comparison.GreaterEqual, amt_sc, arg0.slot, w_amt.slot), Scalar.Bool, at)
        let ovf = try builder.pop_value(at)
        let base_vals = builder.values.len()
        let done = builder.continuation(present(res_ty), at)
        let ovf_b = builder.continuation(none, at)
        let go_ovf = builder.edge(ovf_b)
        builder.values.push(recv)
        builder.values.push(arg0)
        let ok_b = builder.continuation(none, at)
        let go_ok = builder.edge(ok_b)
        builder.values.truncate(base_vals)
        builder.close(Terminator.Branch(ovf.slot, take go_ovf, take go_ok))
        builder.enter(ovf_b)
        builder.emit_value(Operation.ConstructOptional(CopyPayload.Scalar(sc), none), res_ty, at)
        let j1 = builder.edge(done)
        builder.close(Terminator.Jump(take j1))
        builder.enter(ok_b)
        let ok_amt = try builder.pop_value(at)
        let ok_r = try builder.pop_value(at)
        let dir = if op == 43u8 { Shift.Left } else { Shift.Right }
        builder.emit(Operation.Shift(dir, sc, amt_sc, ok_r.slot, ok_amt.slot), sc, at)
        let shifted = try builder.pop_value(at)
        builder.emit_value(Operation.ConstructOptional(CopyPayload.Scalar(sc), present(shifted.slot)), res_ty, at)
        let j2 = builder.edge(done)
        builder.close(Terminator.Jump(take j2))
        builder.enter(done)
        return
    }
    if op == 49u8 {
        try emit_ilog_base(mut builder, sc, recv, arg0, true, at)
        return
    }
    if op == 53u8 || op == 71u8 {
        try lower_scalar_method(mut builder, 47u8, recv, present(arg0), none, none, at)
        let opt = try builder.pop_value(at)
        try unwrap_scalar_or_panic(mut builder, sc, opt, at)
        return
    }
    if op == 54u8 || op == 72u8 {
        try lower_scalar_method(mut builder, 48u8, recv, present(arg0), none, none, at)
        let opt = try builder.pop_value(at)
        try unwrap_scalar_or_panic(mut builder, sc, opt, at)
        return
    }
    if op == 55u8 {
        let u_sc = unsigned_counterpart(sc)
        builder.emit(Operation.Cast(sc, u_sc, recv.slot), u_sc, at)
        let ru = try builder.pop_value(at)
        builder.emit(Operation.WrappingSub(u_sc, ru.slot, arg0.slot), u_sc, at)
        let diff_u = try builder.pop_value(at)
        builder.emit(Operation.Cast(u_sc, sc, diff_u.slot), sc, at)
        return
    }
    if op == 56u8 {
        let u_sc = unsigned_counterpart(sc)
        builder.emit(Operation.Cast(sc, u_sc, recv.slot), u_sc, at)
        let ru = try builder.pop_value(at)
        builder.emit(Operation.Integer(u_sc, sign_bit), u_sc, at)
        let min_u = try builder.pop_value(at)
        builder.emit(Operation.WrappingSub(u_sc, ru.slot, min_u.slot), u_sc, at)
        let dist = try builder.pop_value(at)
        builder.emit(Operation.Compare(Comparison.Greater, u_sc, arg0.slot, dist.slot), Scalar.Bool, at)
        let ovf = try builder.pop_value(at)
        let base_vals = builder.values.len()
        let done = builder.continuation(present(DataType.from_scalar(sc)), at)
        let sat_b = builder.continuation(none, at)
        let go_sat = builder.edge(sat_b)
        builder.values.push(ru)
        builder.values.push(arg0)
        let ok_b = builder.continuation(none, at)
        let go_ok = builder.edge(ok_b)
        builder.values.truncate(base_vals)
        builder.close(Terminator.Branch(ovf.slot, take go_sat, take go_ok))
        builder.enter(sat_b)
        builder.emit(Operation.Integer(sc, sign_bit), sc, at)
        let j1 = builder.edge(done)
        builder.close(Terminator.Jump(take j1))
        builder.enter(ok_b)
        let ok_a = try builder.pop_value(at)
        let ok_ru = try builder.pop_value(at)
        builder.emit(Operation.WrappingSub(u_sc, ok_ru.slot, ok_a.slot), u_sc, at)
        let diff_u = try builder.pop_value(at)
        builder.emit(Operation.Cast(u_sc, sc, diff_u.slot), sc, at)
        let j2 = builder.edge(done)
        builder.close(Terminator.Jump(take j2))
        builder.enter(done)
        return
    }
    if op == 57u8 || op == 70u8 {
        try lower_scalar_method(mut builder, 46u8, recv, present(arg0), none, none, at)
        let opt = try builder.pop_value(at)
        try unwrap_scalar_or_panic(mut builder, sc, opt, at)
        return
    }
    if op >= 58u8 && op <= 60u8 {
        let ext_k: u8 = if op == 58u8 { 9u8 } else if op == 59u8 { 10u8 } else { 11u8 }
        let opt_ty = builder.types.optional_data(CopyPayload.Scalar(sc))
        builder.emit_value(Operation.Ext(ExtOp.make(ext_k, DataType.from_scalar(sc), recv.slot, arg0.slot)), opt_ty, at)
        let opt = try builder.pop_value(at)
        try unwrap_scalar_or_panic(mut builder, sc, opt, at)
        return
    }
    if op >= 61u8 && op <= 64u8 {
        let is_rem = op == 62u8 || op == 64u8
        let is_euclid = op == 63u8 || op == 64u8
        try emit_div_or_rem(mut builder, sc, recv, arg0, is_rem, is_euclid, 3u8, at)
        return
    }
    if op == 67u8 || op == 68u8 {
        let chk_op: u8 = if op == 67u8 { 43u8 } else { 44u8 }
        try lower_scalar_method(mut builder, chk_op, recv, present(arg0), none, none, at)
        let opt = try builder.pop_value(at)
        try unwrap_scalar_or_panic(mut builder, sc, opt, at)
        return
    }
    if op == 69u8 {
        try emit_pow(mut builder, sc, recv, arg0, 3u8, at)
        let opt = try builder.pop_value(at)
        try unwrap_scalar_or_panic(mut builder, sc, opt, at)
        return
    }
    if op == 73u8 {
        try emit_ilog_base(mut builder, sc, recv, arg0, false, at)
        return
    }
    if op == 74u8 {
        builder.emit(Operation.Bitwise(nylon_ir.Bitwise.Xor, sc, recv.slot, arg0.slot), sc, at)
        let x = try builder.pop_value(at)
        builder.emit(Operation.Bitwise(nylon_ir.Bitwise.And, sc, recv.slot, arg0.slot), sc, at)
        let a_and_b = try builder.pop_value(at)
        builder.emit(Operation.Integer(Scalar.U32, 1u128), Scalar.U32, at)
        let one_sh = try builder.pop_value(at)
        builder.emit(Operation.Shift(Shift.Right, sc, Scalar.U32, x.slot, one_sh.slot), sc, at)
        let half_x = try builder.pop_value(at)
        builder.emit(Operation.WrappingAdd(sc, half_x.slot, a_and_b.slot), sc, at)
        if !sc.is_signed() { return }
        let u = try builder.pop_value(at)
        builder.emit(Operation.Integer(sc, 0u128), sc, at)
        let z = try builder.pop_value(at)
        builder.emit(Operation.Compare(Comparison.Less, sc, u.slot, z.slot), Scalar.Bool, at)
        let u_neg = try builder.pop_value(at)
        builder.emit(Operation.Integer(sc, 1u128), sc, at)
        let one_sc = try builder.pop_value(at)
        builder.emit(Operation.Bitwise(nylon_ir.Bitwise.And, sc, x.slot, one_sc.slot), sc, at)
        let x_lsb = try builder.pop_value(at)
        builder.emit(Operation.Compare(Comparison.NotEqual, sc, x_lsb.slot, z.slot), Scalar.Bool, at)
        let x_odd = try builder.pop_value(at)
        builder.emit(Operation.Bitwise(nylon_ir.Bitwise.And, Scalar.Bool, u_neg.slot, x_odd.slot), Scalar.Bool, at)
        let adj = try builder.pop_value(at)
        let base_vals = builder.values.len()
        let done = builder.continuation(present(DataType.from_scalar(sc)), at)
        let u_slot = u.slot
        builder.values.push(Value(u_slot, DataType.from_scalar(sc), none))
        let inc_b = builder.continuation(none, at)
        let go_inc = builder.edge(inc_b)
        builder.values.truncate(base_vals)
        builder.values.push(Value(u_slot, DataType.from_scalar(sc), none))
        let keep_b = builder.continuation(none, at)
        let go_keep = builder.edge(keep_b)
        builder.values.truncate(base_vals)
        builder.close(Terminator.Branch(adj.slot, take go_inc, take go_keep))
        builder.enter(inc_b)
        let iu = try builder.pop_value(at)
        builder.emit(Operation.Integer(sc, 1u128), sc, at)
        let one2 = try builder.pop_value(at)
        builder.emit(Operation.WrappingAdd(sc, iu.slot, one2.slot), sc, at)
        let j1 = builder.edge(done)
        builder.close(Terminator.Jump(take j1))
        builder.enter(keep_b)
        let j2 = builder.edge(done)
        builder.close(Terminator.Jump(take j2))
        builder.enter(done)
        return
    }
    if op == 75u8 {
        builder.emit(Operation.Integer(sc, 0u128), sc, at)
        let z = try builder.pop_value(at)
        builder.emit(Operation.Compare(Comparison.Equal, sc, arg0.slot, z.slot), Scalar.Bool, at)
        let is_z = try builder.pop_value(at)
        let base_vals = builder.values.len()
        let done = builder.continuation(present(DataType.from_scalar(sc)), at)
        let bad_b = builder.continuation(none, at)
        let go_bad = builder.edge(bad_b)
        builder.values.push(recv)
        builder.values.push(arg0)
        let ok_b = builder.continuation(none, at)
        let go_ok = builder.edge(ok_b)
        builder.values.truncate(base_vals)
        builder.close(Terminator.Branch(is_z.slot, take go_bad, take go_ok))
        builder.enter(bad_b)
        let static_text = builder.types.text_data(SliceBacking.Static)
        builder.emit_value(Operation.StaticView(b"division by zero".to_vec(), true), static_text, at)
        let msg = try builder.pop_value(at)
        builder.close(Terminator.Panic(msg.slot))
        builder.enter(ok_b)
        let ob = try builder.pop_value(at)
        let oa = try builder.pop_value(at)
        builder.emit(Operation.Arithmetic(Arithmetic.Divide, sc, oa.slot, ob.slot), sc, at)
        let q = try builder.pop_value(at)
        builder.emit(Operation.Arithmetic(Arithmetic.Remainder, sc, oa.slot, ob.slot), sc, at)
        let r = try builder.pop_value(at)
        builder.emit(Operation.Integer(sc, 0u128), sc, at)
        let z2 = try builder.pop_value(at)
        builder.emit(Operation.Compare(Comparison.NotEqual, sc, r.slot, z2.slot), Scalar.Bool, at)
        let has_r = try builder.pop_value(at)
        let q_slot = q.slot
        builder.values.push(Value(q_slot, DataType.from_scalar(sc), none))
        let add1 = builder.continuation(none, at)
        let ga1 = builder.edge(add1)
        builder.values.truncate(base_vals)
        builder.values.push(Value(q_slot, DataType.from_scalar(sc), none))
        let keep = builder.continuation(none, at)
        let gk = builder.edge(keep)
        builder.values.truncate(base_vals)
        builder.close(Terminator.Branch(has_r.slot, take ga1, take gk))
        builder.enter(add1)
        let aq = try builder.pop_value(at)
        builder.emit(Operation.Integer(sc, 1u128), sc, at)
        let o1 = try builder.pop_value(at)
        builder.emit(Operation.WrappingAdd(sc, aq.slot, o1.slot), sc, at)
        let j1 = builder.edge(done)
        builder.close(Terminator.Jump(take j1))
        builder.enter(keep)
        let j2 = builder.edge(done)
        builder.close(Terminator.Jump(take j2))
        builder.enter(done)
        return
    }
    if op == 76u8 {
        builder.emit(Operation.Integer(sc, 0u128), sc, at)
        let z = try builder.pop_value(at)
        builder.emit(Operation.Compare(Comparison.Equal, sc, arg0.slot, z.slot), Scalar.Bool, at)
        let is_z = try builder.pop_value(at)
        let base_vals = builder.values.len()
        let done = builder.continuation(present(DataType.from_scalar(Scalar.Bool)), at)
        let recv_slot = recv.slot
        builder.values.push(Value(recv_slot, DataType.from_scalar(sc), none))
        let z_blk = builder.continuation(none, at)
        let go_z = builder.edge(z_blk)
        builder.values.truncate(base_vals)
        builder.values.push(Value(recv_slot, DataType.from_scalar(sc), none))
        builder.values.push(arg0)
        let nz_blk = builder.continuation(none, at)
        let go_nz = builder.edge(nz_blk)
        builder.values.truncate(base_vals)
        builder.close(Terminator.Branch(is_z.slot, take go_z, take go_nz))
        builder.enter(z_blk)
        let za = try builder.pop_value(at)
        builder.emit(Operation.Integer(sc, 0u128), sc, at)
        let z0 = try builder.pop_value(at)
        builder.emit(Operation.Compare(Comparison.Equal, sc, za.slot, z0.slot), Scalar.Bool, at)
        let j1 = builder.edge(done)
        builder.close(Terminator.Jump(take j1))
        builder.enter(nz_blk)
        let nb = try builder.pop_value(at)
        let na = try builder.pop_value(at)
        builder.emit(Operation.Arithmetic(Arithmetic.Remainder, sc, na.slot, nb.slot), sc, at)
        let r = try builder.pop_value(at)
        builder.emit(Operation.Integer(sc, 0u128), sc, at)
        let z1 = try builder.pop_value(at)
        builder.emit(Operation.Compare(Comparison.Equal, sc, r.slot, z1.slot), Scalar.Bool, at)
        let j2 = builder.edge(done)
        builder.close(Terminator.Jump(take j2))
        builder.enter(done)
        return
    }
    if op == 77u8 {
        builder.emit(Operation.Integer(sc, 0u128), sc, at)
        let z = try builder.pop_value(at)
        builder.emit(Operation.Compare(Comparison.Equal, sc, arg0.slot, z.slot), Scalar.Bool, at)
        let is_z = try builder.pop_value(at)
        let base_vals = builder.values.len()
        let done = builder.continuation(present(DataType.from_scalar(sc)), at)
        let z_b = builder.continuation(none, at)
        let go_z = builder.edge(z_b)
        builder.values.push(recv)
        builder.values.push(arg0)
        let nz_b = builder.continuation(none, at)
        let go_nz = builder.edge(nz_b)
        builder.values.truncate(base_vals)
        builder.close(Terminator.Branch(is_z.slot, take go_z, take go_nz))
        builder.enter(z_b)
        try emit_arithmetic_trap(mut builder, at)
        builder.enter(nz_b)
        let nb = try builder.pop_value(at)
        let na = try builder.pop_value(at)
        builder.emit(Operation.Arithmetic(Arithmetic.Remainder, sc, na.slot, nb.slot), sc, at)
        let r = try builder.pop_value(at)
        builder.emit(Operation.Integer(sc, 0u128), sc, at)
        let z2 = try builder.pop_value(at)
        builder.emit(Operation.Compare(Comparison.Equal, sc, r.slot, z2.slot), Scalar.Bool, at)
        let exact = try builder.pop_value(at)
        let na_slot = na.slot
        builder.values.push(Value(na_slot, DataType.from_scalar(sc), none))
        let exact_b = builder.continuation(none, at)
        let go_ex = builder.edge(exact_b)
        builder.values.truncate(base_vals)
        builder.values.push(Value(na_slot, DataType.from_scalar(sc), none))
        builder.values.push(nb)
        builder.values.push(r)
        let round_b = builder.continuation(none, at)
        let go_rd = builder.edge(round_b)
        builder.values.truncate(base_vals)
        builder.close(Terminator.Branch(exact.slot, take go_ex, take go_rd))
        builder.enter(exact_b)
        let jex = builder.edge(done)
        builder.close(Terminator.Jump(take jex))
        builder.enter(round_b)
        let rr = try builder.pop_value(at)
        let rb = try builder.pop_value(at)
        let ra = try builder.pop_value(at)
        builder.emit(Operation.WrappingSub(sc, rb.slot, rr.slot), sc, at)
        let inc = try builder.pop_value(at)
        builder.emit(Operation.Arithmetic(Arithmetic.Add, sc, ra.slot, inc.slot), sc, at)
        let jrd = builder.edge(done)
        builder.close(Terminator.Jump(take jrd))
        builder.enter(done)
        return
    }
    if op == 78u8 {
        let res_ty = builder.types.optional_data(CopyPayload.Scalar(sc))
        builder.emit(Operation.Integer(sc, 0u128), sc, at)
        let z = try builder.pop_value(at)
        builder.emit(Operation.Compare(Comparison.Equal, sc, arg0.slot, z.slot), Scalar.Bool, at)
        let is_z = try builder.pop_value(at)
        let base_vals = builder.values.len()
        let done = builder.continuation(present(res_ty), at)
        let none_b = builder.continuation(none, at)
        let go_none = builder.edge(none_b)
        builder.values.push(recv)
        builder.values.push(arg0)
        let nz_b = builder.continuation(none, at)
        let go_nz = builder.edge(nz_b)
        builder.values.truncate(base_vals)
        builder.close(Terminator.Branch(is_z.slot, take go_none, take go_nz))
        builder.enter(none_b)
        builder.emit_value(Operation.ConstructOptional(CopyPayload.Scalar(sc), none), res_ty, at)
        let jn = builder.edge(done)
        builder.close(Terminator.Jump(take jn))
        builder.enter(nz_b)
        let nb = try builder.pop_value(at)
        let na = try builder.pop_value(at)
        builder.emit(Operation.Arithmetic(Arithmetic.Remainder, sc, na.slot, nb.slot), sc, at)
        let r = try builder.pop_value(at)
        builder.emit(Operation.Integer(sc, 0u128), sc, at)
        let z2 = try builder.pop_value(at)
        builder.emit(Operation.Compare(Comparison.Equal, sc, r.slot, z2.slot), Scalar.Bool, at)
        let exact = try builder.pop_value(at)
        let na_slot = na.slot
        builder.values.push(Value(na_slot, DataType.from_scalar(sc), none))
        let exact_b = builder.continuation(none, at)
        let go_ex = builder.edge(exact_b)
        builder.values.truncate(base_vals)
        builder.values.push(Value(na_slot, DataType.from_scalar(sc), none))
        builder.values.push(nb)
        builder.values.push(r)
        let round_b = builder.continuation(none, at)
        let go_rd = builder.edge(round_b)
        builder.values.truncate(base_vals)
        builder.close(Terminator.Branch(exact.slot, take go_ex, take go_rd))
        builder.enter(exact_b)
        let ea = try builder.pop_value(at)
        builder.emit_value(Operation.ConstructOptional(CopyPayload.Scalar(sc), present(ea.slot)), res_ty, at)
        let je = builder.edge(done)
        builder.close(Terminator.Jump(take je))
        builder.enter(round_b)
        let rr = try builder.pop_value(at)
        let rb = try builder.pop_value(at)
        let ra = try builder.pop_value(at)
        builder.emit(Operation.WrappingSub(sc, rb.slot, rr.slot), sc, at)
        let addend = try builder.pop_value(at)
        builder.emit(Operation.Integer(sc, full_mask), sc, at)
        let max_v = try builder.pop_value(at)
        builder.emit(Operation.WrappingSub(sc, max_v.slot, ra.slot), sc, at)
        let room = try builder.pop_value(at)
        builder.emit(Operation.Compare(Comparison.Greater, sc, addend.slot, room.slot), Scalar.Bool, at)
        let ovf = try builder.pop_value(at)
        let ovf_b = builder.continuation(none, at)
        let go_ovf = builder.edge(ovf_b)
        builder.values.push(ra)
        builder.values.push(addend)
        let ok_b = builder.continuation(none, at)
        let go_ok = builder.edge(ok_b)
        builder.values.truncate(base_vals)
        builder.close(Terminator.Branch(ovf.slot, take go_ovf, take go_ok))
        builder.enter(ovf_b)
        builder.emit_value(Operation.ConstructOptional(CopyPayload.Scalar(sc), none), res_ty, at)
        let jo = builder.edge(done)
        builder.close(Terminator.Jump(take jo))
        builder.enter(ok_b)
        let oadd = try builder.pop_value(at)
        let oa = try builder.pop_value(at)
        builder.emit(Operation.WrappingAdd(sc, oa.slot, oadd.slot), sc, at)
        let ans = try builder.pop_value(at)
        builder.emit_value(Operation.ConstructOptional(CopyPayload.Scalar(sc), present(ans.slot)), res_ty, at)
        let jok = builder.edge(done)
        builder.close(Terminator.Jump(take jok))
        builder.enter(done)
        return
    }
    if op == 94u8 {
        let la = try emit_u8_to_ascii_case(mut builder, recv, false, at)
        let lb = try emit_u8_to_ascii_case(mut builder, arg0, false, at)
        builder.emit(Operation.Compare(Comparison.Equal, Scalar.U8, la.slot, lb.slot), Scalar.Bool, at)
        return
    }
    if (op >= 102u8 && op <= 111u8) || (op >= 114u8 && op <= 117u8) {
        let present(rt) = result_ty else { throw LoweringError.Inconsistent(at) }
        let present(tuple_id) = builder.types.product_of(rt) else { throw LoweringError.Inconsistent(at) }
        let tup_ty = builder.types.product_data(tuple_id)
        if op >= 102u8 && op <= 105u8 {
            let is_rem = op == 103u8 || op == 105u8
            let is_euclid = op == 104u8 || op == 105u8
            let ovf = if sc.is_signed() {
                builder.emit(Operation.Integer(sc, sign_bit), sc, at)
                let mn = try builder.pop_value(at)
                builder.emit(Operation.Compare(Comparison.Equal, sc, recv.slot, mn.slot), Scalar.Bool, at)
                let is_mn = try builder.pop_value(at)
                builder.emit(Operation.Integer(sc, full_mask), sc, at)
                let m1 = try builder.pop_value(at)
                builder.emit(Operation.Compare(Comparison.Equal, sc, arg0.slot, m1.slot), Scalar.Bool, at)
                let is_m1 = try builder.pop_value(at)
                builder.emit(Operation.Bitwise(nylon_ir.Bitwise.And, Scalar.Bool, is_mn.slot, is_m1.slot), Scalar.Bool, at)
                try builder.pop_value(at)
            } else {
                builder.emit(Operation.Boolean(false), Scalar.Bool, at)
                try builder.pop_value(at)
            }
            builder.values.push(ovf)
            try emit_div_or_rem(mut builder, sc, recv, arg0, is_rem, is_euclid, 0u8, at)
            let val = try builder.pop_value(at)
            let ovf_after = try builder.pop_value(at)
            builder.emit_value(Operation.Construct(tuple_id, alloc.vec.from_array([val.slot, ovf_after.slot])), tup_ty, at)
            return
        }
        if op == 106u8 || op == 107u8 {
            let amt_sc = try arg0.scalar(at)
            builder.emit(Operation.Integer(amt_sc, width as u128), amt_sc, at)
            let w_amt = try builder.pop_value(at)
            builder.emit(Operation.Compare(Comparison.GreaterEqual, amt_sc, arg0.slot, w_amt.slot), Scalar.Bool, at)
            let ovf = try builder.pop_value(at)
            builder.emit(Operation.Integer(amt_sc, (width - 1u32) as u128), amt_sc, at)
            let mask_amt = try builder.pop_value(at)
            builder.emit(Operation.Bitwise(nylon_ir.Bitwise.And, amt_sc, arg0.slot, mask_amt.slot), amt_sc, at)
            let m_amt = try builder.pop_value(at)
            let dir = if op == 106u8 { Shift.Left } else { Shift.Right }
            builder.emit(Operation.Shift(dir, sc, amt_sc, recv.slot, m_amt.slot), sc, at)
            let shifted = try builder.pop_value(at)
            builder.emit_value(Operation.Construct(tuple_id, alloc.vec.from_array([shifted.slot, ovf.slot])), tup_ty, at)
            return
        }
        if op == 108u8 {
            let exp_sc = try arg0.scalar(at)
            let base_vals = builder.values.len()
            builder.emit(Operation.Integer(sc, 1u128), sc, at)
            let init_acc = try builder.pop_value(at)
            builder.emit(Operation.Boolean(false), Scalar.Bool, at)
            let init_ovf = try builder.pop_value(at)
            builder.values.push(init_acc)
            builder.values.push(recv)
            builder.values.push(arg0)
            builder.values.push(init_ovf)
            let hdr = builder.continuation(none, at)
            let enter_h = builder.edge(hdr)
            builder.values.truncate(base_vals)
            builder.close(Terminator.Jump(take enter_h))
            builder.enter(hdr)
            let c_ovf = try builder.pop_value(at)
            let c_exp = try builder.pop_value(at)
            let c_base = try builder.pop_value(at)
            let c_acc = try builder.pop_value(at)
            builder.emit(Operation.Integer(exp_sc, 0u128), exp_sc, at)
            let ze = try builder.pop_value(at)
            builder.emit(Operation.Compare(Comparison.NotEqual, exp_sc, c_exp.slot, ze.slot), Scalar.Bool, at)
            let more = try builder.pop_value(at)
            let c_acc_s = c_acc.slot
            let c_ovf_s = c_ovf.slot
            builder.values.push(Value(c_acc_s, DataType.from_scalar(sc), none))
            builder.values.push(c_base)
            builder.values.push(c_exp)
            builder.values.push(Value(c_ovf_s, DataType.from_scalar(Scalar.Bool), none))
            let body_b = builder.continuation(none, at)
            let go_body = builder.edge(body_b)
            builder.values.truncate(base_vals)
            builder.values.push(Value(c_acc_s, DataType.from_scalar(sc), none))
            builder.values.push(Value(c_ovf_s, DataType.from_scalar(Scalar.Bool), none))
            let exit_b = builder.continuation(none, at)
            let go_exit = builder.edge(exit_b)
            builder.values.truncate(base_vals)
            builder.close(Terminator.Branch(more.slot, take go_body, take go_exit))
            builder.enter(body_b)
            let b_ovf = try builder.pop_value(at)
            let b_exp = try builder.pop_value(at)
            let b_base = try builder.pop_value(at)
            let b_acc = try builder.pop_value(at)
            builder.emit(Operation.Integer(exp_sc, 1u128), exp_sc, at)
            let e1 = try builder.pop_value(at)
            builder.emit(Operation.Bitwise(nylon_ir.Bitwise.And, exp_sc, b_exp.slot, e1.slot), exp_sc, at)
            let odd_bit = try builder.pop_value(at)
            builder.emit(Operation.Integer(exp_sc, 0u128), exp_sc, at)
            let ez = try builder.pop_value(at)
            builder.emit(Operation.Compare(Comparison.NotEqual, exp_sc, odd_bit.slot, ez.slot), Scalar.Bool, at)
            let is_odd = try builder.pop_value(at)
            let b_acc_s = b_acc.slot
            let b_base_s = b_base.slot
            let b_exp_s = b_exp.slot
            let b_ovf_s = b_ovf.slot
            builder.values.push(Value(b_acc_s, DataType.from_scalar(sc), none))
            builder.values.push(Value(b_base_s, DataType.from_scalar(sc), none))
            builder.values.push(Value(b_exp_s, DataType.from_scalar(exp_sc), none))
            builder.values.push(Value(b_ovf_s, DataType.from_scalar(Scalar.Bool), none))
            let mul_b = builder.continuation(none, at)
            let go_mul = builder.edge(mul_b)
            builder.values.truncate(base_vals)
            builder.values.push(Value(b_acc_s, DataType.from_scalar(sc), none))
            builder.values.push(Value(b_base_s, DataType.from_scalar(sc), none))
            builder.values.push(Value(b_exp_s, DataType.from_scalar(exp_sc), none))
            builder.values.push(Value(b_ovf_s, DataType.from_scalar(Scalar.Bool), none))
            let after_m = builder.continuation(none, at)
            let skip_mul = builder.edge(after_m)
            builder.values.truncate(base_vals)
            builder.close(Terminator.Branch(is_odd.slot, take go_mul, take skip_mul))
            builder.enter(mul_b)
            let m_ovf = try builder.pop_value(at)
            let m_exp = try builder.pop_value(at)
            let m_base = try builder.pop_value(at)
            let m_acc = try builder.pop_value(at)
            builder.emit_value(Operation.Ext(ExtOp.make(11u8, tup_ty, m_acc.slot, m_base.slot, 0usize, 1u8)), tup_ty, at)
            let mt = try builder.pop_value(at)
            builder.emit(Operation.Project(tuple_id, 0usize, mt.slot), sc, at)
            let new_acc = try builder.pop_value(at)
            builder.emit(Operation.Project(tuple_id, 1usize, mt.slot), Scalar.Bool, at)
            let mul_ovf = try builder.pop_value(at)
            builder.emit(Operation.Bitwise(nylon_ir.Bitwise.Or, Scalar.Bool, m_ovf.slot, mul_ovf.slot), Scalar.Bool, at)
            let acc_ovf = try builder.pop_value(at)
            builder.values.push(new_acc)
            builder.values.push(m_base)
            builder.values.push(m_exp)
            builder.values.push(acc_ovf)
            let jm = builder.edge(after_m)
            builder.values.truncate(base_vals)
            builder.close(Terminator.Jump(take jm))
            builder.enter(after_m)
            let a_ovf = try builder.pop_value(at)
            let a_exp = try builder.pop_value(at)
            let a_base = try builder.pop_value(at)
            let a_acc = try builder.pop_value(at)
            builder.emit(Operation.Integer(exp_sc, 1u128), exp_sc, at)
            let sh1 = try builder.pop_value(at)
            builder.emit(Operation.Shift(Shift.Right, exp_sc, exp_sc, a_exp.slot, sh1.slot), exp_sc, at)
            let n_exp = try builder.pop_value(at)
            builder.emit(Operation.Integer(exp_sc, 0u128), exp_sc, at)
            let ez2 = try builder.pop_value(at)
            builder.emit(Operation.Compare(Comparison.NotEqual, exp_sc, n_exp.slot, ez2.slot), Scalar.Bool, at)
            let need_sq = try builder.pop_value(at)
            let a_acc_s = a_acc.slot
            let a_ovf_s = a_ovf.slot
            builder.values.push(Value(a_acc_s, DataType.from_scalar(sc), none))
            builder.values.push(a_base)
            builder.values.push(n_exp)
            builder.values.push(Value(a_ovf_s, DataType.from_scalar(Scalar.Bool), none))
            let sq_b = builder.continuation(none, at)
            let go_sq = builder.edge(sq_b)
            builder.values.truncate(base_vals)
            builder.values.push(Value(a_acc_s, DataType.from_scalar(sc), none))
            builder.values.push(Value(a_ovf_s, DataType.from_scalar(Scalar.Bool), none))
            let done_e = builder.edge(exit_b)
            builder.values.truncate(base_vals)
            builder.close(Terminator.Branch(need_sq.slot, take go_sq, take done_e))
            builder.enter(sq_b)
            let s_ovf = try builder.pop_value(at)
            let s_exp = try builder.pop_value(at)
            let s_base = try builder.pop_value(at)
            let s_acc = try builder.pop_value(at)
            builder.emit_value(Operation.Ext(ExtOp.make(11u8, tup_ty, s_base.slot, s_base.slot, 0usize, 1u8)), tup_ty, at)
            let st = try builder.pop_value(at)
            builder.emit(Operation.Project(tuple_id, 0usize, st.slot), sc, at)
            let n_base = try builder.pop_value(at)
            builder.emit(Operation.Project(tuple_id, 1usize, st.slot), Scalar.Bool, at)
            let sq_ovf = try builder.pop_value(at)
            builder.emit(Operation.Bitwise(nylon_ir.Bitwise.Or, Scalar.Bool, s_ovf.slot, sq_ovf.slot), Scalar.Bool, at)
            let n_ovf = try builder.pop_value(at)
            builder.values.push(s_acc)
            builder.values.push(n_base)
            builder.values.push(s_exp)
            builder.values.push(n_ovf)
            let back = builder.edge(hdr)
            builder.values.truncate(base_vals)
            builder.close(Terminator.Jump(take back))
            builder.enter(exit_b)
            let fin_ovf = try builder.pop_value(at)
            let fin_acc = try builder.pop_value(at)
            builder.emit_value(Operation.Construct(tuple_id, alloc.vec.from_array([fin_acc.slot, fin_ovf.slot])), tup_ty, at)
            return
        }
        if op == 115u8 || op == 116u8 {
            // a + b + carry or a - b - borrow as base-2^N digits: the result digit and the carry-out flag.
            let present(flag) = arg1_opt else { throw LoweringError.Inconsistent(at) }
            let is_add = op == 115u8
            builder.emit(Operation.Cast(Scalar.Bool, sc, flag.slot), sc, at)
            let digit = try builder.pop_value(at)
            if is_add { builder.emit(Operation.WrappingAdd(sc, recv.slot, arg0.slot), sc, at) }
            else { builder.emit(Operation.WrappingSub(sc, recv.slot, arg0.slot), sc, at) }
            let first = try builder.pop_value(at)
            if is_add { builder.emit(Operation.Compare(Comparison.Less, sc, first.slot, recv.slot), Scalar.Bool, at) }
            else { builder.emit(Operation.Compare(Comparison.Less, sc, recv.slot, arg0.slot), Scalar.Bool, at) }
            let out_first = try builder.pop_value(at)
            if is_add { builder.emit(Operation.WrappingAdd(sc, first.slot, digit.slot), sc, at) }
            else { builder.emit(Operation.WrappingSub(sc, first.slot, digit.slot), sc, at) }
            let result = try builder.pop_value(at)
            if is_add { builder.emit(Operation.Compare(Comparison.Less, sc, result.slot, first.slot), Scalar.Bool, at) }
            else { builder.emit(Operation.Compare(Comparison.Less, sc, first.slot, digit.slot), Scalar.Bool, at) }
            let out_second = try builder.pop_value(at)
            builder.emit(Operation.Bitwise(nylon_ir.Bitwise.Or, Scalar.Bool, out_first.slot, out_second.slot), Scalar.Bool, at)
            let carry_out = try builder.pop_value(at)
            builder.emit_value(Operation.Construct(tuple_id, alloc.vec.from_array([result.slot, carry_out.slot])), tup_ty, at)
            return
        }
        if op == 117u8 {
            let present(carry) = arg1_opt else { throw LoweringError.Inconsistent(at) }
            let (low, high) = try emit_wide_multiply(mut builder, sc, recv, arg0, at)
            builder.emit(Operation.WrappingAdd(sc, low.slot, carry.slot), sc, at)
            let low_sum = try builder.pop_value(at)
            builder.emit(Operation.Compare(Comparison.Less, sc, low_sum.slot, low.slot), Scalar.Bool, at)
            let wrapped = try builder.pop_value(at)
            builder.emit(Operation.Cast(Scalar.Bool, sc, wrapped.slot), sc, at)
            let carried = try builder.pop_value(at)
            builder.emit(Operation.WrappingAdd(sc, high.slot, carried.slot), sc, at)
            let high_sum = try builder.pop_value(at)
            builder.emit_value(Operation.Construct(tuple_id, alloc.vec.from_array([low_sum.slot, high_sum.slot])), tup_ty, at)
            return
        }
        if op == 109u8 || op == 114u8 {
            let is_sub = op == 114u8
            let s_sc = signed_counterpart(sc)
            builder.emit(Operation.Cast(s_sc, sc, arg0.slot), sc, at)
            let rhs_u = try builder.pop_value(at)
            if is_sub { builder.emit(Operation.WrappingSub(sc, recv.slot, rhs_u.slot), sc, at) }
            else { builder.emit(Operation.WrappingAdd(sc, recv.slot, rhs_u.slot), sc, at) }
            let sum = try builder.pop_value(at)
            builder.emit(Operation.Integer(s_sc, 0u128), s_sc, at)
            let zs = try builder.pop_value(at)
            builder.emit(Operation.Compare(Comparison.Less, s_sc, arg0.slot, zs.slot), Scalar.Bool, at)
            let neg = try builder.pop_value(at)
            builder.emit(Operation.Compare(Comparison.Greater, sc, sum.slot, recv.slot), Scalar.Bool, at)
            let gt = try builder.pop_value(at)
            builder.emit(Operation.Compare(Comparison.Less, sc, sum.slot, recv.slot), Scalar.Bool, at)
            let lt = try builder.pop_value(at)
            // Adding a negative digit wraps when the sum ends above the receiver; subtracting one wraps when it ends below.
            builder.emit(Operation.Bitwise(nylon_ir.Bitwise.And, Scalar.Bool, neg.slot, if is_sub { lt.slot } else { gt.slot }), Scalar.Bool, at)
            let ovf_n = try builder.pop_value(at)
            builder.emit(Operation.Boolean(true), Scalar.Bool, at)
            let t_b = try builder.pop_value(at)
            builder.emit(Operation.Bitwise(nylon_ir.Bitwise.Xor, Scalar.Bool, neg.slot, t_b.slot), Scalar.Bool, at)
            let pos = try builder.pop_value(at)
            builder.emit(Operation.Bitwise(nylon_ir.Bitwise.And, Scalar.Bool, pos.slot, if is_sub { gt.slot } else { lt.slot }), Scalar.Bool, at)
            let ovf_p = try builder.pop_value(at)
            builder.emit(Operation.Bitwise(nylon_ir.Bitwise.Or, Scalar.Bool, ovf_n.slot, ovf_p.slot), Scalar.Bool, at)
            let ovf = try builder.pop_value(at)
            builder.emit_value(Operation.Construct(tuple_id, alloc.vec.from_array([sum.slot, ovf.slot])), tup_ty, at)
            return
        }
        if op == 110u8 {
            let u_sc = unsigned_counterpart(sc)
            builder.emit(Operation.Cast(sc, u_sc, recv.slot), u_sc, at)
            let ru = try builder.pop_value(at)
            builder.emit(Operation.WrappingAdd(u_sc, ru.slot, arg0.slot), u_sc, at)
            let sum_u = try builder.pop_value(at)
            builder.emit(Operation.Cast(u_sc, sc, sum_u.slot), sc, at)
            let val = try builder.pop_value(at)
            builder.emit(Operation.Integer(u_sc, signed_max), u_sc, at)
            let max_u = try builder.pop_value(at)
            builder.emit(Operation.WrappingSub(u_sc, max_u.slot, ru.slot), u_sc, at)
            let room = try builder.pop_value(at)
            builder.emit(Operation.Compare(Comparison.Greater, u_sc, arg0.slot, room.slot), Scalar.Bool, at)
            let ovf = try builder.pop_value(at)
            builder.emit_value(Operation.Construct(tuple_id, alloc.vec.from_array([val.slot, ovf.slot])), tup_ty, at)
            return
        }
        if op == 111u8 {
            let u_sc = unsigned_counterpart(sc)
            builder.emit(Operation.Cast(sc, u_sc, recv.slot), u_sc, at)
            let ru = try builder.pop_value(at)
            builder.emit(Operation.WrappingSub(u_sc, ru.slot, arg0.slot), u_sc, at)
            let diff_u = try builder.pop_value(at)
            builder.emit(Operation.Cast(u_sc, sc, diff_u.slot), sc, at)
            let val = try builder.pop_value(at)
            builder.emit(Operation.Integer(u_sc, sign_bit), u_sc, at)
            let min_u = try builder.pop_value(at)
            builder.emit(Operation.WrappingSub(u_sc, ru.slot, min_u.slot), u_sc, at)
            let dist = try builder.pop_value(at)
            builder.emit(Operation.Compare(Comparison.Greater, u_sc, arg0.slot, dist.slot), Scalar.Bool, at)
            let ovf = try builder.pop_value(at)
            builder.emit_value(Operation.Construct(tuple_id, alloc.vec.from_array([val.slot, ovf.slot])), tup_ty, at)
            return
        }
    }
    throw LoweringError.Inconsistent(at)
}

// Structural hashing feeds the hasher exactly the bytes the library `Hash`
// impls in core.hash (and List, String) feed it, so native-built and seed-built
// code agree: scalars at their own width, little-endian, with usize/isize
// widened to 8 bytes (`write_usize`); bool as one byte; char as four.
// `wf` is normally the hasher's `write(bytes)`. A scalar `write_uN` writer is
// only chosen for a scalar receiver of that width, where calling it is exact.
// Never starts a block, so callers' values stay valid across it.
fn emit_hash_scalar<region r>(mut builder: Builder<region r>, wf: FunctionId, wf_param: DataType, state_place: Value, raw_val: Value, span: Span): Unit throws LoweringError {
    let present(raw_sc) = raw_val.value_type.scalar() else { throw LoweringError.Inconsistent(span) }
    var sc = raw_sc
    var v = raw_val
    if sc.is(Scalar.Unit) || sc.is(Scalar.Never) { return }
    if sc.is(Scalar.Bool) {
        builder.emit(Operation.Cast(Scalar.Bool, Scalar.U8, v.slot), Scalar.U8, span)
        v = try builder.pop_value(span)
        sc = Scalar.U8
    } else if sc.is(Scalar.Char) {
        builder.emit(Operation.Cast(Scalar.Char, Scalar.U32, v.slot), Scalar.U32, span)
        v = try builder.pop_value(span)
        sc = Scalar.U32
    } else if sc.is(Scalar.F32) || sc.is(Scalar.F64) {
        let bits = if sc.is(Scalar.F32) { Scalar.U32 } else { Scalar.U64 }
        builder.emit(Operation.Ext(ExtOp.make(22u8, DataType.from_scalar(bits), v.slot)), bits, span)
        v = try builder.pop_value(span)
        sc = bits
    }
    if wf_param.is_scalar(sc) {
        builder.emit_value(Operation.Call(wf, alloc.vec.from_array([state_place.slot, v.slot])), DataType.from_scalar(Scalar.Unit), span)
        let _ = try builder.pop_value(span)
        return
    }
    if !builder.types.is_byte_view_data(wf_param) {
        // A scalar writer of another width: the frontend only pairs these with
        // scalar receivers, so this is a last resort that converts the value.
        let present(wf_sc) = wf_param.scalar() else { throw LoweringError.Unsupported(span) }
        builder.emit(Operation.Cast(sc, wf_sc, v.slot), wf_sc, span)
        let arg = try builder.pop_value(span)
        builder.emit_value(Operation.Call(wf, alloc.vec.from_array([state_place.slot, arg.slot])), DataType.from_scalar(Scalar.Unit), span)
        let _ = try builder.pop_value(span)
        return
    }
    if sc.is(Scalar.Usize) || sc.is(Scalar.Isize) {
        builder.emit(Operation.Cast(sc, Scalar.U64, v.slot), Scalar.U64, span)
        v = try builder.pop_value(span)
        sc = Scalar.U64
    }
    let width = sc.integer_width()
    if width == 0u32 { throw LoweringError.Unsupported(span) }
    // Byte-swapped big-endian bytes are the little-endian bytes.
    let ordered = if width == 8u32 { v } else {
        builder.emit(Operation.Ext(ExtOp.make(15u8, DataType.from_scalar(sc), v.slot, 0usize, 0usize, 2u8)), sc, span)
        try builder.pop_value(span)
    }
    let arr_ty = builder.types.array_data(ScalarArray(Scalar.U8, (width / 8u32) as usize))
    builder.emit_value(Operation.IntegerBigEndianBytes(sc, ordered.slot), arr_ty, span)
    let arr = try builder.pop_value(span)
    builder.emit(Operation.Integer(Scalar.Usize, 0u128), Scalar.Usize, span)
    let z = try builder.pop_value(span)
    let anon_bytes = builder.types.tracked_slice(SliceElement.Byte, SliceBacking.Anonymous)
    builder.emit_value(Operation.SliceRange(arr.slot, z.slot, none, false, DataType.from_scalar(Scalar.U8)), anon_bytes, span)
    let bytes = try builder.pop_value(span)
    builder.emit_value(Operation.Call(wf, alloc.vec.from_array([state_place.slot, bytes.slot])), DataType.from_scalar(Scalar.Unit), span)
    let _ = try builder.pop_value(span)
}

// Writes a constant of scalar `sc` (a tag, a length or a terminator byte).
fn emit_hash_constant<region r>(mut builder: Builder<region r>, wf: FunctionId, wf_param: DataType, state_place: Value, sc: Scalar, bits: u128, span: Span): Unit throws LoweringError {
    builder.emit(Operation.Integer(sc, bits), sc, span)
    let v = try builder.pop_value(span)
    try emit_hash_scalar(mut builder, wf, wf_param, state_place, v, span)
}

// `[u8]` hashes as `write_usize(len)` followed by the bytes.
fn emit_hash_byte_slice<region r>(mut builder: Builder<region r>, wf: FunctionId, wf_param: DataType, state_place: Value, bytes_val: Value, span: Span): Unit throws LoweringError {
    builder.emit(Operation.SliceLength(bytes_val.slot), Scalar.Usize, span)
    let len_v = try builder.pop_value(span)
    try emit_hash_scalar(mut builder, wf, wf_param, state_place, len_v, span)
    try emit_hash_bytes(mut builder, wf, wf_param, state_place, bytes_val, span)
}

// `Text` hashes as its bytes followed by a 0xff terminator.
fn emit_hash_text_bytes<region r>(mut builder: Builder<region r>, wf: FunctionId, wf_param: DataType, state_place: Value, bytes_val: Value, span: Span): Unit throws LoweringError {
    let base_vals = builder.values.len()
    let st_save = state_place
    let st_call = state_place
    builder.values.push(st_save)
    try emit_hash_bytes(mut builder, wf, wf_param, st_call, bytes_val, span)
    let st = try builder.pop_value(span)
    if builder.values.len() != base_vals { throw LoweringError.Inconsistent(span) }
    try emit_hash_constant(mut builder, wf, wf_param, st, Scalar.U8, 0xffu128, span)
}

// Feeds the bytes themselves, with no length: one `write` call, or one
// single-byte write each when only a scalar writer is available (this loop
// starts blocks, so callers keep any later-needed values on the stack).
fn emit_hash_bytes<region r>(mut builder: Builder<region r>, wf: FunctionId, wf_param: DataType, state_place: Value, bytes_val: Value, span: Span): Unit throws LoweringError {
    if builder.types.is_byte_view_data(wf_param) {
        builder.emit_value(Operation.Call(wf, alloc.vec.from_array([state_place.slot, bytes_val.slot])), DataType.from_scalar(Scalar.Unit), span)
        let _ = try builder.pop_value(span)
        return
    }
    builder.emit(Operation.SliceLength(bytes_val.slot), Scalar.Usize, span)
    let len_v = try builder.pop_value(span)
    builder.emit(Operation.Integer(Scalar.Usize, 0u128), Scalar.Usize, span)
    let zero = try builder.pop_value(span)
    let base_vals = builder.values.len()
    let done = builder.continuation(none, span)
    builder.values.push(zero)
    builder.values.push(len_v)
    builder.values.push(bytes_val)
    builder.values.push(state_place)
    let hdr = builder.continuation(none, span)
    let go_hdr = builder.edge(hdr)
    builder.values.truncate(base_vals)
    builder.close(Terminator.Jump(take go_hdr))
    builder.enter(hdr)
    let c_i = builder.values[base_vals]
    let c_len = builder.values[base_vals + 1usize]
    builder.emit(Operation.Compare(Comparison.Less, Scalar.Usize, c_i.slot, c_len.slot), Scalar.Bool, span)
    let in_b = try builder.pop_value(span)
    let step_blk = builder.continuation(none, span)
    let go_step = builder.edge(step_blk)
    builder.values.truncate(base_vals)
    let go_done = builder.edge(done)
    builder.close(Terminator.Branch(in_b.slot, take go_step, take go_done))
    builder.enter(step_blk)
    let s_i = builder.values[base_vals]
    let s_len = builder.values[base_vals + 1usize]
    let s_b = builder.values[base_vals + 2usize]
    let s_st = builder.values[base_vals + 3usize]
    builder.emit_value(Operation.SliceIndex(s_b.slot, s_i.slot, Scalar.Usize, DataType.from_scalar(Scalar.U8), false), DataType.from_scalar(Scalar.U8), span)
    let bv = try builder.pop_value(span)
    try emit_hash_scalar(mut builder, wf, wf_param, s_st, bv, span)
    builder.emit(Operation.Integer(Scalar.Usize, 1u128), Scalar.Usize, span)
    let one = try builder.pop_value(span)
    builder.emit(Operation.Arithmetic(Arithmetic.Add, Scalar.Usize, s_i.slot, one.slot), Scalar.Usize, span)
    let next_i = try builder.pop_value(span)
    builder.values.truncate(base_vals)
    builder.values.push(next_i)
    builder.values.push(s_len)
    builder.values.push(s_b)
    builder.values.push(s_st)
    let back = builder.edge(hdr)
    builder.close(Terminator.Jump(take back))
    builder.enter(done)
}

// The element pointee of an alloc.vec.List instance ({ ptr, len, cap, allocator }).
fn hash_list_element(read checked: List<CheckedModule>, read types: nylon_types.TypeStore, prod: ProductId): Pointee? {
    let def = read checked[prod.module_index].products[prod.index]
    if def.name.as_slice() == b"List" && def.fields.len() == 4usize,
        let present(fpt) = types.field_pointer_of(def.fields[0usize].field_type),
        let FieldType.Store(ft1) = def.fields[1usize].field_type, DataType.Store(ft1).is_scalar(Scalar.Usize),
        let FieldType.Store(ft2) = def.fields[2usize].field_type, DataType.Store(ft2).is_scalar(Scalar.Usize) {
        return present(fpt.pointee)
    }
    none
}

// The List<u8> inside an alloc.string.String instance.
fn hash_string_list(read checked: List<CheckedModule>, read types: nylon_types.TypeStore, prod: ProductId): ProductId? {
    let def = read checked[prod.module_index].products[prod.index]
    if def.name.as_slice() == b"String" && def.fields.len() == 1usize,
        let FieldType.Store(ft0) = def.fields[0usize].field_type,
        let present(inner) = types.product_of(DataType.Store(ft0)),
        let present(Pointee.Scalar(Scalar.U8)) = hash_list_element(checked, types, inner) {
        return present(inner)
    }
    none
}

fn hash_opaque_product(read checked: List<CheckedModule>, read types: nylon_types.TypeStore, prod: ProductId): bool {
    let def = read checked[prod.module_index].products[prod.index]
    if def.copyable { return false }
    for field in def.fields.as_slice() {
        if types.field_pointer_of(field.field_type).is_present() { return true }
        let ftid = field.field_type.id()
        if types.field_erased_pointer_of(field.field_type).is_present() ||
            types.byte_slice_pointer_of(DataType.Store(ftid)).is_present() ||
            types.field_erased_mut_write_of(field.field_type).is_present() { return true }
    }
    false
}

// A borrowed slice over a List place's live elements (BorrowedBytes for List<u8>).
fn hash_list_view<region r>(mut builder: Builder<region r>, read checked: List<CheckedModule>, list: ProductId, place: Value, span: Span): Value throws LoweringError {
    let present(pointee) = hash_list_element(checked, builder.types, list) else { throw LoweringError.Inconsistent(span) }
    let present(element) = SliceElement.from_pointee(pointee) else { throw LoweringError.Unsupported(span) }
    let ptr_dt = try field_data_type(mut builder.types, checked[list.module_index].products[list.index].fields[0usize].field_type, span)
    builder.emit_value(Operation.LoadField(list, 0usize, place.slot), ptr_dt, span)
    let data = try builder.pop_value(span)
    builder.emit_value(Operation.LoadField(list, 1usize, place.slot), DataType.from_scalar(Scalar.Usize), span)
    let length = try builder.pop_value(span)
    let view_ty = builder.types.backing_view(SliceBacking.Anonymous, element)
    builder.emit_value(Operation.Ext(ExtOp.make(8u8, view_ty, data.slot, length.slot)), view_ty, span)
    try builder.pop_value(span)
}

fn lower_hash_write<region r>(mut builder: Builder<region r>, read checked: List<CheckedModule>, wf: FunctionId, wf_param: DataType,
    state_place: Value, val_in: Value, span: Span): Unit throws LoweringError {
    var val = val_in
    if let present(st) = builder.types.stored_type(val.value_type), !owns_value(checked, builder.types, st) {
        if let present((_, _)) = builder.types.array_place(val.value_type) {}
        else { val = try builder.load(val, span) }
    }
    if builder.types.is_text_data(val.value_type) {
        let anon_bytes = builder.types.tracked_slice(SliceElement.Byte, SliceBacking.Anonymous)
        builder.emit_value(Operation.TextBytes(val.slot), anon_bytes, span)
        let tb = try builder.pop_value(span)
        try emit_hash_text_bytes(mut builder, wf, wf_param, state_place, tb, span)
        return
    }
    if let present(prod) = builder.types.read_byte_product_of(val.value_type) {
        // Byte-tail products (OsStr, CStr) hash as their byte slice.
        let anon_bytes = builder.types.tracked_slice(SliceElement.Byte, SliceBacking.Anonymous)
        builder.emit_value(Operation.ProjectByteTail(prod, val.slot), anon_bytes, span)
        let pb = try builder.pop_value(span)
        try emit_hash_byte_slice(mut builder, wf, wf_param, state_place, pb, span)
        return
    }
    if builder.types.is_byte_view_data(val.value_type) || builder.types.mutable_bytes_of(val.value_type).is_present() {
        let anon_bytes = builder.types.tracked_slice(SliceElement.Byte, SliceBacking.Anonymous)
        let bval = if val.value_type.is(anon_bytes) { val } else {
            builder.emit_value(Operation.Ext(ExtOp.make(3u8, anon_bytes, val.slot)), anon_bytes, span)
            try builder.pop_value(span)
        }
        try emit_hash_byte_slice(mut builder, wf, wf_param, state_place, bval, span)
        return
    }
    if let present(elem_ty) = builder.types.slice_element_of(val.value_type) {
        builder.emit(Operation.SliceLength(val.slot), Scalar.Usize, span)
        let len_v = try builder.pop_value(span)
        try emit_hash_scalar(mut builder, wf, wf_param, state_place, len_v, span)
        builder.emit(Operation.Integer(Scalar.Usize, 0u128), Scalar.Usize, span)
        let zero = try builder.pop_value(span)
        let base_vals = builder.values.len()
        let done = builder.continuation(none, span)
        builder.values.push(zero)
        builder.values.push(len_v)
        builder.values.push(val)
        builder.values.push(state_place)
        let hdr = builder.continuation(none, span)
        let go_hdr = builder.edge(hdr)
        builder.values.truncate(base_vals)
        builder.close(Terminator.Jump(take go_hdr))
        builder.enter(hdr)
        let c_i = builder.values[base_vals]
        let c_len = builder.values[base_vals + 1usize]
        builder.emit(Operation.Compare(Comparison.Less, Scalar.Usize, c_i.slot, c_len.slot), Scalar.Bool, span)
        let in_b = try builder.pop_value(span)
        let step_blk = builder.continuation(none, span)
        let go_step = builder.edge(step_blk)
        builder.values.truncate(base_vals)
        let go_done = builder.edge(done)
        builder.close(Terminator.Branch(in_b.slot, take go_step, take go_done))
        builder.enter(step_blk)
        let s_i = builder.values[base_vals]
        let s_len = builder.values[base_vals + 1usize]
        let s_sl = builder.values[base_vals + 2usize]
        let s_st = builder.values[base_vals + 3usize]
        // Owned elements (enums, optionals of owned products) are viewed in
        // place rather than copied out of the slice.
        let el_val = if let present(ep) = builder.types.product_of(elem_ty) {
            builder.emit_value(Operation.Ext(ExtOp(21u8, 0u8, 1u8, Scalar.Unit, ep.module_index, ep.index, s_sl.slot, s_i.slot, 0usize)), builder.types.place(Pointee.Product(ep), PointerAccess.Read), span)
            try builder.pop_value(span)
        } else {
            try lower_read_slice_element(mut builder, checked, s_sl, s_i, elem_ty, span)
            try builder.pop_value(span)
        }
        // Keep the loop values across the call: hashing an element may start new blocks.
        builder.values.truncate(base_vals)
        builder.values.push(s_i)
        builder.values.push(s_len)
        builder.values.push(s_sl)
        let st_for_call = s_st
        builder.values.push(s_st)
        try lower_hash_write(mut builder, checked, wf, wf_param, st_for_call, el_val, span)
        let r_st = try builder.pop_value(span)
        let r_sl = try builder.pop_value(span)
        let r_len = try builder.pop_value(span)
        let r_i = try builder.pop_value(span)
        builder.emit(Operation.Integer(Scalar.Usize, 1u128), Scalar.Usize, span)
        let one = try builder.pop_value(span)
        builder.emit(Operation.Arithmetic(Arithmetic.Add, Scalar.Usize, r_i.slot, one.slot), Scalar.Usize, span)
        let next_i = try builder.pop_value(span)
        builder.values.truncate(base_vals)
        builder.values.push(next_i)
        builder.values.push(r_len)
        builder.values.push(r_sl)
        builder.values.push(r_st)
        let back = builder.edge(hdr)
        builder.close(Terminator.Jump(take back))
        builder.enter(done)
        return
    }
    if let present(arr) = builder.types.array_or_place(val.value_type) {
        if arr.element.is(Scalar.U8) {
            builder.emit(Operation.Integer(Scalar.Usize, 0u128), Scalar.Usize, span)
            let z = try builder.pop_value(span)
            let anon_bytes = builder.types.tracked_slice(SliceElement.Byte, SliceBacking.Anonymous)
            builder.emit_value(Operation.SliceRange(val.slot, z.slot, none, false, DataType.from_scalar(Scalar.U8)), anon_bytes, span)
            let bs = try builder.pop_value(span)
            try emit_hash_byte_slice(mut builder, wf, wf_param, state_place, bs, span)
            return
        }
        // `[T; N]` hashes as its slice view: length first.
        builder.emit(Operation.Integer(Scalar.Usize, arr.count as u128), Scalar.Usize, span)
        let len_v = try builder.pop_value(span)
        try emit_hash_scalar(mut builder, wf, wf_param, state_place, len_v, span)
        builder.emit(Operation.Integer(Scalar.Usize, 0u128), Scalar.Usize, span)
        let zero = try builder.pop_value(span)
        let base_vals = builder.values.len()
        let done = builder.continuation(none, span)
        builder.values.push(zero)
        builder.values.push(len_v)
        builder.values.push(val)
        builder.values.push(state_place)
        let hdr = builder.continuation(none, span)
        let go_hdr = builder.edge(hdr)
        builder.values.truncate(base_vals)
        builder.close(Terminator.Jump(take go_hdr))
        builder.enter(hdr)
        let c_i = builder.values[base_vals]
        let c_len = builder.values[base_vals + 1usize]
        builder.emit(Operation.Compare(Comparison.Less, Scalar.Usize, c_i.slot, c_len.slot), Scalar.Bool, span)
        let in_b = try builder.pop_value(span)
        let step_blk = builder.continuation(none, span)
        let go_step = builder.edge(step_blk)
        builder.values.truncate(base_vals)
        let go_done = builder.edge(done)
        builder.close(Terminator.Branch(in_b.slot, take go_step, take go_done))
        builder.enter(step_blk)
        let s_i = builder.values[base_vals]
        let s_len = builder.values[base_vals + 1usize]
        let s_arr = builder.values[base_vals + 2usize]
        let s_st = builder.values[base_vals + 3usize]
        builder.emit_value(Operation.SliceIndex(s_arr.slot, s_i.slot, Scalar.Usize, DataType.from_scalar(arr.element), false), DataType.from_scalar(arr.element), span)
        let el_val = try builder.pop_value(span)
        // Keep the loop values across the call: hashing an element may start new blocks.
        builder.values.truncate(base_vals)
        builder.values.push(s_i)
        builder.values.push(s_len)
        builder.values.push(s_arr)
        let st_for_call = s_st
        builder.values.push(s_st)
        try lower_hash_write(mut builder, checked, wf, wf_param, st_for_call, el_val, span)
        let r_st = try builder.pop_value(span)
        let r_arr = try builder.pop_value(span)
        let r_len = try builder.pop_value(span)
        let r_i = try builder.pop_value(span)
        builder.emit(Operation.Integer(Scalar.Usize, 1u128), Scalar.Usize, span)
        let one = try builder.pop_value(span)
        builder.emit(Operation.Arithmetic(Arithmetic.Add, Scalar.Usize, r_i.slot, one.slot), Scalar.Usize, span)
        let next_i = try builder.pop_value(span)
        builder.values.truncate(base_vals)
        builder.values.push(next_i)
        builder.values.push(r_len)
        builder.values.push(r_arr)
        builder.values.push(r_st)
        let back = builder.edge(hdr)
        builder.close(Terminator.Jump(take back))
        builder.enter(done)
        return
    }
    if let present(prod) = builder.types.product_or_place(val.value_type) {
        if prod.module_index >= checked.len() || prod.index >= checked[prod.module_index].products.len() { throw LoweringError.Unsupported(span) }
        var p_val = if val.root.is_present() { try builder.read_value(val, span, false) } else { val }
        if builder.types.stored_type(p_val.value_type).is_none() && !checked[prod.module_index].products[prod.index].copyable {
            try builder.address(p_val, span)
            p_val = try builder.pop_value(span)
        }
        let is_place = builder.types.stored_type(p_val.value_type).is_present()
        // List<T> hashes exactly like its slice view (length, then each element).
        if is_place && hash_list_element(checked, builder.types, prod).is_present() {
            let view = try hash_list_view(mut builder, checked, prod, p_val, span)
            try lower_hash_write(mut builder, checked, wf, wf_param, state_place, view, span)
            return
        }
        // String hashes as its Text: the bytes, then 0xff.
        if is_place, let present(inner) = hash_string_list(checked, builder.types, prod) {
            builder.emit_value(Operation.ProjectStorage(prod, 0usize, p_val.slot), builder.types.place(Pointee.Product(inner), PointerAccess.Read), span)
            let list_place = try builder.pop_value(span)
            let bytes = try hash_list_view(mut builder, checked, inner, list_place, span)
            let anon_bytes = builder.types.tracked_slice(SliceElement.Byte, SliceBacking.Anonymous)
            if !bytes.value_type.is(anon_bytes) { throw LoweringError.Inconsistent(span) }
            try emit_hash_text_bytes(mut builder, wf, wf_param, state_place, bytes, span)
            return
        }
        // Any other owned product that holds a raw pointer (Map, Heap, ...)
        // cannot be hashed by structure: its address would make equal values
        // hash differently. It contributes nothing, as it always has.
        if hash_opaque_product(checked, builder.types, prod) { return }
        // Plain products and tuples hash each field in turn; no fields, no bytes.
        let pfields = read checked[prod.module_index].products[prod.index].fields
        if pfields.is_empty() { return }
        var cur_p_val = p_val
        var cur_st = state_place
        for fi in 0usize..pfields.len() {
            let fdt = try field_data_type(mut builder.types, pfields[fi].field_type, span)
            let p_slot = cur_p_val.slot
            let p_save = cur_p_val
            let st_save = cur_st
            let st_for_call = cur_st
            let fv = if is_place {
                if let present(fp) = builder.types.product_of(fdt), !checked[fp.module_index].products[fp.index].copyable {
                    builder.emit_value(Operation.ProjectStorage(prod, fi, p_slot), builder.types.place(Pointee.Product(fp), PointerAccess.Read), span)
                    try builder.pop_value(span)
                } else if let present(fe) = builder.types.enumeration_of(fdt), !checked[fe.module_index].enumerations[fe.index].copyable {
                    builder.emit_value(Operation.ProjectStorage(prod, fi, p_slot), builder.types.place(Pointee.Enumeration(fe), PointerAccess.Read), span)
                    try builder.pop_value(span)
                } else if let present(arr) = builder.types.array_of(fdt) {
                    builder.emit_value(Operation.ProjectStorage(prod, fi, p_slot), builder.types.place(Pointee.Array(arr), PointerAccess.Read), span)
                    try builder.pop_value(span)
                } else if let present(CopyPayload.Product(op)) = builder.types.optional_payload_of(fdt), !checked[op.module_index].products[op.index].copyable {
                    builder.emit_value(Operation.ProjectOptionalField(op, prod, fi, p_slot), builder.types.optional_cell(op, PointerAccess.Mut), span)
                    try builder.pop_value(span)
                } else {
                    builder.emit_value(Operation.LoadField(prod, fi, p_slot), fdt, span)
                    try builder.pop_value(span)
                }
            } else {
                builder.emit_value(Operation.Project(prod, fi, p_slot), fdt, span)
                try builder.pop_value(span)
            }
            let has_more = fi + 1usize < pfields.len()
            if has_more {
                builder.values.push(p_save)
                builder.values.push(st_save)
            }
            try lower_hash_write(mut builder, checked, wf, wf_param, st_for_call, fv, span)
            if has_more {
                cur_st = try builder.pop_value(span)
                cur_p_val = try builder.pop_value(span)
            }
        }
        return
    }
    if (builder.types.optional_payload_of(val.value_type).is_present() || (if let present((_, acc)) = builder.types.optional_cell_of(val.value_type), let PointerAccess.Mut = acc { true } else { false })) {
        var o_val = val
        if o_val.root.is_present(), let present(op) = builder.types.optional_payload_of(o_val.value_type) {
            if let CopyPayload.Product(_) = op {
                try builder.borrow_owned_optional(o_val, span)
                o_val = try builder.pop_value(span)
            } else if let CopyPayload.Enumeration(eid) = op, !checked[eid.module_index].enumerations[eid.index].copyable,
                let present(oroot) = o_val.root {
                builder.emit_value(Operation.BorrowOwned(oroot, false), o_val.value_type, span)
                let bv = try builder.pop_value(span)
                let re_ty = builder.types.optional_data(CopyPayload.ReadEnumeration(eid))
                builder.emit_value(Operation.Ext(ExtOp(26u8, 1u8, 1u8, Scalar.Unit, eid.module_index, eid.index, bv.slot, eid.module_index, eid.index)), re_ty, span)
                o_val = try builder.pop_value(span)
            } else if let present(oroot) = o_val.root {
                builder.emit_value(Operation.BorrowOwned(oroot, false), o_val.value_type, span)
                let bv = try builder.pop_value(span)
                builder.emit_value(Operation.Ext(ExtOp.make(5u8, o_val.value_type, bv.slot)), o_val.value_type, span)
                o_val = try builder.pop_value(span)
            }
        }
        let base_vals = builder.values.len()
        let done = builder.continuation(none, span)
        builder.values.push(state_place)
        let some_blk = if let present((prod, acc)) = builder.types.optional_cell_of(o_val.value_type), let PointerAccess.Mut = acc {
            builder.continuation(none, span, false, alloc.vec.from_array([builder.types.place(Pointee.Product(prod), PointerAccess.Read)]))
        } else if let present(op) = builder.types.optional_payload_of(o_val.value_type) {
            builder.continuation(present(builder.types.copy_value_type(op)), span)
        } else { throw LoweringError.Inconsistent(span) }
        let none_blk = builder.continuation(none, span)
        let e_some = builder.edge(some_blk)
        let e_none = builder.edge(none_blk)
        builder.values.truncate(base_vals)
        if let present((prod, acc)) = builder.types.optional_cell_of(o_val.value_type), let PointerAccess.Mut = acc {
            builder.close(Terminator.BranchOptionalCell(prod, o_val.slot, take e_some, take e_none))
        } else if let present(op) = builder.types.optional_payload_of(o_val.value_type) {
            builder.close(Terminator.SwitchOptional(op, o_val.slot, take e_some, take e_none))
        } else { throw LoweringError.Inconsistent(span) }
        // `T?`: u8 0 for none; u8 1 then the payload for present.
        builder.enter(none_blk)
        let st_n = try builder.pop_value(span)
        try emit_hash_constant(mut builder, wf, wf_param, st_n, Scalar.U8, 0u128, span)
        let j1 = builder.edge(done)
        builder.close(Terminator.Jump(take j1))
        if let present((_, acc)) = builder.types.optional_cell_of(o_val.value_type), let PointerAccess.Mut = acc { builder.enter(some_blk, 1usize) } else { builder.enter(some_blk) }
        let pay_v = try builder.pop_value(span)
        let st_s = try builder.pop_value(span)
        try emit_hash_constant(mut builder, wf, wf_param, st_s, Scalar.U8, 1u128, span)
        try lower_hash_write(mut builder, checked, wf, wf_param, st_s, pay_v, span)
        let j2 = builder.edge(done)
        builder.close(Terminator.Jump(take j2))
        builder.enter(done)
        return
    }
    if let present(out_ty) = builder.types.outcome_of(val.value_type) {
        var o_val = val
        if let present(oroot) = o_val.root {
            builder.emit_value(Operation.BorrowOwned(oroot, false), o_val.value_type, span)
            let bv = try builder.pop_value(span)
            builder.emit_value(Operation.Ext(ExtOp.make(5u8, o_val.value_type, bv.slot)), o_val.value_type, span)
            o_val = try builder.pop_value(span)
        }
        let ok_ty = builder.types.effect_value_type(out_ty.ok)
        let err_ty = builder.types.effect_value_type(out_ty.err)
        let base_vals = builder.values.len()
        let done = builder.continuation(none, span)
        builder.values.push(state_place)
        let ok_blk = builder.continuation(present(ok_ty), span)
        let err_blk = builder.continuation(present(err_ty), span)
        let e_ok = builder.edge(ok_blk)
        let e_err = builder.edge(err_blk)
        builder.values.truncate(base_vals)
        builder.close(Terminator.SwitchOutcome(out_ty, o_val.slot, take e_ok, take e_err))
        // Outcome: u8 0 then the value for success; u8 1 then the error.
        builder.enter(ok_blk)
        let ok_v = try builder.pop_value(span)
        let st_ok = try builder.pop_value(span)
        try emit_hash_constant(mut builder, wf, wf_param, st_ok, Scalar.U8, 0u128, span)
        try lower_hash_write(mut builder, checked, wf, wf_param, st_ok, ok_v, span)
        let j1 = builder.edge(done)
        builder.close(Terminator.Jump(take j1))
        builder.enter(err_blk)
        let err_v = try builder.pop_value(span)
        let st_err = try builder.pop_value(span)
        try emit_hash_constant(mut builder, wf, wf_param, st_err, Scalar.U8, 1u128, span)
        try lower_hash_write(mut builder, checked, wf, wf_param, st_err, err_v, span)
        let j2 = builder.edge(done)
        builder.close(Terminator.Jump(take j2))
        builder.enter(done)
        return
    }
    if let present(owner) = builder.types.enumeration_or_read_place(val.value_type) {
        // Enums hash like a derived `Hash`: `write_usize(variant ordinal)`, then
        // each payload field in turn. Hand-written impls (Ordering, ...) differ.
        let enum_def = read checked[owner.module_index].enumerations[owner.index]
        if !enum_def.has_payloads {
            var ordinal_tags = true
            for ordinal in 0usize..enum_def.variants.len() {
                if enum_def.variants[ordinal].discriminant_bits != ordinal as u128 { ordinal_tags = false; break }
            }
            if enum_def.variants.len() <= 1usize {
                try emit_hash_constant(mut builder, wf, wf_param, state_place, Scalar.Usize, 0u128, span)
                return
            }
            if ordinal_tags, let present(tag) = enum_def.representation.tag() {
                builder.emit(Operation.Cast(tag, Scalar.U64, val.slot), Scalar.U64, span)
                let tv = try builder.pop_value(span)
                try emit_hash_scalar(mut builder, wf, wf_param, state_place, tv, span)
                return
            }
        }
        var ev = val
        if ev.root.is_present() { ev = try builder.read_value(ev, span, false) }
        var cur_state_place = state_place
        let state_place_ty = cur_state_place.value_type
        let is_read = if let present(_) = builder.types.read_enumeration_place(ev.value_type) { true } else { false }
        let base_vals = builder.values.len()
        let done = builder.continuation(none, span)
        for ordinal in 0usize..enum_def.variants.len() {
            let vtypes = read enum_def.variants[ordinal].types
            let ev_slot = ev.slot
            let ev_c = ev
            let st_c1 = cur_state_place
            let st_c2 = cur_state_place
            builder.values.push(st_c1)
            // A read branch passes the variant's fields as the target's leading
            // parameters; a by-value branch passes them after the carried values.
            var read_fields = List<DataType>()
            if is_read {
                for fty in vtypes.as_slice() {
                    read_fields.push(if owns_value(checked, builder.types, fty) { builder.types.borrowed_field(fty) } else { fty })
                }
            }
            let read_count = read_fields.len()
            let ok_blk = builder.continuation(none, span, false, take read_fields)
            if !is_read {
                for fty in vtypes.as_slice() { builder.blocks[ok_blk].parameters.push(fty) }
            }
            let e_yes = builder.edge(ok_blk)
            builder.values.truncate(base_vals)
            builder.values.push(ev_c)
            builder.values.push(st_c2)
            let next_blk = builder.continuation(none, span)
            let e_no = builder.edge(next_blk)
            builder.values.truncate(base_vals)
            if is_read {
                builder.close(Terminator.BranchReadVariant(owner, ordinal, ev_slot, take e_yes, take e_no))
            } else {
                builder.close(Terminator.BranchVariant(owner, ordinal, ev_slot, take e_yes, take e_no))
            }
            // `enter` puts leading (prefix) parameters on top of the value stack,
            // so both forms pop the fields first, then the carried state.
            if is_read { builder.enter(ok_blk, read_count) } else { builder.enter(ok_blk) }
            var vfields = with_capacity<Value>(vtypes.len())
            for _ in 0usize..vtypes.len() { vfields.push(try builder.pop_value(span)) }
            vfields.reverse()
            var cur_st = try builder.pop_value(span)
            let st_tag = cur_st
            try emit_hash_constant(mut builder, wf, wf_param, st_tag, Scalar.Usize, ordinal as u128, span)
            for fi in 0usize..vfields.len() {
                let fv = vfields[fi]
                let rem = vfields.len() - fi - 1usize
                let st_call = cur_st
                let st_save = cur_st
                if rem > 0usize {
                    builder.values.push(st_save)
                    for k in (fi + 1usize)..vfields.len() {
                        let vk = vfields[k]
                        builder.values.push(vk)
                    }
                }
                try lower_hash_write(mut builder, checked, wf, wf_param, st_call, fv, span)
                if rem > 0usize {
                    var rev_idx = vfields.len()
                    for _ in 0usize..rem {
                        rev_idx -= 1usize
                        vfields[rev_idx] = try builder.pop_value(span)
                    }
                    cur_st = try builder.pop_value(span)
                }
            }
            let j_done = builder.edge(done)
            builder.close(Terminator.Jump(take j_done))
            builder.enter(next_blk)
            cur_state_place = try builder.pop_value(span)
            ev = try builder.pop_value(span)
            if ordinal + 1usize == enum_def.variants.len() {
                let j_last = builder.edge(done)
                builder.close(Terminator.Jump(take j_last))
            }
        }
        builder.enter(done)
        return
    }
    // Raw pointers hash their address with `write_usize`, as `ptr<T>` does.
    if let present(_) = builder.types.pointer_of(val.value_type) {
        builder.emit(Operation.Ext(ExtOp.make(1u8, DataType.from_scalar(Scalar.Usize), val.slot)), Scalar.Usize, span)
        let pv = try builder.pop_value(span)
        try emit_hash_scalar(mut builder, wf, wf_param, state_place, pv, span)
        return
    }
    // A nullable byte-slice pointer is the representation of `[u8]?`: hash it
    // like `T?` over `[u8]` (u8 0 for none; u8 1, length, bytes for present).
    if let present(acc) = builder.types.byte_slice_pointer_of(val.value_type) {
        let ptr_ty = nylon_types.ThinPointer(acc, Pointee.Scalar(Scalar.U8))
        let ptr_dt = builder.types.thin_pointer(ptr_ty)
        builder.emit_value(Operation.Ext(ExtOp.make(25u8, ptr_dt, val.slot)), ptr_dt, span)
        let rp = try builder.pop_value(span)
        builder.emit_value(Operation.NullPointer(ptr_ty), ptr_dt, span)
        let np = try builder.pop_value(span)
        builder.emit(Operation.PointerEqual(true, rp.slot, np.slot), Scalar.Bool, span)
        let is_null = try builder.pop_value(span)
        let base_vals = builder.values.len()
        let done = builder.continuation(none, span)
        let null_b = builder.continuation(none, span)
        let nonnull_b = builder.continuation(none, span)
        builder.values.push(val)
        builder.values.push(state_place)
        let gn = builder.edge(null_b)
        let gnn = builder.edge(nonnull_b)
        builder.values.truncate(base_vals)
        builder.close(Terminator.Branch(is_null.slot, take gn, take gnn))
        builder.enter(null_b)
        let st_n = try builder.pop_value(span)
        let _ = try builder.pop_value(span)
        try emit_hash_constant(mut builder, wf, wf_param, st_n, Scalar.U8, 0u128, span)
        let j1 = builder.edge(done)
        builder.close(Terminator.Jump(take j1))
        builder.enter(nonnull_b)
        let st_nn = try builder.pop_value(span)
        let v_nn = try builder.pop_value(span)
        try emit_hash_constant(mut builder, wf, wf_param, st_nn, Scalar.U8, 1u128, span)
        let anon_bytes = builder.types.tracked_slice(SliceElement.Byte, SliceBacking.Anonymous)
        builder.emit_value(Operation.RawToByteSlice(v_nn.slot), anon_bytes, span)
        let bs = try builder.pop_value(span)
        try emit_hash_byte_slice(mut builder, wf, wf_param, st_nn, bs, span)
        let j2 = builder.edge(done)
        builder.close(Terminator.Jump(take j2))
        builder.enter(done)
        return
    }
    if val.value_type.scalar().is_present() {
        // Unit and Never write nothing; u128/i128 write 16 bytes (low half first),
        // exactly `write_u128`; floats (no library impl) write their bits.
        try emit_hash_scalar(mut builder, wf, wf_param, state_place, val, span)
        return
    }
    if builder.types.product_of(val.value_type).is_none() && builder.types.enumeration_of(val.value_type).is_none() &&
        builder.types.read_atomic_of(val.value_type).is_none() && !builder.types.is_ordering(val.value_type) &&
        builder.types.callable_of(val.value_type).is_none() && builder.types.erased_of(val.value_type).is_none() &&
        builder.types.read_byte_product_of(val.value_type).is_none() && builder.types.optional_cell_of(val.value_type).is_none() &&
        !builder.types.is_raw_byte_pointer(val.value_type) &&
        builder.types.array_of(val.value_type).is_none() && builder.types.optional_payload_of(val.value_type).is_none() &&
        builder.types.outcome_of(val.value_type).is_none() &&
        builder.types.text_backing_of(val.value_type).is_none() && builder.types.mutable_bytes_of(val.value_type).is_none() &&
        builder.types.tracked_slice_of(val.value_type).is_none() && builder.types.region_product_of(val.value_type).is_none() &&
        builder.types.exclusive_byte_descriptor_of(val.value_type).is_none(),
        let DataType.Store(id) = val.value_type {
        if checked.is_empty() || !builder.types.contains(id) { throw LoweringError.Inconsistent(span) }
        if let present(sc) = store_builtin_scalar(id) {
            if sc.is(Scalar.Unit) || sc.is(Scalar.Never) { return }
            let st = DataType.from_scalar(sc)
            builder.emit_value(Operation.Ext(ExtOp.make(3u8, st, val.slot)), st, span)
            let sv = try builder.pop_value(span)
            try emit_hash_scalar(mut builder, wf, wf_param, state_place, sv, span)
            return
        }
        if builder.types.is_pointer(id) {
            let pty = builder.types.thin_pointer(nylon_types.ThinPointer(PointerAccess.Read, Pointee.Scalar(Scalar.U8)))
            builder.emit_value(Operation.Ext(ExtOp.make(3u8, pty, val.slot)), pty, span)
            let pv = try builder.pop_value(span)
            builder.emit(Operation.Ext(ExtOp.make(1u8, DataType.from_scalar(Scalar.Usize), pv.slot)), Scalar.Usize, span)
            let addr = try builder.pop_value(span)
            try emit_hash_scalar(mut builder, wf, wf_param, state_place, addr, span)
            return
        }
        if builder.types.is_slice(id), let present(elem_id) = builder.types.slice_element(id) {
            let sty = builder.types.tracked_slice(SliceElement.Store(elem_id), SliceBacking.Anonymous)
            builder.emit_value(Operation.Ext(ExtOp.make(3u8, sty, val.slot)), sty, span)
            let sv = try builder.pop_value(span)
            try lower_hash_write(mut builder, checked, wf, wf_param, state_place, sv, span)
            return
        }
        let present(lay) = nylon_types.store.layout.object_layout(builder.types, id) else { throw LoweringError.Unsupported(span) }
        if lay.size == 0u64 { return }
        let (place, sz) = try spill_store_value(mut builder, checked, val, span)
        if builder.types.is_array(id), let present((elem_id, count)) = builder.types.array_parts(id) {
            let eptr_ty = builder.types.ensure_thin_pointer(nylon_types.ThinPointer(PointerAccess.Read, Pointee.Store(elem_id)))
            let sty = builder.types.tracked_slice(SliceElement.Store(elem_id), SliceBacking.Anonymous)
            builder.emit_value(Operation.Ext(ExtOp.make(3u8, eptr_ty, place.slot)), eptr_ty, span)
            let ep = try builder.pop_value(span)
            builder.emit(Operation.Integer(Scalar.Usize, count as u128), Scalar.Usize, span)
            let len_v = try builder.pop_value(span)
            builder.emit_value(Operation.Ext(ExtOp.make(8u8, sty, ep.slot, len_v.slot)), sty, span)
            let sv = try builder.pop_value(span)
            try lower_hash_write(mut builder, checked, wf, wf_param, state_place, sv, span)
            return
        }
        let u8_ptr = builder.types.thin_pointer(nylon_types.ThinPointer(PointerAccess.Read, Pointee.Scalar(Scalar.U8)))
        builder.emit_value(Operation.Ext(ExtOp.make(3u8, u8_ptr, place.slot)), u8_ptr, span)
        var cur_ptr = try builder.pop_value(span)
        var cur_st = state_place
        if builder.types.is_product(id) && !builder.types.is_sum(id) {
            var field_tys = List<nylon_types.TypeId>()
            for f in builder.types.product(id).fields.as_slice() { let copied = f.ty; field_tys.push(copied) }
            if !field_tys.is_empty() && lay.fields.len() == field_tys.len() {
                for fi in 0usize..field_tys.len() {
                    let fty = DataType.Store(field_tys[fi])
                    builder.emit(Operation.Integer(Scalar.Usize, lay.fields[fi] as u128), Scalar.Usize, span)
                    let off_v = try builder.pop_value(span)
                    builder.emit_value(Operation.Ext(ExtOp.make(4u8, DataType.from_scalar(Scalar.U8), cur_ptr.slot, off_v.slot)), u8_ptr, span)
                    let fp = try builder.pop_value(span)
                    builder.emit_value(Operation.Ext(ExtOp.make(5u8, fty, fp.slot)), fty, span)
                    let fv = try builder.pop_value(span)
                    builder.values.push(cur_ptr)
                    let st_arg = cur_st
                    builder.values.push(cur_st)
                    try lower_hash_write(mut builder, checked, wf, wf_param, st_arg, fv, span)
                    cur_st = try builder.pop_value(span)
                    cur_ptr = try builder.pop_value(span)
                }
                return
            }
        }
        builder.emit(Operation.Integer(Scalar.Usize, sz as u128), Scalar.Usize, span)
        let sz_v = try builder.pop_value(span)
        let anon_bytes = builder.types.tracked_slice(SliceElement.Byte, SliceBacking.Anonymous)
        builder.emit_value(Operation.Ext(ExtOp.make(8u8, anon_bytes, cur_ptr.slot, sz_v.slot)), anon_bytes, span)
        let bs = try builder.pop_value(span)
        try emit_hash_byte_slice(mut builder, wf, wf_param, cur_st, bs, span)
        return
    }
    throw LoweringError.Unsupported(span)
}

fn emit_is_ascii_ws<region r>(mut builder: Builder<region r>, b: Value, span: Span): Value throws LoweringError {
    builder.emit(Operation.Integer(Scalar.U8, 0x20u128), Scalar.U8, span)
    let sp = try builder.pop_value(span)
    builder.emit(Operation.Integer(Scalar.U8, 0x09u128), Scalar.U8, span)
    let tab = try builder.pop_value(span)
    builder.emit(Operation.Integer(Scalar.U8, 0x0au128), Scalar.U8, span)
    let nl = try builder.pop_value(span)
    builder.emit(Operation.Integer(Scalar.U8, 0x0cu128), Scalar.U8, span)
    let ff = try builder.pop_value(span)
    builder.emit(Operation.Integer(Scalar.U8, 0x0du128), Scalar.U8, span)
    let cr = try builder.pop_value(span)
    builder.emit(Operation.Compare(Comparison.Equal, Scalar.U8, b.slot, sp.slot), Scalar.Bool, span)
    let c0 = try builder.pop_value(span)
    builder.emit(Operation.Compare(Comparison.Equal, Scalar.U8, b.slot, tab.slot), Scalar.Bool, span)
    let c1 = try builder.pop_value(span)
    builder.emit(Operation.Compare(Comparison.Equal, Scalar.U8, b.slot, nl.slot), Scalar.Bool, span)
    let c2 = try builder.pop_value(span)
    builder.emit(Operation.Compare(Comparison.Equal, Scalar.U8, b.slot, ff.slot), Scalar.Bool, span)
    let c3 = try builder.pop_value(span)
    builder.emit(Operation.Compare(Comparison.Equal, Scalar.U8, b.slot, cr.slot), Scalar.Bool, span)
    let c4 = try builder.pop_value(span)
    builder.emit(Operation.Bitwise(Bitwise.Or, Scalar.Bool, c0.slot, c1.slot), Scalar.Bool, span)
    let o1 = try builder.pop_value(span)
    builder.emit(Operation.Bitwise(Bitwise.Or, Scalar.Bool, c2.slot, c3.slot), Scalar.Bool, span)
    let o2 = try builder.pop_value(span)
    builder.emit(Operation.Bitwise(Bitwise.Or, Scalar.Bool, o1.slot, o2.slot), Scalar.Bool, span)
    let o3 = try builder.pop_value(span)
    builder.emit(Operation.Bitwise(Bitwise.Or, Scalar.Bool, o3.slot, c4.slot), Scalar.Bool, span)
    try builder.pop_value(span)
}

fn field_type_at(mut types: nylon_types.TypeStore, read fields: List<frontend.ProductField>, index: usize, span: Span): DataType throws LoweringError {
    if index >= fields.len() { throw LoweringError.Unsupported(span) }
    try field_data_type(mut types, fields[index].field_type, span)
}

fn lower_text_split<region r>(mut builder: Builder<region r>, read checked: List<CheckedModule>, kind: u8, recv: Value, arg_opt: Value?, fact_res: DataType?, span: Span): Unit throws LoweringError {
    if kind == 3u8 {
        let present(pat_in) = arg_opt else { throw LoweringError.Inconsistent(span) }
        let present(fr_dt) = fact_res else { throw LoweringError.Inconsistent(span) }
        let present(CopyPayload.Product(tuple_id)) = builder.types.optional_payload_of(fr_dt) else { throw LoweringError.Inconsistent(span) }
        if tuple_id.module_index >= checked.len() || tuple_id.index >= checked[tuple_id.module_index].products.len() { throw LoweringError.Unsupported(span) }
        let tfields = read checked[tuple_id.module_index].products[tuple_id.index].fields
        let f0_ty = try field_type_at(mut builder.types, tfields, 0usize, span)
        let f1_ty = try field_type_at(mut builder.types, tfields, 1usize, span)
        let anon_bytes = builder.types.tracked_slice(SliceElement.Byte, SliceBacking.Anonymous)
        builder.emit_value(Operation.TextBytes(recv.slot), anon_bytes, span)
        let hay = try builder.pop_value(span)
        let pat_b = if pat_in.value_type.is_scalar(Scalar.Char) {
            try encode_char_utf8_bytes(mut builder, pat_in, span)
        } else if builder.types.is_text_data(pat_in.value_type) {
            builder.emit_value(Operation.TextBytes(pat_in.slot), anon_bytes, span)
            try builder.pop_value(span)
        } else if pat_in.value_type.is_scalar(Scalar.U8) {
            let arr_ty = ScalarArray(Scalar.U8, 4usize)
            builder.emit(Operation.Integer(Scalar.U8, 0u128), Scalar.U8, span)
            let z8 = try builder.pop_value(span)
            let arr_dt = builder.types.array_data(arr_ty)
            builder.emit_value(Operation.ConstructArray(arr_ty, alloc.vec.from_array([pat_in.slot, z8.slot, z8.slot, z8.slot])), arr_dt, span)
            let a1 = try builder.pop_value(span)
            builder.emit(Operation.Integer(Scalar.Usize, 0u128), Scalar.Usize, span)
            let z0 = try builder.pop_value(span)
            builder.emit(Operation.Integer(Scalar.Usize, 1u128), Scalar.Usize, span)
            let l1 = try builder.pop_value(span)
            builder.emit_value(Operation.SliceRange(a1.slot, z0.slot, present(l1.slot), false, DataType.from_scalar(Scalar.U8)), anon_bytes, span)
            try builder.pop_value(span)
        } else { pat_in }
        builder.emit(Operation.SliceLength(pat_b.slot), Scalar.Usize, span)
        let plen = try builder.pop_value(span)
        let base_vals = builder.values.len()
        let hay_c = hay
        let pat_b_c = pat_b
        builder.values.push(hay)
        builder.values.push(pat_b)
        builder.values.push(plen)
        try lower_byte_view_op(mut builder, hay_c, pat_b_c, 3u8, none, span)
        let idx_opt = try builder.pop_value(span)
        let res_ty = builder.types.optional_data(CopyPayload.Product(tuple_id))
        let matched = builder.continuation(present(DataType.from_scalar(Scalar.Usize)), span)
        let missed = builder.continuation(none, span)
        let e_hit = builder.edge(matched)
        let e_miss = builder.edge(missed)
        builder.values.truncate(base_vals)
        // Both arms consume the haystack, pattern and length before joining.
        let done = builder.continuation(present(res_ty), span)
        builder.close(Terminator.SwitchOptional(CopyPayload.Scalar(Scalar.Usize), idx_opt.slot, take e_hit, take e_miss))
        builder.enter(missed)
        let _ = try builder.pop_value(span)
        let _ = try builder.pop_value(span)
        let _ = try builder.pop_value(span)
        builder.emit_value(Operation.ConstructOptional(CopyPayload.Product(tuple_id), none), res_ty, span)
        let j1 = builder.edge(done)
        builder.close(Terminator.Jump(take j1))
        builder.enter(matched)
        let found_i = try builder.pop_value(span)
        let m_plen = try builder.pop_value(span)
        let _ = try builder.pop_value(span)
        let m_hay = try builder.pop_value(span)
        builder.emit(Operation.Integer(Scalar.Usize, 0u128), Scalar.Usize, span)
        let z0 = try builder.pop_value(span)
        let anon_bytes = builder.types.tracked_slice(SliceElement.Byte, SliceBacking.Anonymous)
        builder.emit_value(Operation.SliceRange(m_hay.slot, z0.slot, present(found_i.slot), false, DataType.from_scalar(Scalar.U8)), anon_bytes, span)
        let left_raw = try builder.pop_value(span)
        builder.emit(Operation.Arithmetic(Arithmetic.Add, Scalar.Usize, found_i.slot, m_plen.slot), Scalar.Usize, span)
        let tail_start = try builder.pop_value(span)
        builder.emit_value(Operation.SliceRange(m_hay.slot, tail_start.slot, none, false, DataType.from_scalar(Scalar.U8)), anon_bytes, span)
        let right_raw = try builder.pop_value(span)
        builder.emit_value(Operation.Ext(ExtOp.make(3u8, f0_ty, left_raw.slot)), f0_ty, span)
        let left_t = try builder.pop_value(span)
        builder.emit_value(Operation.Ext(ExtOp.make(3u8, f1_ty, right_raw.slot)), f1_ty, span)
        let right_t = try builder.pop_value(span)
        let tup_dt = builder.types.product_data(tuple_id)
        builder.emit_value(Operation.Construct(tuple_id, alloc.vec.from_array([left_t.slot, right_t.slot])), tup_dt, span)
        let tup_v = try builder.pop_value(span)
        builder.emit_value(Operation.ConstructOptional(CopyPayload.Product(tuple_id), present(tup_v.slot)), res_ty, span)
        let j2 = builder.edge(done)
        builder.close(Terminator.Jump(take j2))
        builder.enter(done)
        return
    }
    let present(vt_res) = fact_res else { throw LoweringError.Inconsistent(span) }
    let present((product, backing)) = builder.types.region_product_of(vt_res) else { throw LoweringError.Inconsistent(span) }
    let separator = if let present(arg) = arg_opt, builder.types.is_text_data(arg.value_type) { arg } else {
        let static_text = builder.types.text_data(SliceBacking.Static)
        builder.emit_value(Operation.StaticView(List<u8>(), true), static_text, span)
        try builder.pop_value(span)
    }
    let separator_char = if let present(arg) = arg_opt, arg.value_type.is_scalar(Scalar.Char) { arg } else {
        builder.emit(Operation.Integer(Scalar.Char, 0u128), Scalar.Char, span)
        try builder.pop_value(span)
    }
    let mode = if kind == 0u8, let present(arg) = arg_opt, arg.value_type.is_scalar(Scalar.Char) { 4u8 } else { kind }
    builder.emit(Operation.Integer(Scalar.U8, mode as u128), Scalar.U8, span)
    let mode_value = try builder.pop_value(span)
    builder.emit(Operation.Integer(Scalar.Usize, 0u128), Scalar.Usize, span)
    let start = try builder.pop_value(span)
    builder.emit(Operation.Boolean(false), Scalar.Bool, span)
    let done = try builder.pop_value(span)
    let ty = builder.types.region_product(product, backing)
    builder.emit_value(Operation.Construct(product, alloc.vec.from_array([recv.slot, separator.slot, separator_char.slot,
        mode_value.slot, start.slot, done.slot])), ty, span)
    try builder.protect(ty, span)
}

fn lower_text_iter_next<region r>(mut builder: Builder<region r>, read source: SourceFile, read parsed: Parsed, read checked: List<CheckedModule>,
    read expressions: BodyFacts, read signature: frontend.Function, recv_id: NodeId, span: Span): Unit throws LoweringError {
    var target_r = recv_id
    while parsed.nodes[target_r.index as usize].kind.is(NodeKind.Group) {
        target_r = child(parsed, parsed.nodes[target_r.index as usize], 0usize)
    }
    let rn = parsed.nodes[target_r.index as usize]
    var slot_opt: usize? = none
    var param_opt: usize? = none
    var place_opt: Value? = none
    var cur_val: Value? = none
    if rn.kind.is(NodeKind.Name), let present(rf) = expressions.expression(target_r) {
        match rf.binding {
            present(Binding.Local(slot)) => { slot_opt = present(slot) },
            present(Binding.Parameter(p_idx)) => {
                if builder.local_indices[signature.local_count + p_idx].is_present() {
                    slot_opt = present(signature.local_count + p_idx)
                } else {
                    param_opt = present(p_idx)
                }
            },
            _ => {}
        }
    }
    if let present(slot) = slot_opt {
        let pos = try builder.local_position(slot, span)
        let lv = builder.locals[pos].value
        builder.blocks[builder.current].locals.push(LocalEvent.Read(slot, rn.span))
        builder.blocks[builder.current].locals.push(LocalEvent.Initialize(slot))
        if builder.types.stored_type(lv.value_type).is_present() {
            place_opt = present(lv)
            cur_val = present(try builder.load(lv, span))
        } else {
            cur_val = present(lv)
        }
    } else if let present(p_idx) = param_opt {
        let pv = try parameter_value(mut builder, expressions, signature, p_idx, span)
        if builder.types.stored_type(pv.value_type).is_present() || (if let present(_) = builder.types.pointer_of(pv.value_type) { true } else { false }) {
            place_opt = present(pv)
            let val_ty = builder.types.stored_type(pv.value_type).or(pv.value_type)
            builder.emit_value(Operation.Ext(ExtOp.make(5u8, val_ty, pv.slot)), val_ty, span)
            cur_val = present(try builder.pop_value(span))
        } else {
            throw LoweringError.Inconsistent(span)
        }
    } else if rn.kind.is(NodeKind.Field) || rn.kind.is(NodeKind.Index) {
        let pl = try storage_place(mut builder, source, parsed, checked, expressions, signature, target_r, true)
        place_opt = present(pl)
        let val_ty = builder.types.stored_type(pl.value_type).or(pl.value_type)
        builder.emit_value(Operation.Ext(ExtOp.make(5u8, val_ty, pl.slot)), val_ty, span)
        cur_val = present(try builder.pop_value(span))
    } else {
        cur_val = present(try builder.pop_value(span))
    }
    let present(cur) = cur_val else { throw LoweringError.Inconsistent(span) }
    if let present((SliceElement.Text, _)) = builder.types.tracked_slice_of(cur.value_type) {
        let opt_ty = builder.types.optional_data(CopyPayload.Text)
        builder.emit(Operation.SliceLength(cur.slot), Scalar.Usize, span)
        let slen = try builder.pop_value(span)
        builder.emit(Operation.Integer(Scalar.Usize, 0u128), Scalar.Usize, span)
        let zero = try builder.pop_value(span)
        builder.emit(Operation.Compare(Comparison.Equal, Scalar.Usize, slen.slot, zero.slot), Scalar.Bool, span)
        let is_empty = try builder.pop_value(span)
        let empty_blk = builder.continuation(none, span)
        let non_empty_blk = builder.continuation(none, span)
        let done = builder.continuation(present(opt_ty), span)
        let base_vals = builder.values.len()
        let go_empty = builder.edge(empty_blk)
        let cur_ty = cur.value_type
        builder.values.push(cur)
        let go_non_empty = builder.edge(non_empty_blk)
        builder.values.truncate(base_vals)
        builder.close(Terminator.Branch(is_empty.slot, take go_empty, take go_non_empty))
        builder.enter(empty_blk)
        builder.emit_value(Operation.ConstructOptional(CopyPayload.Text, none), opt_ty, span)
        let j1 = builder.edge(done)
        builder.close(Terminator.Jump(take j1))
        builder.enter(non_empty_blk)
        let ne_cur = try builder.pop_value(span)
        builder.emit(Operation.Integer(Scalar.Usize, 0u128), Scalar.Usize, span)
        let z0 = try builder.pop_value(span)
        let anon_text = builder.types.text_data(SliceBacking.Anonymous)
        builder.emit_value(Operation.SliceIndex(ne_cur.slot, z0.slot, Scalar.Usize, anon_text, false), anon_text, span)
        let first = try builder.pop_value(span)
        builder.emit(Operation.Integer(Scalar.Usize, 1u128), Scalar.Usize, span)
        let one = try builder.pop_value(span)
        builder.emit_value(Operation.SliceRange(ne_cur.slot, one.slot, none, false, anon_text), cur_ty, span)
        let rest = try builder.pop_value(span)
        if let present(pl) = place_opt {
            builder.emit(Operation.Ext(ExtOp.make(6u8, cur_ty, pl.slot, rest.slot)), Scalar.Unit, span)
            let _ = try builder.pop_value(span)
        } else if let present(slot) = slot_opt {
            let pos = try builder.local_position(slot, span)
            builder.locals[pos].value = rest
        }
        builder.emit_value(Operation.ConstructOptional(CopyPayload.Text, present(first.slot)), opt_ty, span)
        let j2 = builder.edge(done)
        builder.close(Terminator.Jump(take j2))
        builder.enter(done)
        return
    }
    if let present(iter_prod) = if let present(p) = builder.types.product_of(cur.value_type) { present(p) } else if let present((p, _)) = builder.types.region_product_of(cur.value_type) { present(p) } else { none } {
        if iter_prod.module_index >= checked.len() || iter_prod.index >= checked[iter_prod.module_index].products.len() { throw LoweringError.Unsupported(span) }
        let iprod = read checked[iter_prod.module_index].products[iter_prod.index]
        let pname = iprod.name.as_slice()
        let opt_ty = builder.types.optional_data(CopyPayload.Text)
        if pname == b"SplitWhitespace" && iprod.fields.len() == 2usize {
            let f0_ty = try field_type_at(mut builder.types, iprod.fields, 0usize, span)
            builder.emit_value(Operation.Project(iter_prod, 0usize, cur.slot), f0_ty, span)
            let rest_t = try builder.pop_value(span)
            builder.emit_value(Operation.Project(iter_prod, 1usize, cur.slot), DataType.from_scalar(Scalar.Bool), span)
            let asc_v = try builder.pop_value(span)
            let anon_bytes = builder.types.tracked_slice(SliceElement.Byte, SliceBacking.Anonymous)
            builder.emit_value(Operation.TextBytes(rest_t.slot), anon_bytes, span)
            let hay = try builder.pop_value(span)
            builder.emit(Operation.SliceLength(hay.slot), Scalar.Usize, span)
            let hlen = try builder.pop_value(span)
            builder.emit(Operation.Integer(Scalar.Usize, 0u128), Scalar.Usize, span)
            let z0 = try builder.pop_value(span)
            let base_vals = builder.values.len()
            let done = builder.continuation(present(opt_ty), span)
            builder.values.push(z0)
            builder.values.push(hlen)
            builder.values.push(hay)
            builder.values.push(asc_v)
            let skip_hdr = builder.continuation(none, span)
            let go_skip = builder.edge(skip_hdr)
            builder.values.truncate(base_vals)
            builder.close(Terminator.Jump(take go_skip))
            builder.enter(skip_hdr)
            let s_i = builder.values[base_vals]
            let s_len = builder.values[base_vals + 1usize]
            builder.emit(Operation.Compare(Comparison.Less, Scalar.Usize, s_i.slot, s_len.slot), Scalar.Bool, span)
            let in_b = try builder.pop_value(span)
            let ws_chk = builder.continuation(none, span)
            let at_end = builder.continuation(none, span)
            let go_wsc = builder.edge(ws_chk)
            let go_end = builder.edge(at_end)
            builder.close(Terminator.Branch(in_b.slot, take go_wsc, take go_end))
            builder.enter(ws_chk)
            let wc_i = builder.values[base_vals]
            let wc_hay = builder.values[base_vals + 2usize]
            builder.emit_value(Operation.SliceIndex(wc_hay.slot, wc_i.slot, Scalar.Usize, DataType.from_scalar(Scalar.U8), false), DataType.from_scalar(Scalar.U8), span)
            let wb = try builder.pop_value(span)
            let is_ws = try emit_is_ascii_ws(mut builder, wb, span)
            let ws_adv = builder.continuation(none, span)
            let scan_word = builder.continuation(none, span)
            let go_wsa = builder.edge(ws_adv)
            let go_word = builder.edge(scan_word)
            builder.close(Terminator.Branch(is_ws.slot, take go_wsa, take go_word))
            builder.enter(ws_adv)
            let wa_i = builder.values[base_vals]
            builder.emit(Operation.Integer(Scalar.Usize, 1u128), Scalar.Usize, span)
            let one1 = try builder.pop_value(span)
            builder.emit(Operation.Arithmetic(Arithmetic.Add, Scalar.Usize, wa_i.slot, one1.slot), Scalar.Usize, span)
            builder.values[base_vals] = try builder.pop_value(span)
            let b_skip = builder.edge(skip_hdr)
            builder.close(Terminator.Jump(take b_skip))
            builder.enter(at_end)
            let ae_len = builder.values[base_vals + 1usize]
            let ae_hay = builder.values[base_vals + 2usize]
            let ae_asc = builder.values[base_vals + 3usize]
            builder.values.truncate(base_vals)
            let anon_bytes = builder.types.tracked_slice(SliceElement.Byte, SliceBacking.Anonymous)
            builder.emit_value(Operation.SliceRange(ae_hay.slot, ae_len.slot, none, false, DataType.from_scalar(Scalar.U8)), anon_bytes, span)
            let empty_b = try builder.pop_value(span)
            let empty_t = if empty_b.value_type.is(f0_ty) { empty_b } else {
                builder.emit_value(Operation.Ext(ExtOp.make(3u8, f0_ty, empty_b.slot)), f0_ty, span)
                try builder.pop_value(span)
            }
            builder.emit_value(Operation.Construct(iter_prod, alloc.vec.from_array([empty_t.slot, ae_asc.slot])), cur.value_type, span)
            let new_it_e = try builder.pop_value(span)
            if let present(pl) = place_opt {
                builder.emit(Operation.Ext(ExtOp.make(6u8, cur.value_type, pl.slot, new_it_e.slot)), Scalar.Unit, span)
                let _ = try builder.pop_value(span)
            } else if let present(slot) = slot_opt {
                let pos = try builder.local_position(slot, span)
                builder.locals[pos].value = new_it_e
            }
            builder.emit_value(Operation.ConstructOptional(CopyPayload.Text, none), opt_ty, span)
            let je = builder.edge(done)
            builder.close(Terminator.Jump(take je))
            builder.enter(scan_word)
            let w_start = builder.values[base_vals]
            builder.values.push(w_start)
            let w_hdr = builder.continuation(none, span)
            let gw = builder.edge(w_hdr)
            builder.close(Terminator.Jump(take gw))
            builder.enter(w_hdr)
            let wh_i = builder.values[base_vals]
            let wh_len = builder.values[base_vals + 1usize]
            builder.emit(Operation.Compare(Comparison.Less, Scalar.Usize, wh_i.slot, wh_len.slot), Scalar.Bool, span)
            let win = try builder.pop_value(span)
            let w_chk = builder.continuation(none, span)
            let w_emit = builder.continuation(none, span)
            let gwc = builder.edge(w_chk)
            let gwe = builder.edge(w_emit)
            builder.close(Terminator.Branch(win.slot, take gwc, take gwe))
            builder.enter(w_chk)
            let wc_i2 = builder.values[base_vals]
            let wc_hay2 = builder.values[base_vals + 2usize]
            builder.emit_value(Operation.SliceIndex(wc_hay2.slot, wc_i2.slot, Scalar.Usize, DataType.from_scalar(Scalar.U8), false), DataType.from_scalar(Scalar.U8), span)
            let wb2 = try builder.pop_value(span)
            let is_ws2 = try emit_is_ascii_ws(mut builder, wb2, span)
            let w_adv = builder.continuation(none, span)
            let gwe2 = builder.edge(w_emit)
            let gwa = builder.edge(w_adv)
            builder.close(Terminator.Branch(is_ws2.slot, take gwe2, take gwa))
            builder.enter(w_adv)
            let wa_i2 = builder.values[base_vals]
            builder.emit(Operation.Integer(Scalar.Usize, 1u128), Scalar.Usize, span)
            let one2 = try builder.pop_value(span)
            builder.emit(Operation.Arithmetic(Arithmetic.Add, Scalar.Usize, wa_i2.slot, one2.slot), Scalar.Usize, span)
            builder.values[base_vals] = try builder.pop_value(span)
            let bw = builder.edge(w_hdr)
            builder.close(Terminator.Jump(take bw))
            builder.enter(w_emit)
            let we_end = builder.values[base_vals]
            let we_hay = builder.values[base_vals + 2usize]
            let we_asc = builder.values[base_vals + 3usize]
            let we_start = builder.values[base_vals + 4usize]
            builder.values.truncate(base_vals)
            let anon_bytes = builder.types.tracked_slice(SliceElement.Byte, SliceBacking.Anonymous)
            let anon_text = builder.types.text_data(SliceBacking.Anonymous)
            builder.emit_value(Operation.SliceRange(we_hay.slot, we_start.slot, present(we_end.slot), false, DataType.from_scalar(Scalar.U8)), anon_bytes, span)
            let item_b = try builder.pop_value(span)
            builder.emit_value(Operation.Ext(ExtOp.make(3u8, anon_text, item_b.slot)), anon_text, span)
            let item_t = try builder.pop_value(span)
            builder.emit_value(Operation.SliceRange(we_hay.slot, we_end.slot, none, false, DataType.from_scalar(Scalar.U8)), anon_bytes, span)
            let rem_b = try builder.pop_value(span)
            let rem_t = if rem_b.value_type.is(f0_ty) { rem_b } else {
                builder.emit_value(Operation.Ext(ExtOp.make(3u8, f0_ty, rem_b.slot)), f0_ty, span)
                try builder.pop_value(span)
            }
            builder.emit_value(Operation.Construct(iter_prod, alloc.vec.from_array([rem_t.slot, we_asc.slot])), cur.value_type, span)
            let new_it = try builder.pop_value(span)
            if let present(pl) = place_opt {
                builder.emit(Operation.Ext(ExtOp.make(6u8, cur.value_type, pl.slot, new_it.slot)), Scalar.Unit, span)
                let _ = try builder.pop_value(span)
            } else if let present(slot) = slot_opt {
                let pos = try builder.local_position(slot, span)
                builder.locals[pos].value = new_it
            }
            builder.emit_value(Operation.ConstructOptional(CopyPayload.Text, present(item_t.slot)), opt_ty, span)
            let j_hit = builder.edge(done)
            builder.close(Terminator.Jump(take j_hit))
            builder.enter(done)
            return
        }
        if pname == b"Lines" && iprod.fields.len() == 4usize {
            let f0_ty = try field_type_at(mut builder.types, iprod.fields, 0usize, span)
            let f3_ty = try field_type_at(mut builder.types, iprod.fields, 3usize, span)
            builder.emit_value(Operation.Project(iter_prod, 0usize, cur.slot), f0_ty, span)
            let text_v = try builder.pop_value(span)
            builder.emit_value(Operation.Project(iter_prod, 1usize, cur.slot), DataType.from_scalar(Scalar.Usize), span)
            let front_v = try builder.pop_value(span)
            builder.emit_value(Operation.Project(iter_prod, 2usize, cur.slot), DataType.from_scalar(Scalar.Usize), span)
            let back_v = try builder.pop_value(span)
            builder.emit_value(Operation.Project(iter_prod, 3usize, cur.slot), f3_ty, span)
            let nl_v = try builder.pop_value(span)
            builder.emit(Operation.Compare(Comparison.Equal, Scalar.Usize, front_v.slot, back_v.slot), Scalar.Bool, span)
            let is_done = try builder.pop_value(span)
            let base_vals = builder.values.len()
            let done = builder.continuation(present(opt_ty), span)
            let empty_blk = builder.continuation(none, span)
            let scan_blk = builder.continuation(none, span)
            let go_empty = builder.edge(empty_blk)
            let front_v2 = front_v
            builder.values.push(front_v)
            builder.values.push(back_v)
            builder.values.push(text_v)
            builder.values.push(nl_v)
            builder.values.push(front_v2)
            let go_scan = builder.edge(scan_blk)
            builder.values.truncate(base_vals)
            builder.close(Terminator.Branch(is_done.slot, take go_empty, take go_scan))
            builder.enter(empty_blk)
            builder.emit_value(Operation.ConstructOptional(CopyPayload.Text, none), opt_ty, span)
            let je = builder.edge(done)
            builder.close(Terminator.Jump(take je))
            builder.enter(scan_blk)
            let s_txt = builder.values[base_vals + 2usize]
            let anon_bytes = builder.types.tracked_slice(SliceElement.Byte, SliceBacking.Anonymous)
            builder.emit_value(Operation.TextBytes(s_txt.slot), anon_bytes, span)
            let hay = try builder.pop_value(span)
            builder.values.push(hay)
            let nl_hdr = builder.continuation(none, span)
            let gnl = builder.edge(nl_hdr)
            builder.close(Terminator.Jump(take gnl))
            builder.enter(nl_hdr)
            let c_pos = builder.values[base_vals]
            let c_back = builder.values[base_vals + 1usize]
            builder.emit(Operation.Compare(Comparison.Less, Scalar.Usize, c_pos.slot, c_back.slot), Scalar.Bool, span)
            let in_b = try builder.pop_value(span)
            let nl_chk = builder.continuation(none, span)
            let nl_eof = builder.continuation(none, span)
            let gnc = builder.edge(nl_chk)
            let gne = builder.edge(nl_eof)
            builder.close(Terminator.Branch(in_b.slot, take gnc, take gne))
            builder.enter(nl_chk)
            let k_pos = builder.values[base_vals]
            let k_hay = builder.values[base_vals + 5usize]
            builder.emit_value(Operation.SliceIndex(k_hay.slot, k_pos.slot, Scalar.Usize, DataType.from_scalar(Scalar.U8), false), DataType.from_scalar(Scalar.U8), span)
            let kb = try builder.pop_value(span)
            builder.emit(Operation.Integer(Scalar.U8, 0x0au128), Scalar.U8, span)
            let nl_b = try builder.pop_value(span)
            builder.emit(Operation.Compare(Comparison.Equal, Scalar.U8, kb.slot, nl_b.slot), Scalar.Bool, span)
            let is_nl = try builder.pop_value(span)
            let nl_hit = builder.continuation(none, span)
            let nl_adv = builder.continuation(none, span)
            let gh = builder.edge(nl_hit)
            let ga = builder.edge(nl_adv)
            builder.close(Terminator.Branch(is_nl.slot, take gh, take ga))
            builder.enter(nl_adv)
            builder.emit(Operation.Integer(Scalar.Usize, 1u128), Scalar.Usize, span)
            let one_l = try builder.pop_value(span)
            builder.emit(Operation.Arithmetic(Arithmetic.Add, Scalar.Usize, k_pos.slot, one_l.slot), Scalar.Usize, span)
            builder.values[base_vals] = try builder.pop_value(span)
            let b_nl = builder.edge(nl_hdr)
            builder.close(Terminator.Jump(take b_nl))
            builder.enter(nl_hit)
            let h_pos = builder.values[base_vals]
            let h_back = builder.values[base_vals + 1usize]
            let h_txt = builder.values[base_vals + 2usize]
            let h_nl = builder.values[base_vals + 3usize]
            let h_start = builder.values[base_vals + 4usize]
            let h_hay = builder.values[base_vals + 5usize]
            builder.emit(Operation.Integer(Scalar.Usize, 1u128), Scalar.Usize, span)
            let one_h = try builder.pop_value(span)
            builder.emit(Operation.Arithmetic(Arithmetic.Add, Scalar.Usize, h_pos.slot, one_h.slot), Scalar.Usize, span)
            let next_front = try builder.pop_value(span)
            builder.emit(Operation.Compare(Comparison.Greater, Scalar.Usize, h_pos.slot, h_start.slot), Scalar.Bool, span)
            let has_cr = try builder.pop_value(span)
            let chk_cr = builder.continuation(none, span)
            let emit_line = builder.continuation(none, span)
            let h_pos_slot = h_pos.slot
            let h_pos2 = h_pos
            let g_cc = builder.edge(chk_cr)
            builder.values.push(h_pos)
            let gel = builder.edge(emit_line)
            builder.values.truncate(base_vals + 6usize)
            builder.close(Terminator.Branch(has_cr.slot, take g_cc, take gel))
            builder.enter(chk_cr)
            builder.emit(Operation.Integer(Scalar.Usize, 1u128), Scalar.Usize, span)
            let one_c = try builder.pop_value(span)
            builder.emit(Operation.Arithmetic(Arithmetic.Subtract, Scalar.Usize, h_pos_slot, one_c.slot), Scalar.Usize, span)
            let prev_p = try builder.pop_value(span)
            builder.emit_value(Operation.SliceIndex(h_hay.slot, prev_p.slot, Scalar.Usize, DataType.from_scalar(Scalar.U8), false), DataType.from_scalar(Scalar.U8), span)
            let pb = try builder.pop_value(span)
            builder.emit(Operation.Integer(Scalar.U8, 0x0du128), Scalar.U8, span)
            let cr_b = try builder.pop_value(span)
            builder.emit(Operation.Compare(Comparison.Equal, Scalar.U8, pb.slot, cr_b.slot), Scalar.Bool, span)
            let is_cr = try builder.pop_value(span)
            let cr_yes = builder.continuation(none, span)
            builder.values.push(prev_p)
            let gcy = builder.edge(cr_yes)
            builder.values.truncate(base_vals + 6usize)
            builder.values.push(h_pos2)
            let gcn = builder.edge(emit_line)
            builder.values.truncate(base_vals + 6usize)
            builder.close(Terminator.Branch(is_cr.slot, take gcy, take gcn))
            builder.enter(cr_yes)
            let gcy2 = builder.edge(emit_line)
            builder.close(Terminator.Jump(take gcy2))
            builder.enter(emit_line)
            let line_end = builder.values[base_vals + 6usize]
            builder.values.truncate(base_vals)
            let anon_bytes = builder.types.tracked_slice(SliceElement.Byte, SliceBacking.Anonymous)
            let anon_text = builder.types.text_data(SliceBacking.Anonymous)
            builder.emit_value(Operation.SliceRange(h_hay.slot, h_start.slot, present(line_end.slot), false, DataType.from_scalar(Scalar.U8)), anon_bytes, span)
            let line_b = try builder.pop_value(span)
            builder.emit_value(Operation.Ext(ExtOp.make(3u8, anon_text, line_b.slot)), anon_text, span)
            let line_t = try builder.pop_value(span)
            builder.emit_value(Operation.Construct(iter_prod, alloc.vec.from_array([h_txt.slot, next_front.slot, h_back.slot, h_nl.slot])), cur.value_type, span)
            let new_it = try builder.pop_value(span)
            if let present(pl) = place_opt {
                builder.emit(Operation.Ext(ExtOp.make(6u8, cur.value_type, pl.slot, new_it.slot)), Scalar.Unit, span)
                let _ = try builder.pop_value(span)
            } else if let present(slot) = slot_opt {
                let pos = try builder.local_position(slot, span)
                builder.locals[pos].value = new_it
            }
            builder.emit_value(Operation.ConstructOptional(CopyPayload.Text, present(line_t.slot)), opt_ty, span)
            let j_hit = builder.edge(done)
            builder.close(Terminator.Jump(take j_hit))
            builder.enter(nl_eof)
            let e_back = builder.values[base_vals + 1usize]
            let e_txt = builder.values[base_vals + 2usize]
            let e_nl = builder.values[base_vals + 3usize]
            let e_start = builder.values[base_vals + 4usize]
            let e_hay = builder.values[base_vals + 5usize]
            builder.values.truncate(base_vals)
            let anon_bytes = builder.types.tracked_slice(SliceElement.Byte, SliceBacking.Anonymous)
            let anon_text = builder.types.text_data(SliceBacking.Anonymous)
            builder.emit_value(Operation.SliceRange(e_hay.slot, e_start.slot, present(e_back.slot), false, DataType.from_scalar(Scalar.U8)), anon_bytes, span)
            let eline_b = try builder.pop_value(span)
            builder.emit_value(Operation.Ext(ExtOp.make(3u8, anon_text, eline_b.slot)), anon_text, span)
            let eline_t = try builder.pop_value(span)
            builder.emit_value(Operation.Construct(iter_prod, alloc.vec.from_array([e_txt.slot, e_back.slot, e_back.slot, e_nl.slot])), cur.value_type, span)
            let enew_it = try builder.pop_value(span)
            if let present(pl) = place_opt {
                builder.emit(Operation.Ext(ExtOp.make(6u8, cur.value_type, pl.slot, enew_it.slot)), Scalar.Unit, span)
                let _ = try builder.pop_value(span)
            } else if let present(slot) = slot_opt {
                let pos = try builder.local_position(slot, span)
                builder.locals[pos].value = enew_it
            }
            builder.emit_value(Operation.ConstructOptional(CopyPayload.Text, present(eline_t.slot)), opt_ty, span)
            let j_eof = builder.edge(done)
            builder.close(Terminator.Jump(take j_eof))
            builder.enter(done)
            return
        }
    }
    throw LoweringError.Unsupported(span)
}

pub parent fn lower_ptr_intrinsic<region r>(mut builder: Builder<region r>, read source: SourceFile, read parsed: Parsed, read checked: List<CheckedModule>, read expressions: BodyFacts, read signature: frontend.Function, id: NodeId): Unit throws LoweringError {
    let span = parsed.nodes[id.index as usize].span
    let present(fact) = expressions.expression(id) else { throw LoweringError.Inconsistent(span) }
    let present(b_val) = fact.binding else { throw LoweringError.Inconsistent(span) }
    match b_val {
        Binding.SizeOfVal(mode, _) => {
            let val = try builder.pop_value(span)
            if builder.types.erased_of(val.value_type).is_present() {
                if mode == 0u8 { builder.emit(Operation.ErasedSize(val.slot), Scalar.Usize, span) }
                else { builder.emit(Operation.ErasedAlign(val.slot), Scalar.Usize, span) }
                return
            }
            if let present(r) = val.root {
                var bound = false
                for lb in builder.locals.as_slice() {
                    if lb.value.root == present(r) { bound = true; break }
                }
                if !bound { builder.drop_value(val, span) }
            }
            let present(bits) = fact.integer else { throw LoweringError.Inconsistent(span) }
            let sc = fact.scalar.or(Scalar.Usize)
            builder.emit(Operation.Integer(sc, bits), sc, span)
            return
        },
        Binding.ScalarMethod(op, _, arg0_node, arg1_node) => {
            let arg1 = if arg1_node.index != 0u32 { present(try builder.pop_value(span)) } else { none }
            let arg0 = if arg0_node.index != 0u32 { present(try builder.pop_value(span)) } else { none }
            let recv = try builder.pop_value(span)
            let res_ty = value_type(mut builder.types, fact)
            try lower_scalar_method(mut builder, op, recv, arg0, arg1, res_ty, span)
            return
        },
        Binding.ScalarMulAdd(_, _, _, _) => {
            let carry = try builder.pop_value(span)
            let addend = try builder.pop_value(span)
            let factor = try builder.pop_value(span)
            let recv = try builder.pop_value(span)
            let present(res_ty) = value_type(mut builder.types, fact) else { throw LoweringError.Inconsistent(span) }
            try lower_carrying_mul_add(mut builder, recv, factor, addend, carry, res_ty, span)
            return
        },
        Binding.AsciiCase(to_upper, subject) => {
            try lower_ascii_case_in_place(mut builder, source, parsed, checked, expressions, signature, subject, to_upper, span)
            return
        },
        Binding.TextSplit(kind, _, _) => {
            let arg = if kind == 0u8 || kind == 3u8 { present(try builder.pop_value(span)) } else { none }
            let recv = try builder.pop_value(span)
            let res_ty = value_type(mut builder.types, fact)
            try lower_text_split(mut builder, checked, kind, recv, arg, res_ty, span)
            return
        },
        Binding.TextIterNext(recv) => {
            try lower_text_iter_next(mut builder, source, parsed, checked, expressions, signature, recv, span)
            return
        },
        Binding.HashWrite(wf, _, state_node) => {
            let val = try builder.pop_value(span)
            let state_place = try storage_place(mut builder, source, parsed, checked, expressions, signature, state_node, true)
            let wf_param = checked[wf.module_index].functions[wf.index].parameters[1usize]
            try lower_hash_write(mut builder, checked, FunctionId(wf.module_index, wf.index), wf_param, state_place, val, span)
            builder.emit(Operation.Unit, Scalar.Unit, span)
            return
        },
        Binding.OptionalFieldCell(member, a, _) => {
            let present(vt) = value_type(mut builder.types, fact) else {
                throw LoweringError.Inconsistent(span)
            }
            let present(CopyPayload.Product(payload) | CopyPayload.ReadProduct(payload)) = builder.types.optional_payload_of(vt) else {
                throw LoweringError.Inconsistent(span)
            }
            let base_place = try storage_place(mut builder, source, parsed, checked, expressions, signature, a)
            let present(owner_prod) = builder.types.product_of(builder.types.stored_type(base_place.value_type).or(DataType.from_scalar(Scalar.Unit))) else {
                throw LoweringError.Inconsistent(span)
            }
            builder.emit_value(Operation.ProjectOptionalField(payload, owner_prod, member, base_place.slot), builder.types.optional_cell(payload, PointerAccess.Mut), span)
            return
        },
        Binding.MapIndex(callee_id, a, _) => {
            let key_raw = try builder.pop_value(span)
            let an = parsed.nodes[a.index as usize]
            var base_v = if an.kind.is(NodeKind.Name) || an.kind.is(NodeKind.Field) || an.kind.is(NodeKind.Index) {
                try storage_place(mut builder, source, parsed, checked, expressions, signature, a, false)
            } else {
                let bv = try builder.pop_value(span)
                if bv.root.is_present() { try builder.read_value(bv, span, false) }
                else if builder.types.stored_type(bv.value_type).is_none() && builder.types.as_place(bv.value_type).is_present() {
                    try builder.address(bv, span)
                    try builder.pop_value(span)
                } else { bv }
            }
            let callee = read checked[callee_id.module_index].functions[callee_id.index]
            var temp_forget = List<usize>()
            var temp_borrow = List<usize>()
            if !callee.parameters.is_empty() && !base_v.value_type.is(callee.parameters[0usize]) {
                if let present(c0) = try coerce_call_arg(mut builder, checked, base_v, callee.parameters[0usize], id.index, span, mut temp_forget) {
                    base_v = c0
                }
            }
            var key_v = key_raw
            if callee.parameters.len() >= 2usize {
                let p1 = callee.parameters[1usize]
                if key_v.root.is_present() {
                    if builder.types.stored_type(p1).is_present() {
                        let borrowed = try builder.read_value(key_v, span, !builder.types.is_read_place(p1))
                        if let present(r) = key_v.root {
                            var owned_by_local = false
                            for lb in builder.locals.as_slice() {
                                if lb.value.root == present(r) { owned_by_local = true; break }
                            }
                            if !owned_by_local { temp_borrow.push(r) }
                        }
                        key_v = borrowed
                    } else {
                        key_v = try builder.take_value(key_v, span)
                    }
                } else if !key_v.value_type.is(p1) {
                    if let present(c1) = try coerce_call_arg(mut builder, checked, key_v, p1, id.index, span, mut temp_forget) {
                        key_v = c1
                    } else if builder.types.stored_type(p1).is_present() && builder.types.stored_type(key_v.value_type).is_none() && builder.types.as_place(key_v.value_type).is_present() {
                        try builder.address(key_v, span)
                        key_v = try builder.pop_value(span)
                    } else if builder.types.stored_type(p1).is_none(), let present(st) = builder.types.stored_type(key_v.value_type), !owns_value(checked, builder.types, st) {
                        key_v = try builder.load(key_v, span)
                    }
                }
            }
            builder.emit_value(Operation.Call(FunctionId(callee_id.module_index, callee_id.index), alloc.vec.from_array([base_v.slot, key_v.slot])), callee.result, span)
            let opt_v = try builder.pop_value(span)
            for tr in temp_borrow.as_slice() {
                builder.blocks[builder.current].instructions.push(Instruction(Operation.DropOwned(tr), span))
            }
            for fr in temp_forget.as_slice() {
                builder.emit_value(Operation.MoveOwned(fr), builder.owned[fr].value_type, span)
                let mv = try builder.pop_value(span)
                builder.emit(Operation.Ext(ExtOp.make(24u8, DataType.from_scalar(Scalar.Unit), mv.slot)), Scalar.Unit, span)
                let _ = try builder.pop_value(span)
            }
            let present(payload) = builder.types.optional_payload_of(opt_v.value_type) else { throw LoweringError.Inconsistent(span) }
            let matched = builder.continuation(present(builder.types.copy_value_type(payload)), span)
            let missed = builder.continuation(none, span)
            let taken = builder.edge(matched)
            let skipped = builder.edge(missed)
            builder.close(Terminator.SwitchOptional(payload, opt_v.slot, take taken, take skipped))
            builder.enter(missed)
            builder.close(Terminator.Abort)
            builder.enter(matched)
            var elem = try builder.pop_value(span)
            if let present(rt) = value_type(mut builder.types, fact), !elem.value_type.is(rt) {
                if let present(_) = builder.types.pointer_of(elem.value_type) {
                    if builder.types.stored_type(rt).is_present() {
                        builder.emit_value(Operation.Ext(ExtOp.make(3u8, rt, elem.slot)), rt, span)
                        elem = try builder.pop_value(span)
                    } else if !owns_value(checked, builder.types, rt) {
                        builder.emit_value(Operation.Ext(ExtOp.make(5u8, rt, elem.slot)), rt, span)
                        elem = try builder.pop_value(span)
                    }
                } else {
                    elem = try coerce_value_to(mut builder, checked, elem, rt, span)
                }
            }
            builder.values.push(elem)
            return
        },
        _ => {}
    }
    let Binding.Ext(k, flags, a, b, c) = b_val else { throw LoweringError.Inconsistent(span) }
    if k == 0u8 {
        let operand = try builder.pop_value(span)
        let present(pointer) = fact.pointer else { throw LoweringError.Inconsistent(span) }
        builder.emit_value(Operation.Ext(ExtOp.make(0u8, builder.types.thin_pointer(pointer), operand.slot)), builder.types.thin_pointer(pointer), span)
        return
    }
    if k == 91u8 {
        // `assert_unchecked(condition)` only promises the optimizer something.
        let _ = try builder.pop_value(span)
        builder.emit(Operation.Unit, Scalar.Unit, span)
        return
    }
    if k == 90u8 {
        let operand = try builder.pop_value(span)
        var enumeration = builder.types.enumeration_of(operand.value_type)
        if let present((id, _)) = builder.types.enumeration_place(operand.value_type) { enumeration = present(id) }
        if let present(id) = enumeration {
            let ty = builder.types.enumeration_data(id)
            builder.emit(Operation.Ext(ExtOp.make(90u8, ty, operand.slot)), Scalar.Usize, span)
        } else {
            builder.emit(Operation.Integer(Scalar.Usize, 0u128), Scalar.Usize, span)
        }
        return
    }
    if k == 1u8 {
        let operand = try builder.pop_value(span)
        builder.emit(Operation.Ext(ExtOp.make(1u8, DataType.from_scalar(Scalar.Usize), operand.slot)), Scalar.Usize, span)
        return
    }
    if k == 2u8 {
        let operand = try builder.pop_value(span)
        builder.emit(Operation.Ext(ExtOp.make(2u8, DataType.from_scalar(Scalar.Bool), operand.slot)), Scalar.Bool, span)
        return
    }
    if k == 3u8 {
        let operand = try builder.pop_value(span)
        if let present(pointer) = fact.pointer {
            builder.emit_value(Operation.Ext(ExtOp.make(3u8, builder.types.thin_pointer(pointer), operand.slot)), builder.types.thin_pointer(pointer), span)
        } else if let present(vt) = value_type(mut builder.types, fact),
            let present(access) = builder.types.byte_slice_pointer_of(vt),
            let present(id) = builder.types.product_or_place(operand.value_type) {
            if id.module_index >= checked.len() || id.index >= checked[id.module_index].products.len() { throw LoweringError.Unsupported(span) }
            let fields = read checked[id.module_index].products[id.index].fields
            let is_ptr_len = if builder.types.product_of(operand.value_type).is_present(), fields.len() == 2usize {
                if let present(fpt) = builder.types.field_pointer_of(fields[0usize].field_type),
                    let Pointee.Scalar(Scalar.U8) = fpt.pointee,
                    let FieldType.Store(ft1) = fields[1usize].field_type, DataType.Store(ft1).is_scalar(Scalar.Usize) {
                    present(fpt.access)
                } else { none }
            } else { none }
            let target = builder.types.byte_slice_pointer(access)
            if let present(source_access) = is_ptr_len {
                let (address, count) = if let present(root) = operand.root {
                    if checked[id.module_index].products[id.index].destructor.is_present() { throw LoweringError.Unsupported(span) }
                    let parts = try split_owned_product(mut builder, checked, id, root, span)
                    (parts[0usize], parts[1usize])
                } else {
                    let data = builder.types.thin_pointer(nylon_types.ThinPointer(source_access, Pointee.Scalar(Scalar.U8)))
                    builder.emit_value(Operation.Project(id, 0usize, operand.slot), data, span)
                    let address = try builder.pop_value(span)
                    let length = DataType.from_scalar(Scalar.Usize)
                    builder.emit_value(Operation.Project(id, 1usize, operand.slot), length, span)
                    (address, try builder.pop_value(span))
                }
                builder.emit_value(Operation.Ext(ExtOp.make(8u8, target, address.slot, count.slot, flags: 1u8)), target, span)
            } else {
                let present(lay) = checked[id.module_index].products[id.index].layout else {
                    throw LoweringError.Unsupported(span)
                }
                if lay.size != 16u64 { throw LoweringError.Unsupported(span) }
                if builder.types.stored_type(operand.value_type).is_present() {
                    builder.emit_value(Operation.Ext(ExtOp.make(5u8, target, operand.slot)), target, span)
                } else if let present(root) = operand.root {
                    if checked[id.module_index].products[id.index].destructor.is_present() {
                        throw LoweringError.Unsupported(span)
                    }
                    builder.emit_value(Operation.BorrowOwned(root, false), builder.types.place(Pointee.Product(id), PointerAccess.Read), span)
                    let place = try builder.pop_value(span)
                    builder.emit_value(Operation.Ext(ExtOp.make(5u8, target, place.slot)), target, span)
                    let res = try builder.pop_value(span)
                    builder.emit_value(Operation.MoveOwned(root), operand.value_type, span)
                    let mv = try builder.pop_value(span)
                    builder.emit(Operation.Ext(ExtOp.make(24u8, DataType.from_scalar(Scalar.Unit), mv.slot)), Scalar.Unit, span)
                    let _ = try builder.pop_value(span)
                    builder.values.push(res)
                } else {
                    builder.emit_value(Operation.LocalStorage(builder.types.product_data(id), operand.slot), builder.types.place(Pointee.Product(id), PointerAccess.Mut), span)
                    let place = try builder.pop_value(span)
                    builder.emit_value(Operation.Ext(ExtOp.make(5u8, target, place.slot)), target, span)
                }
            }
        } else if let present(fact_ty) = value_type(mut builder.types, fact), let present(dst) = fact_ty.scalar(), let present(src) = operand.value_type.scalar(), !src.is(dst) {
            let src_sz = scalar_byte_size(src)
            let dst_sz = scalar_byte_size(dst)
            if src_sz != 0usize && src_sz == dst_sz {
                builder.emit(Operation.Ext(ExtOp.make(22u8, DataType.from_scalar(dst), operand.slot)), dst, span)
            } else if src.casts_to(dst) {
                builder.emit(Operation.Cast(src, dst, operand.slot), dst, span)
            } else {
                builder.emit(Operation.Ext(ExtOp.make(3u8, DataType.from_scalar(dst), operand.slot)), dst, span)
            }
        } else if let present(fact_ty) = value_type(mut builder.types, fact), builder.types.callable_of(fact_ty).is_present(), !fact_ty.is(operand.value_type) {
            // A transmute into a function pointer retypes its operand; an integer address becomes a pointer first.
            if let present(src) = operand.value_type.scalar() {
                let address = if src.is(Scalar.Usize) { operand } else {
                    builder.emit(Operation.Ext(ExtOp.make(22u8, DataType.from_scalar(Scalar.Usize), operand.slot)), Scalar.Usize, span)
                    try builder.pop_value(span)
                }
                builder.emit_value(Operation.Ext(ExtOp.make(0u8, fact_ty, address.slot)), fact_ty, span)
            } else if builder.types.callable_of(operand.value_type).is_present() || builder.types.pointer_of(operand.value_type).is_present() {
                builder.emit_value(Operation.Ext(ExtOp.make(3u8, fact_ty, operand.slot)), fact_ty, span)
            } else {
                builder.values.push(operand)
            }
        } else {
            builder.values.push(operand)
        }
        return
    }
    if k == 56u8 {
        // Pointer distance: the address difference, divided by the element size for the element forms.
        let origin = try builder.pop_value(span)
        let base = try builder.pop_value(span)
        let usize_ty = DataType.from_scalar(Scalar.Usize)
        builder.emit(Operation.Ext(ExtOp.make(1u8, usize_ty, base.slot)), Scalar.Usize, span)
        let end_address = try builder.pop_value(span)
        builder.emit(Operation.Ext(ExtOp.make(1u8, usize_ty, origin.slot)), Scalar.Usize, span)
        let start_address = try builder.pop_value(span)
        builder.emit(Operation.WrappingSub(Scalar.Usize, end_address.slot, start_address.slot), Scalar.Usize, span)
        var distance = try builder.pop_value(span)
        let unsigned = (flags & 2u8) != 0u8
        let result_scalar = if unsigned { Scalar.Usize } else { Scalar.Isize }
        if !unsigned {
            builder.emit(Operation.Cast(Scalar.Usize, Scalar.Isize, distance.slot), Scalar.Isize, span)
            distance = try builder.pop_value(span)
        }
        if (flags & 1u8) == 0u8 {
            let present(pointer) = builder.types.pointer_of(base.value_type) else { throw LoweringError.Inconsistent(span) }
            let element = pointer.pointee
            let element_ty = builder.types.pointee_value_type(element)
            let present(layout) = nylon_types.store.layout.object_layout(builder.types, element_ty.id()) else {
                throw LoweringError.Unsupported(span)
            }
            if layout.size > 1u64 {
                builder.emit(Operation.Integer(result_scalar, layout.size as u128), result_scalar, span)
                let size = try builder.pop_value(span)
                builder.emit(Operation.Arithmetic(Arithmetic.Divide, result_scalar, distance.slot, size.slot), result_scalar, span)
                distance = try builder.pop_value(span)
            }
        }
        builder.values.push(distance)
        return
    }
    if k == 4u8 {
        let offset = try builder.pop_value(span)
        let base = try builder.pop_value(span)
        let present(pointer) = fact.pointer else { throw LoweringError.Inconsistent(span) }
        let elem_ty = builder.types.pointee_value_type(pointer.pointee)
        let is_sub = (flags & 1u8) != 0u8
        let is_wrapping = (flags & 2u8) != 0u8
        let eff_offset = if is_sub {
            let idx_sc = try offset.scalar(span)
            builder.emit(Operation.Integer(idx_sc, 0u128), idx_sc, span)
            let zero = try builder.pop_value(span)
            builder.emit(Operation.WrappingSub(idx_sc, zero.slot, offset.slot), idx_sc, span)
            try builder.pop_value(span)
        } else { offset }
        let ir_flags: u8 = if is_wrapping { 1u8 } else { 0u8 }
        builder.emit_value(Operation.Ext(ExtOp.make(4u8, elem_ty, base.slot, eff_offset.slot, 0usize, ir_flags)), builder.types.thin_pointer(pointer), span)
        return
    }
    if k == 5u8 {
        let ptr_val = try builder.pop_value(span)
        let present(res_ty) = value_type(mut builder.types, fact) else { throw LoweringError.Inconsistent(span) }
        builder.emit_value(Operation.Ext(ExtOp.make(5u8, res_ty, ptr_val.slot, 0usize, 0usize, flags)), res_ty, span)
        return
    }
    if k == 6u8 {
        let val_op = try builder.pop_value(span)
        var ptr_op = try builder.pop_value(span)
        // `*b = v` through a `mut b: <scalar>` parameter: the name evaluated to its loaded
        // value; store through the parameter's place instead.
        if builder.types.scalar_place(ptr_op.value_type).is_none() && builder.types.pointer_of(ptr_op.value_type).is_none() {
            var target_p = a
            while parsed.nodes[target_p.index as usize].kind.is(NodeKind.Group) {
                target_p = child(parsed, parsed.nodes[target_p.index as usize], 0usize)
            }
            if parsed.nodes[target_p.index as usize].kind.is(NodeKind.Name),
                let present(pf) = expressions.expression(target_p), let present(Binding.Parameter(p_idx)) = pf.binding {
                let pv = try parameter_value(mut builder, expressions, signature, p_idx, span)
                if let present((_, PointerAccess.Mut)) = builder.types.scalar_place(pv.value_type) { ptr_op = pv }
            }
        }
        var raw_val = try builder.take_value(val_op, span)
        let item = parsed.nodes[id.index as usize]
        if item.kind.is(NodeKind.Assign) {
            let spelling = try operator(source, item)
            if spelling != b"=" {
                let current = if builder.types.scalar_place(ptr_op.value_type).is_present() {
                    builder.emit_value(Operation.LoadStorage(ptr_op.slot), raw_val.value_type, span)
                    try builder.pop_value(span)
                } else {
                    builder.emit_value(Operation.Ext(ExtOp.make(5u8, raw_val.value_type, ptr_op.slot)), raw_val.value_type, span)
                    try builder.pop_value(span)
                }
                let operation = try binary(builder.types, read spelling[0usize..spelling.len() - 1usize], current, raw_val, span)
                builder.emit(take operation, try current.scalar(span), span)
                raw_val = try builder.pop_value(span)
            }
        }
        if flags == 0u8, let present((_, PointerAccess.Mut)) = builder.types.scalar_place(ptr_op.value_type) {
            builder.emit(Operation.StoreStorage(ptr_op.slot, raw_val.slot), Scalar.Unit, span)
            return
        }
        builder.emit(Operation.Ext(ExtOp.make(6u8, raw_val.value_type, ptr_op.slot, raw_val.slot, 0usize, flags)), Scalar.Unit, span)
        return
    }
    if k == 7u8 {
        let count = try builder.pop_value(span)
        let dst = try builder.pop_value(span)
        let src = try builder.pop_value(span)
        let elem_ty = if let present(pt) = builder.types.pointer_of(src.value_type) {
            builder.types.pointee_value_type(pt.pointee)
        } else { DataType.from_scalar(Scalar.U8) }
        builder.emit(Operation.Ext(ExtOp.make(7u8, elem_ty, src.slot, dst.slot, count.slot, flags)), Scalar.Unit, span)
        return
    }
    if k == 8u8 {
        let len_op = try builder.pop_value(span)
        let ptr_op = try builder.pop_value(span)
        let present(res_ty) = value_type(mut builder.types, fact) else { throw LoweringError.Inconsistent(span) }
        builder.emit_value(Operation.Ext(ExtOp.make(8u8, res_ty, ptr_op.slot, len_op.slot)), res_ty, span)
        return
    }
    if k >= 9u8 && k <= 11u8 {
        let right = try builder.pop_value(span)
        let left = try builder.pop_value(span)
        let sc = try left.scalar(span)
        if flags == 1u8 {
            let present(res_ty) = value_type(mut builder.types, fact) else { throw LoweringError.Inconsistent(span) }
            builder.emit_value(Operation.Ext(ExtOp.make(k, res_ty, left.slot, right.slot, 0usize, 1u8)), res_ty, span)
            return
        }
        let opt_ty = builder.types.optional_data(CopyPayload.Scalar(sc))
        builder.emit_value(Operation.Ext(ExtOp.make(k, DataType.from_scalar(sc), left.slot, right.slot)),
            opt_ty, span)
        return
    }
    if k >= 12u8 && k <= 14u8 {
        let right = try builder.pop_value(span)
        let left = try builder.pop_value(span)
        let sc = try left.scalar(span)
        builder.emit(Operation.Ext(ExtOp.make(k, DataType.from_scalar(sc), left.slot, right.slot)), sc, span)
        return
    }
    if k == 15u8 {
        if flags == 7u8 || flags == 8u8 || flags == 9u8 || flags == 10u8 {
            let recv = try builder.pop_value(span)
            let new_val = if flags == 8u8 || flags == 9u8 || flags == 10u8 { present(try builder.pop_value(span)) } else { none }
            var place = try builder.read_value(recv, span, flags != 7u8)
            let present(cell_prod) = builder.types.product_or_place(place.value_type) else {
                throw LoweringError.Inconsistent(span)
            }
            // A cell reached through a read view still lends its payload for stores.
            if flags != 7u8 && builder.types.is_read_place(place.value_type) {
                let writable = builder.types.place(Pointee.Product(cell_prod), PointerAccess.Mut)
                builder.emit_value(Operation.Ext(ExtOp.make(3u8, writable, place.slot)), writable, span)
                place = try builder.pop_value(span)
            }
            let val_ty = try field_data_type(mut builder.types, checked[cell_prod.module_index].products[cell_prod.index].fields[0usize].field_type, span)
            if flags == 7u8 {
                builder.emit_value(Operation.LoadField(cell_prod, 0usize, place.slot), val_ty, span)
            } else {
                var old_val: Value? = none
                // An uninitialized payload has no old value to read or drop.
                if flags != 10u8 && (flags == 9u8 || owns_value(checked, builder.types, val_ty)) {
                    builder.emit_value(Operation.LoadField(cell_prod, 0usize, place.slot), val_ty, span)
                    if owns_value(checked, builder.types, val_ty) { try builder.protect(val_ty, span) }
                    old_val = present(try builder.pop_value(span))
                }
                let nv = new_val.or_panic()
                let raw_new = if nv.root.is_present() { try builder.take_value(nv, span) } else { nv }
                if let present(place_ty) = builder.types.as_place(val_ty) {
                    builder.emit_value(Operation.ProjectStorage(cell_prod, 0usize, place.slot), place_ty, span)
                    let fpl = try builder.pop_value(span)
                    builder.emit(Operation.StoreStorage(fpl.slot, raw_new.slot), Scalar.Unit, span)
                } else {
                    builder.emit(Operation.Ext(ExtOp(17u8, 0u8, 1u8, Scalar.Unit,
                        cell_prod.module_index, cell_prod.index, place.slot, raw_new.slot, 0usize)), Scalar.Unit, span)
                }
                if flags == 10u8 {
                    let _ = try builder.pop_value(span)
                    let present(payload_place) = builder.types.as_place(val_ty) else { throw LoweringError.Inconsistent(span) }
                    builder.emit_value(Operation.ProjectStorage(cell_prod, 0usize, place.slot), payload_place, span)
                } else if flags == 9u8 {
                    let _ = try builder.pop_value(span)
                    builder.values.push(old_val.or_panic())
                } else if let present(dead) = old_val {
                    builder.drop_value(dead, span)
                }
            }
            // Only a temporary receiver is consumed by the access; a named cell stays alive.
            var receiver_node = a
            while parsed.nodes[receiver_node.index as usize].kind.is(NodeKind.Group) {
                receiver_node = child(parsed, parsed.nodes[receiver_node.index as usize], 0usize)
            }
            let receiver_kind = parsed.nodes[receiver_node.index as usize].kind
            let is_place_receiver = receiver_kind.is(NodeKind.Name) || receiver_kind.is(NodeKind.Field) || receiver_kind.is(NodeKind.Index)
            if recv.root.is_present() && !is_place_receiver { builder.drop_value(recv, span) }
            return
        }
        if flags == 6u8 {
            let present(val_ty) = value_type(mut builder.types, fact) else { throw LoweringError.Inconsistent(span) }
            var target_a = a
            while parsed.nodes[target_a.index as usize].kind.is(NodeKind.Group) {
                target_a = child(parsed, parsed.nodes[target_a.index as usize], 0usize)
            }
            let an = parsed.nodes[target_a.index as usize]
            if an.kind.is(NodeKind.Name), let present(tf) = expressions.expression(target_a) {
                let resolved_slot: usize? = match tf.binding {
                    present(Binding.Local(slot)) => present(slot),
                    present(Binding.Parameter(p_idx)) =>
                        if builder.local_indices[signature.local_count + p_idx].is_present() { present(signature.local_count + p_idx) } else { none },
                    _ => none
                }
                if let present(slot) = resolved_slot {
                    let pos = try builder.local_position(slot, span)
                    let cur = builder.locals[pos].value
                    builder.blocks[builder.current].locals.push(LocalEvent.Read(slot, an.span))
                    builder.blocks[builder.current].locals.push(LocalEvent.Initialize(slot))
                    if let present(dest_root) = cur.root {
                        builder.emit_value(Operation.MoveOwned(dest_root), val_ty, span)
                        try builder.protect(val_ty, span)
                        let old_val = try builder.pop_value(span)
                        let none_val = try emit_zero_value(mut builder, checked, val_ty, span)
                        builder.blocks[builder.current].instructions.push(Instruction(Operation.InitOwned(dest_root, none_val.slot), span))
                        builder.values.push(old_val)
                    } else if builder.types.stored_type(cur.value_type).is_present() {
                        let old_val = try builder.load(cur, span)
                        let none_val = try emit_zero_value(mut builder, checked, val_ty, span)
                        try builder.store(cur, none_val, span)
                        builder.values.push(old_val)
                    } else {
                        let none_val = try emit_zero_value(mut builder, checked, val_ty, span)
                        builder.locals[pos].value = none_val
                        builder.values.push(cur)
                    }
                    return
                }
                if let present(Binding.Parameter(p_idx)) = tf.binding {
                    let pv = try parameter_value(mut builder, expressions, signature, p_idx, span)
                    if builder.types.stored_type(pv.value_type).is_present() || (if let present(_) = builder.types.pointer_of(pv.value_type) { true } else { false }) {
                        builder.emit_value(Operation.Ext(ExtOp.make(5u8, val_ty, pv.slot)), val_ty, span)
                        if owns_value(checked, builder.types, val_ty) { try builder.protect(val_ty, span) }
                        let old_val = try builder.pop_value(span)
                        let none_val = try emit_zero_value(mut builder, checked, val_ty, span)
                        builder.emit(Operation.Ext(ExtOp.make(6u8, val_ty, pv.slot, none_val.slot)), Scalar.Unit, span)
                        let _ = try builder.pop_value(span)
                        builder.values.push(old_val)
                    } else {
                        throw LoweringError.Inconsistent(span)
                    }
                    return
                }
            }
            if an.kind.is(NodeKind.Field),
                let present(tf) = expressions.expression(target_a),
                let present(Binding.Project(owner, member) | Binding.ProjectPlace(owner, member) | Binding.LoadField(owner, member)) = tf.binding {
                let base = try storage_place(mut builder, source, parsed, checked, expressions, signature, child(parsed, an, 0usize), true)
                if owns_value(checked, builder.types, val_ty), let present(CopyPayload.Product(payload)) = builder.types.optional_payload_of(val_ty) {
                    builder.emit_value(Operation.ProjectStorage(owner, member, base.slot), builder.types.optional_cell(payload, PointerAccess.Mut), span)
                    let cell = try builder.pop_value(span)
                    builder.emit_value(Operation.Ext(ExtOp.make(5u8, val_ty, cell.slot)), val_ty, span)
                    try builder.protect(val_ty, span)
                    let old_val = try builder.pop_value(span)
                    let none_val = try emit_zero_value(mut builder, checked, val_ty, span)
                    builder.emit(Operation.Ext(ExtOp.make(6u8, val_ty, cell.slot, none_val.slot)), Scalar.Unit, span)
                    let _ = try builder.pop_value(span)
                    builder.values.push(old_val)
                } else {
                    builder.emit_value(Operation.LoadField(owner, member, base.slot), val_ty, span)
                    if owns_value(checked, builder.types, val_ty) { try builder.protect(val_ty, span) }
                    let old_val = try builder.pop_value(span)
                    let none_val = try emit_zero_value(mut builder, checked, val_ty, span)
                    builder.emit(Operation.Ext(ExtOp(17u8, 0u8, 1u8, Scalar.Unit, owner.module_index, owner.index, base.slot, none_val.slot, member)), Scalar.Unit, span)
                    let _ = try builder.pop_value(span)
                    builder.values.push(old_val)
                }
                return
            }
            if an.kind.is(NodeKind.Index) {
                let cell = try storage_place(mut builder, source, parsed, checked, expressions, signature, target_a, true)
                builder.emit_value(Operation.Ext(ExtOp.make(5u8, val_ty, cell.slot)), val_ty, span)
                if owns_value(checked, builder.types, val_ty) { try builder.protect(val_ty, span) }
                let old_val = try builder.pop_value(span)
                let none_val = try emit_zero_value(mut builder, checked, val_ty, span)
                builder.emit(Operation.Ext(ExtOp.make(6u8, val_ty, cell.slot, none_val.slot)), Scalar.Unit, span)
                let _ = try builder.pop_value(span)
                builder.values.push(old_val)
                return
            }
            if an.kind.is(NodeKind.Unary) {
                let ptr_val = try builder.pop_value(span)
                builder.emit_value(Operation.Ext(ExtOp.make(5u8, val_ty, ptr_val.slot)), val_ty, span)
                if owns_value(checked, builder.types, val_ty) { try builder.protect(val_ty, span) }
                let old_val = try builder.pop_value(span)
                let none_val = try emit_zero_value(mut builder, checked, val_ty, span)
                builder.emit(Operation.Ext(ExtOp.make(6u8, val_ty, ptr_val.slot, none_val.slot)), Scalar.Unit, span)
                let _ = try builder.pop_value(span)
                builder.values.push(old_val)
                return
            }
            throw LoweringError.Inconsistent(span)
        }
        let operand = try builder.pop_value(span)
        if flags == 7u8 {
            let present(root) = operand.root else { throw LoweringError.Inconsistent(span) }
            let present(CopyPayload.Enumeration(eid)) = builder.types.optional_payload_of(operand.value_type) else { throw LoweringError.Inconsistent(span) }
            builder.emit_value(Operation.BorrowOwned(root, false), operand.value_type, span)
            let bv = try builder.pop_value(span)
            let opt_ty = builder.types.optional_data(CopyPayload.ReadEnumeration(eid))
            builder.emit_value(Operation.Ext(ExtOp(26u8, 1u8, 1u8, Scalar.Unit, eid.module_index, eid.index, bv.slot, eid.module_index, eid.index)), opt_ty, span)
            return
        }
        if flags == 5u8 {
            try builder.borrow_owned_optional(operand, span)
            return
        }
        if flags == 4u8 {
            let cell = if let present((found, _)) = builder.types.product_place(operand.value_type) { present(found) }
                else if operand.root.is_present() { builder.types.product_of(operand.value_type) } else { none }
            if let present(found) = cell, cell_like(builder, found) {
                let place = if operand.root.is_present() { try builder.read_value(operand, span, true) } else { operand }
                let result = value_type(mut builder.types, fact)
                let payload = try cell_payload_place(mut builder, checked, place, result, span)
                builder.values.push(if payload.slot == place.slot { operand } else { payload })
                return
            }
            // `ManuallyDrop<T>` shares its payload's storage: its views are views of field 0.
            if let present(found) = cell, checked[found.module_index].products[found.index].name.as_slice() == b"ManuallyDrop",
                checked[found.module_index].products[found.index].fields.len() == 1usize {
                let place = if operand.root.is_present() { try builder.read_value(operand, span, true) } else { operand }
                let fdt = try field_data_type(mut builder.types, checked[found.module_index].products[found.index].fields[0usize].field_type, span)
                if let present(payload) = builder.types.as_place(fdt) {
                    let base = if builder.types.is_read_place(place.value_type) {
                        let writable = builder.types.place(Pointee.Product(found), PointerAccess.Mut)
                        builder.emit_value(Operation.Ext(ExtOp.make(3u8, writable, place.slot)), writable, span)
                        try builder.pop_value(span)
                    } else { place }
                    builder.emit_value(Operation.ProjectStorage(found, 0usize, base.slot), payload, span)
                    return
                }
            }
            builder.values.push(operand)
            return
        }
        let sc = try operand.scalar(span)
        let res_sc = if flags == 0u8 || flags == 1u8 { Scalar.U32 } else { sc }
        builder.emit(Operation.Ext(ExtOp.make(15u8, DataType.from_scalar(sc), operand.slot, 0usize, 0usize, flags)), res_sc, span)
        return
    }
    if k == 16u8 {
        let amount = try builder.pop_value(span)
        let operand = try builder.pop_value(span)
        let sc = try operand.scalar(span)
        builder.emit(Operation.Ext(ExtOp.make(16u8, DataType.from_scalar(sc), operand.slot, amount.slot)), sc, span)
        return
    }
    if k == 18u8 {
        if fact.pointer.is_none(), let present(vt) = value_type(mut builder.types, fact), let present(acc) = builder.types.byte_slice_pointer_of(vt) {
            let operand = if flags == 1u8 {
                var target_a = a
                while parsed.nodes[target_a.index as usize].kind.is(NodeKind.Group) {
                    target_a = child(parsed, parsed.nodes[target_a.index as usize], 0usize)
                }
                if parsed.nodes[target_a.index as usize].kind.is(NodeKind.Unary) {
                    target_a = child(parsed, parsed.nodes[target_a.index as usize], 0usize)
                }
                let present(af) = expressions.expression(target_a) else { throw LoweringError.Inconsistent(span) }
                match af.binding {
                    present(Binding.Local(slot)) => {
                        let pos = try builder.local_position(slot, span)
                        try builder.load(builder.locals[pos].value, span)
                    },
                    present(Binding.Parameter(index)) => try parameter_value(mut builder, expressions, signature, index, span),
                    _ => try storage_place(mut builder, source, parsed, checked, expressions, signature, target_a, true)
                }
            } else { try builder.pop_value(span) }
            builder.emit_value(Operation.ByteSliceToRaw(acc, operand.slot), builder.types.byte_slice_pointer(acc), span)
            return
        }
        let present(pointer) = fact.pointer else { throw LoweringError.Inconsistent(span) }
        if flags == 2u8 {
            let slice_val = try builder.pop_value(span)
            builder.emit_value(Operation.Ext(ExtOp.make(25u8, builder.types.thin_pointer(pointer), slice_val.slot)), builder.types.thin_pointer(pointer), span)
            return
        }
        var target_a = a
        while parsed.nodes[target_a.index as usize].kind.is(NodeKind.Group) {
            target_a = child(parsed, parsed.nodes[target_a.index as usize], 0usize)
        }
        var an = parsed.nodes[target_a.index as usize]
        if flags == 1u8 && an.kind.is(NodeKind.Unary) {
            let inner = child(parsed, an, 0usize)
            let in_n = parsed.nodes[inner.index as usize]
            if in_n.kind.is(NodeKind.Name) || in_n.kind.is(NodeKind.Field) {
                target_a = inner
                an = in_n
            }
        }
        var deref_field = false
        if flags == 1u8 && an.kind.is(NodeKind.Field) {
            var base_id = child(parsed, an, 0usize)
            while parsed.nodes[base_id.index as usize].kind.is(NodeKind.Group) {
                base_id = child(parsed, parsed.nodes[base_id.index as usize], 0usize)
            }
            if parsed.nodes[base_id.index as usize].kind.is(NodeKind.Unary) { deref_field = true }
        }
        let addr = if deref_field {
            let ptr_val = try builder.pop_value(span)
            let present(af) = expressions.expression(target_a) else { throw LoweringError.Inconsistent(span) }
            let present(Binding.Project(owner_p, member) | Binding.ProjectPlace(owner_p, member) | Binding.LoadField(owner_p, member)) = af.binding else {
                throw LoweringError.Inconsistent(span)
            }
            let owner_place = builder.types.place(Pointee.Product(owner_p), PointerAccess.Mut)
            builder.emit_value(Operation.Ext(ExtOp.make(3u8, owner_place, ptr_val.slot)), owner_place, span)
            let base_p = try builder.pop_value(span)
            let field_ty = try field_data_type(mut builder.types, checked[owner_p.module_index].products[owner_p.index].fields[member].field_type, span)
            let present(f_place) = builder.types.as_place(field_ty) else {
                let payload_p = if let present(cp) = builder.types.optional_payload_of(field_ty),
                    let CopyPayload.Product(pp) | CopyPayload.ReadProduct(pp) = cp { pp } else { owner_p }
                builder.emit_value(Operation.ProjectOptionalField(payload_p, owner_p, member, base_p.slot), builder.types.optional_cell(payload_p, PointerAccess.Mut), span)
                let fp = try builder.pop_value(span)
                builder.emit_value(Operation.Ext(ExtOp.make(3u8, builder.types.thin_pointer(pointer), fp.slot)), builder.types.thin_pointer(pointer), span)
                return
            }
            builder.emit_value(Operation.ProjectStorage(owner_p, member, base_p.slot), f_place, span)
            try builder.pop_value(span)
        } else if flags == 1u8 && (an.kind.is(NodeKind.Name) || an.kind.is(NodeKind.Field)) {
            if let present(ma) = expressions.mutable_argument(a) {
                match ma {
                    MutArgument.Parameter(index) => {
                        let pv = try parameter_value(mut builder, expressions, signature, index, span)
                        try builder.read_value(pv, span, true)
                    },
                    MutArgument.Local(slot, operand) => {
                        let pos = try builder.local_position(slot, span)
                        let place = builder.locals[pos].value
                        if expressions.local_is_taken(slot) || place.root.is_present() {
                            builder.blocks[builder.current].locals.push(LocalEvent.Read(slot, operand))
                        }
                        let addr_v = try builder.read_value(place, span, true)
                        if addr_v.root.is_none() && builder.types.stored_type(addr_v.value_type).is_none() &&
                            (builder.types.as_place(addr_v.value_type).is_present() ||
                            (builder.types.product_of(addr_v.value_type).is_none() && builder.types.enumeration_of(addr_v.value_type).is_none() &&
                            builder.types.byte_slice_pointer_of(addr_v.value_type).is_none() && builder.types.read_atomic_of(addr_v.value_type).is_none() &&
                            !builder.types.is_ordering(addr_v.value_type) && builder.types.callable_of(addr_v.value_type).is_none() &&
                            builder.types.erased_of(addr_v.value_type).is_none() && builder.types.read_byte_product_of(addr_v.value_type).is_none() &&
                            builder.types.optional_cell_of(addr_v.value_type).is_none() && !builder.types.is_raw_byte_pointer(addr_v.value_type) &&
                            builder.types.array_of(addr_v.value_type).is_none() && builder.types.optional_payload_of(addr_v.value_type).is_none() &&
                            builder.types.outcome_of(addr_v.value_type).is_none() &&
                            builder.types.text_backing_of(addr_v.value_type).is_none() && builder.types.mutable_bytes_of(addr_v.value_type).is_none() &&
                            builder.types.tracked_slice_of(addr_v.value_type).is_none() && builder.types.region_product_of(addr_v.value_type).is_none() &&
                            builder.types.exclusive_byte_descriptor_of(addr_v.value_type).is_none() &&
                            (if let DataType.Store(_) = addr_v.value_type { true } else { false }))) {
                            try address_value(mut builder, checked, addr_v, span)
                        } else { addr_v }
                    },
                    MutArgument.Projected(proj_id) => try storage_place(mut builder, source, parsed, checked, expressions, signature, proj_id, true),
                    _ => try storage_place(mut builder, source, parsed, checked, expressions, signature, target_a, true)
                }
            } else if expressions.expression(target_a).is_none() {
                throw LoweringError.Inconsistent(span)
            } else {
                try storage_place(mut builder, source, parsed, checked, expressions, signature, target_a, true)
            }
        } else {
            let operand = try builder.pop_value(span)
            try address_value(mut builder, checked, operand, span)
        }
        builder.emit_value(Operation.Ext(ExtOp.make(3u8, builder.types.thin_pointer(pointer), addr.slot)), builder.types.thin_pointer(pointer), span)
        return
    }
    if k == 19u8 {
        let ptr_val = try builder.pop_value(span)
        if builder.types.erased_of(ptr_val.value_type).is_present() {
            builder.emit(Operation.ErasedDrop(ptr_val.slot), Scalar.Unit, span)
        } else if let present(pt) = builder.types.pointer_of(ptr_val.value_type), owns_value(checked, builder.types, builder.types.pointee_value_type(pt.pointee)) {
            builder.emit(Operation.Ext(ExtOp.make(19u8, builder.types.pointee_value_type(pt.pointee), ptr_val.slot)), Scalar.Unit, span)
        } else {
            builder.emit(Operation.Unit, Scalar.Unit, span)
        }
        return
    }
    if k == 20u8 {
        if flags != 1u8 && flags != 2u8 { throw LoweringError.Inconsistent(span) }
        let arg = try builder.pop_value(span)
        if flags == 2u8 {
            builder.drop_value(arg, span)
            builder.emit(Operation.Unit, Scalar.Unit, span)
            return
        }
        let taken = try builder.take_value(arg, span)
        builder.emit(Operation.Ext(ExtOp.make(24u8, DataType.from_scalar(Scalar.Unit), taken.slot)), Scalar.Unit, span)
        return
    }
    if k == 23u8 {
        let right = try builder.pop_value(span)
        let left = try builder.pop_value(span)
        let sc = try left.scalar(span)
        let cmp = if flags == 0u8 { Comparison.Less } else { Comparison.Greater }
        builder.emit(Operation.Compare(cmp, sc, left.slot, right.slot), Scalar.Bool, span)
        let cond = try builder.pop_value(span)
        let done = builder.continuation(present(DataType.from_scalar(sc)), span)
        let take_l = builder.continuation(present(DataType.from_scalar(sc)), span)
        let take_r = builder.continuation(present(DataType.from_scalar(sc)), span)
        builder.values.push(left)
        let yes = builder.edge(take_l)
        let _ = try builder.pop_value(span)
        builder.values.push(right)
        let no = builder.edge(take_r)
        let _ = try builder.pop_value(span)
        builder.close(Terminator.Branch(cond.slot, take yes, take no))
        builder.enter(take_l)
        let el = builder.edge(done)
        builder.close(Terminator.Jump(take el))
        builder.enter(take_r)
        let er = builder.edge(done)
        builder.close(Terminator.Jump(take er))
        builder.enter(done)
        return
    }
    if k == 24u8 {
        let right = try builder.pop_value(span)
        let left = try builder.pop_value(span)
        try lower_value_eq(mut builder, checked, left, right, flags != 0u8, span)
        return
    }
    if k == 25u8 {
        let present(vt) = value_type(mut builder.types, fact) else {
            throw LoweringError.Inconsistent(span)
        }
        let present(CopyPayload.Product(payload) | CopyPayload.ReadProduct(payload)) = builder.types.optional_payload_of(vt) else {
            throw LoweringError.Inconsistent(span)
        }
        let base_place = try storage_place(mut builder, source, parsed, checked, expressions, signature, a)
        let present(st_base) = builder.types.stored_type(base_place.value_type) else {
            throw LoweringError.Inconsistent(span)
        }
        let present(owner_prod) = builder.types.product_of(st_base) else {
            throw LoweringError.Inconsistent(span)
        }
        builder.emit_value(Operation.ProjectOptionalField(payload, owner_prod, flags as usize, base_place.slot), builder.types.optional_cell(payload, PointerAccess.Mut), span)
        return
    }
    if k == 26u8 {
        let ptr_val = try builder.pop_value(span)
        let present(res_ty) = value_type(mut builder.types, fact) else { throw LoweringError.Inconsistent(span) }
        if flags == 3u8, builder.types.erased_of(res_ty).is_present(), ptr_val.value_type.is(res_ty) {
            builder.values.push(ptr_val)
            return
        }
        // A scalar view result: the pointer is the place.
        if flags == 2u8, let present((_, _)) = builder.types.scalar_place(res_ty) {
            builder.emit_value(Operation.Ext(ExtOp.make(3u8, res_ty, ptr_val.slot)), res_ty, span)
            return
        }
        if flags == 1u8, let present(p) = builder.types.product_of(res_ty) {
            let pp = builder.types.place(Pointee.Product(p), PointerAccess.Mut)
            builder.emit_value(Operation.Ext(ExtOp.make(3u8, pp, ptr_val.slot)), pp, span)
        } else if let present((_, _)) = builder.types.product_place(res_ty) {
            builder.emit_value(Operation.Ext(ExtOp.make(3u8, res_ty, ptr_val.slot)), res_ty, span)
        } else if let present(p) = builder.types.product_of(res_ty), owns_value(checked, builder.types, res_ty) {
            let access = if let present(pt) = builder.types.pointer_of(ptr_val.value_type) { pt.access } else { PointerAccess.Read }
            let rp = builder.types.place(Pointee.Product(p), access)
            builder.emit_value(Operation.Ext(ExtOp.make(3u8, rp, ptr_val.slot)), rp, span)
        } else if let present(e) = builder.types.enumeration_of(res_ty), owns_value(checked, builder.types, res_ty) {
            let access = if let present(pt) = builder.types.pointer_of(ptr_val.value_type) { pt.access } else { PointerAccess.Read }
            let re = builder.types.place(Pointee.Enumeration(e), access)
            builder.emit_value(Operation.Ext(ExtOp.make(3u8, re, ptr_val.slot)), re, span)
        } else {
            builder.emit_value(Operation.Ext(ExtOp.make(5u8, res_ty, ptr_val.slot)), res_ty, span)
        }
        return
    }
    if k == 27u8 && flags == 1u8 {
        // View an owned optional enum where it is stored: the cell's address becomes a read view.
        let present(vt) = value_type(mut builder.types, fact) else {
            throw LoweringError.Inconsistent(span)
        }
        let present(CopyPayload.ReadEnumeration(enumeration)) = builder.types.optional_payload_of(vt) else {
            throw LoweringError.Inconsistent(span)
        }
        let cell = try list_element_pointer(mut builder, source, parsed, checked, expressions, signature, a)
        let view_ty = builder.types.optional_data(CopyPayload.ReadEnumeration(enumeration))
        builder.emit_value(Operation.Ext(ExtOp(26u8, 1u8, 1u8, Scalar.Unit, enumeration.module_index, enumeration.index, cell.slot,
            enumeration.module_index, enumeration.index)), view_ty, span)
        return
    }
    if k == 27u8 {
        let present(vt) = value_type(mut builder.types, fact) else {
            throw LoweringError.Inconsistent(span)
        }
        let present(CopyPayload.Product(payload) | CopyPayload.ReadProduct(payload)) = builder.types.optional_payload_of(vt) else {
            throw LoweringError.Inconsistent(span)
        }
        let elem_place = try storage_place(mut builder, source, parsed, checked, expressions, signature, a)
        let cell_ty = builder.types.optional_cell(payload, PointerAccess.Mut)
        builder.emit_value(Operation.Ext(ExtOp.make(3u8, cell_ty, elem_place.slot)), cell_ty, span)
        return
    }
    if k == 28u8 {
        let want_present = flags != 0u8
        let member = c.index as usize
        let base_place = try storage_place(mut builder, source, parsed, checked, expressions, signature, a)
        let present(st_base) = builder.types.stored_type(base_place.value_type) else {
            throw LoweringError.Inconsistent(span)
        }
        let present(owner_prod) = builder.types.product_of(st_base) else {
            throw LoweringError.Inconsistent(span)
        }
        let present(bf) = expressions.expression(b) else { throw LoweringError.Inconsistent(span) }
        let present(bvt) = value_type(mut builder.types, bf) else {
            throw LoweringError.Inconsistent(span)
        }
        let present(nylon_types.CopyPayload.Product(payload)) = builder.types.optional_payload_of(bvt) else {
            throw LoweringError.Inconsistent(span)
        }
        builder.emit_value(Operation.ProjectOptionalField(payload, owner_prod, member, base_place.slot), builder.types.optional_cell(payload, PointerAccess.Mut), span)
        let cell = try builder.pop_value(span)
        let yes_blk = builder.continuation(none, span, false, alloc.vec.from_array([builder.types.place(Pointee.Product(payload), PointerAccess.Read)]))
        let no_blk = builder.continuation(none, span)
        let joined = builder.continuation(present(DataType.from_scalar(Scalar.Bool)), span)
        let yes_edge = builder.edge(yes_blk)
        let no_edge = builder.edge(no_blk)
        builder.close(Terminator.BranchOptionalCell(payload, cell.slot, take yes_edge, take no_edge))
        builder.enter(yes_blk, 1usize)
        let _ = try builder.pop_value(span)
        builder.emit(Operation.Boolean(want_present), Scalar.Bool, span)
        let j1 = builder.edge(joined)
        builder.close(Terminator.Jump(take j1))
        builder.enter(no_blk)
        builder.emit(Operation.Boolean(!want_present), Scalar.Bool, span)
        let j2 = builder.edge(joined)
        builder.close(Terminator.Jump(take j2))
        builder.enter(joined)
        return
    }
    if k == 29u8 {
        let operand = try builder.pop_value(span)
        let present(sc) = fact.scalar else { throw LoweringError.Inconsistent(span) }
        builder.emit(Operation.Ext(ExtOp.make(22u8, DataType.from_scalar(sc), operand.slot)), sc, span)
        return
    }
    if k == 30u8 {
        let new_val = try builder.pop_value(span)
        let present(res_ty) = value_type(mut builder.types, fact) else { throw LoweringError.Inconsistent(span) }
        let val_ty = if let present(st) = builder.types.stored_type(res_ty) { st } else { res_ty }
        if flags == 0u8 {
            let ptr_val = try builder.pop_value(span)
            builder.emit_value(Operation.Ext(ExtOp.make(5u8, val_ty, ptr_val.slot)), val_ty, span)
            if owns_value(checked, builder.types, val_ty) { try builder.protect(val_ty, span) }
            let old_val = try builder.pop_value(span)
            let raw_new = try builder.take_value(new_val, span)
            builder.emit(Operation.Ext(ExtOp.make(6u8, val_ty, ptr_val.slot, raw_new.slot)), Scalar.Unit, span)
            let _ = try builder.pop_value(span)
            builder.values.push(old_val)
        } else {
            let dest_place = try storage_place(mut builder, source, parsed, checked, expressions, signature, a, true)
            builder.emit_value(Operation.Ext(ExtOp.make(5u8, val_ty, dest_place.slot)), val_ty, span)
            if owns_value(checked, builder.types, val_ty) { try builder.protect(val_ty, span) }
            let old_val = try builder.pop_value(span)
            let raw_new = try builder.take_value(new_val, span)
            builder.emit(Operation.Ext(ExtOp.make(6u8, val_ty, dest_place.slot, raw_new.slot)), Scalar.Unit, span)
            let _ = try builder.pop_value(span)
            builder.values.push(old_val)
        }
        return
    }
    if k == 31u8 {
        var idx_val = try builder.pop_value(span)
        if let present(sc) = idx_val.value_type.scalar(), !sc.is(Scalar.Usize) {
            builder.emit(Operation.Cast(sc, Scalar.Usize, idx_val.slot), Scalar.Usize, span)
            idx_val = try builder.pop_value(span)
        }
        var base_a = a
        while parsed.nodes[base_a.index as usize].kind.is(NodeKind.Group) {
            base_a = child(parsed, parsed.nodes[base_a.index as usize], 0usize)
        }
        let an = parsed.nodes[base_a.index as usize]
        var iter_place = if an.kind.is(NodeKind.Name) || an.kind.is(NodeKind.Field) || an.kind.is(NodeKind.Index) {
            try storage_place(mut builder, source, parsed, checked, expressions, signature, a)
        } else {
            let bv = try builder.pop_value(span)
            if bv.root.is_present() { try builder.read_value(bv, span, false) }
            else if builder.types.stored_type(bv.value_type).is_none() && builder.types.as_place(bv.value_type).is_present() {
                try builder.address(bv, span)
                try builder.pop_value(span)
            } else { bv }
        }
        let present(st_iter) = builder.types.stored_type(iter_place.value_type) else { throw LoweringError.Inconsistent(span) }
        let present(first_prod) = builder.types.product_of(st_iter) else { throw LoweringError.Inconsistent(span) }
        var iter_prod = first_prod
        while checked[iter_prod.module_index].products[iter_prod.index].fields.len() == 1usize {
            let ift0 = checked[iter_prod.module_index].products[iter_prod.index].fields[0usize].field_type.id()
            let present(next_prod) = builder.types.product_of(DataType.Store(ift0)) else {
                throw LoweringError.Inconsistent(span)
            }
            builder.emit_value(Operation.ProjectStorage(iter_prod, 0usize, iter_place.slot), builder.types.place(Pointee.Product(next_prod), PointerAccess.Read), span)
            iter_place = try builder.pop_value(span)
            iter_prod = next_prod
        }
        let ptr_ft = checked[iter_prod.module_index].products[iter_prod.index].fields[0usize].field_type
        let ptr_dt = try field_data_type(mut builder.types, ptr_ft, span)
        builder.emit_value(Operation.LoadField(iter_prod, 0usize, iter_place.slot), ptr_dt, span)
        let ptr_val = try builder.pop_value(span)
        builder.emit_value(Operation.LoadField(iter_prod, 2usize, iter_place.slot), DataType.from_scalar(Scalar.Usize), span)
        let head_val = try builder.pop_value(span)
        builder.emit(Operation.Arithmetic(Arithmetic.Add, Scalar.Usize, head_val.slot, idx_val.slot), Scalar.Usize, span)
        let real_idx = try builder.pop_value(span)
        let present(res_ty) = value_type(mut builder.types, fact) else { throw LoweringError.Inconsistent(span) }
        let elem_ty = if let present(st) = builder.types.stored_type(res_ty) { st } else { res_ty }
        builder.emit_value(Operation.Ext(ExtOp.make(4u8, elem_ty, ptr_val.slot, real_idx.slot)), ptr_dt, span)
        let elem_ptr = try builder.pop_value(span)
        builder.emit_value(Operation.Ext(ExtOp.make(3u8, res_ty, elem_ptr.slot)), res_ty, span)
        return
    }
    if k == 32u8 {
        let val = try builder.pop_value(span)
        let state_place = try storage_place(mut builder, source, parsed, checked, expressions, signature, b, true)
        let wf = FunctionId(flags as usize, c.index as usize)
        let wf_param = checked[wf.module_index].functions[wf.index].parameters[1usize]
        try lower_hash_write(mut builder, checked, wf, wf_param, state_place, val, span)
        builder.emit(Operation.Unit, Scalar.Unit, span)
        return
    }
    if k == 33u8 {
        let mid = try builder.pop_value(span)
        let slice = if flags == 2u8 {
            try storage_place(mut builder, source, parsed, checked, expressions, signature, a, true)
        } else {
            try builder.pop_value(span)
        }
        let present(rt_33) = value_type(mut builder.types, fact) else { throw LoweringError.Inconsistent(span) }
        let present(tuple_id) = builder.types.product_of(rt_33) else { throw LoweringError.Inconsistent(span) }
        let is_text = builder.types.is_text_data(slice.value_type)
        let elem_dt = if is_text {
            DataType.from_scalar(Scalar.U8)
        } else if let present(el) = builder.types.slice_element_of(slice.value_type) {
            el
        } else if let present(arr) = builder.types.array_or_place(slice.value_type) {
            DataType.from_scalar(arr.element)
        } else {
            DataType.from_scalar(Scalar.U8)
        }
        let mid_slot = mid.slot
        let (range_base, range_mid) = if is_text {
            let anon_bytes = builder.types.tracked_slice(SliceElement.Byte, SliceBacking.Anonymous)
            builder.emit_value(Operation.TextBytes(slice.slot), anon_bytes, span)
            let tb = try builder.pop_value(span)
            builder.emit(Operation.SliceLength(tb.slot), Scalar.Usize, span)
            let tlen = try builder.pop_value(span)
            builder.emit(Operation.Compare(Comparison.LessEqual, Scalar.Usize, mid_slot, tlen.slot), Scalar.Bool, span)
            let in_range = try builder.pop_value(span)
            let base_vals = builder.values.len()
            let bad_blk = builder.continuation(none, span)
            let mid_c = mid
            builder.values.push(tb)
            builder.values.push(mid_c)
            builder.values.push(tlen)
            let ok_blk = builder.continuation(none, span)
            let chk_byte = builder.continuation(none, span)
            let go_chk = builder.edge(chk_byte)
            builder.values.truncate(base_vals)
            let go_bad = builder.edge(bad_blk)
            builder.close(Terminator.Branch(in_range.slot, take go_chk, take go_bad))
            builder.enter(chk_byte)
            let c_tb = builder.values[base_vals]
            let c_mid = builder.values[base_vals + 1usize]
            let c_len = builder.values[base_vals + 2usize]
            builder.emit(Operation.Compare(Comparison.Equal, Scalar.Usize, c_mid.slot, c_len.slot), Scalar.Bool, span)
            let at_end = try builder.pop_value(span)
            let chk_utf8 = builder.continuation(none, span)
            let go_end = builder.edge(ok_blk)
            let go_utf8 = builder.edge(chk_utf8)
            builder.close(Terminator.Branch(at_end.slot, take go_end, take go_utf8))
            builder.enter(chk_utf8)
            let u_tb = builder.values[base_vals]
            let u_mid = builder.values[base_vals + 1usize]
            builder.emit_value(Operation.SliceIndex(u_tb.slot, u_mid.slot, Scalar.Usize, DataType.from_scalar(Scalar.U8), false), DataType.from_scalar(Scalar.U8), span)
            let b_at = try builder.pop_value(span)
            builder.emit(Operation.Integer(Scalar.U8, 0xc0u128), Scalar.U8, span)
            let m_c0 = try builder.pop_value(span)
            builder.emit(Operation.Integer(Scalar.U8, 0x80u128), Scalar.U8, span)
            let m_80 = try builder.pop_value(span)
            builder.emit(Operation.Bitwise(Bitwise.And, Scalar.U8, b_at.slot, m_c0.slot), Scalar.U8, span)
            let masked = try builder.pop_value(span)
            builder.emit(Operation.Compare(Comparison.NotEqual, Scalar.U8, masked.slot, m_80.slot), Scalar.Bool, span)
            let valid_b = try builder.pop_value(span)
            let go_ok = builder.edge(ok_blk)
            builder.values.truncate(base_vals)
            let go_bad2 = builder.edge(bad_blk)
            builder.close(Terminator.Branch(valid_b.slot, take go_ok, take go_bad2))
            builder.enter(bad_blk)
            let static_text = builder.types.text_data(SliceBacking.Static)
            builder.emit_value(Operation.StaticView(b"byte index is not a char boundary".to_vec(), true), static_text, span)
            let msg = try builder.pop_value(span)
            builder.close(Terminator.Panic(msg.slot))
            builder.enter(ok_blk)
            let _ = try builder.pop_value(span)
            let ok_mid = try builder.pop_value(span)
            let ok_tb = try builder.pop_value(span)
            (ok_tb, ok_mid)
        } else if builder.types.is_byte_view_data(slice.value_type) ||
            builder.types.slice_of(slice.value_type).is_present() ||
            builder.types.array_or_place(slice.value_type).is_present() || builder.types.byte_slice_pointer_of(slice.value_type).is_present() ||
            builder.types.mutable_bytes_of(slice.value_type).is_present() {
            (slice, mid)
        } else {
            let anon_bytes = builder.types.tracked_slice(SliceElement.Byte, SliceBacking.Anonymous)
            builder.emit_value(Operation.Ext(ExtOp.make(3u8, anon_bytes, slice.slot)), anon_bytes, span)
            (try builder.pop_value(span), mid)
        }
        builder.emit(Operation.Integer(Scalar.Usize, 0u128), Scalar.Usize, span)
        let zero = try builder.pop_value(span)
        let range_se = if elem_dt.is_scalar(Scalar.U8) { SliceElement.Byte } else { builder.types.slice_element_from_data(elem_dt).or(SliceElement.Byte) }
        let range_ty = builder.types.tracked_slice(range_se, SliceBacking.Anonymous)
        builder.emit_value(Operation.SliceRange(range_base.slot, zero.slot, present(range_mid.slot), false, elem_dt), range_ty, span)
        let left_raw = try builder.pop_value(span)
        builder.emit_value(Operation.SliceRange(range_base.slot, range_mid.slot, none, false, elem_dt), range_ty, span)
        let right_raw = try builder.pop_value(span)
        if tuple_id.module_index >= checked.len() || tuple_id.index >= checked[tuple_id.module_index].products.len() { throw LoweringError.Unsupported(span) }
        let tfields = read checked[tuple_id.module_index].products[tuple_id.index].fields
        let left_ty = try field_type_at(mut builder.types, tfields, 0usize, span)
        let right_ty = try field_type_at(mut builder.types, tfields, 1usize, span)
        let left = if left_raw.value_type.is(left_ty) { left_raw } else {
            builder.emit_value(Operation.Ext(ExtOp.make(3u8, left_ty, left_raw.slot)), left_ty, span)
            try builder.pop_value(span)
        }
        let right = if right_raw.value_type.is(right_ty) { right_raw } else {
            builder.emit_value(Operation.Ext(ExtOp.make(3u8, right_ty, right_raw.slot)), right_ty, span)
            try builder.pop_value(span)
        }
        let tup_dt = builder.types.product_data(tuple_id)
        builder.emit_value(Operation.Construct(tuple_id, alloc.vec.from_array([left.slot, right.slot])), tup_dt, span)
        return
    }
    if k == 34u8 {
        let needle = try builder.pop_value(span)
        let haystack = try builder.pop_value(span)
        let res_ty = value_type(mut builder.types, fact)
        try lower_byte_view_op(mut builder, haystack, needle, flags, res_ty, span)
        return
    }
    if k == 35u8 {
        let key_raw = try builder.pop_value(span)
        let an = parsed.nodes[a.index as usize]
        var base_v = if an.kind.is(NodeKind.Name) || an.kind.is(NodeKind.Field) || an.kind.is(NodeKind.Index) {
            try storage_place(mut builder, source, parsed, checked, expressions, signature, a, false)
        } else {
            let bv = try builder.pop_value(span)
            if bv.root.is_present() { try builder.read_value(bv, span, false) }
            else if builder.types.stored_type(bv.value_type).is_none() && builder.types.as_place(bv.value_type).is_present() {
                try builder.address(bv, span)
                try builder.pop_value(span)
            } else { bv }
        }
        let callee_id = FunctionId(flags as usize, c.index as usize)
        let callee = read checked[callee_id.module_index].functions[callee_id.index]
        var temp_forget = List<usize>()
        var temp_borrow = List<usize>()
        if !callee.parameters.is_empty() && !base_v.value_type.is(callee.parameters[0usize]) {
            if let present(c0) = try coerce_call_arg(mut builder, checked, base_v, callee.parameters[0usize], id.index, span, mut temp_forget) {
                base_v = c0
            }
        }
        var key_v = key_raw
        if callee.parameters.len() >= 2usize {
            let p1 = callee.parameters[1usize]
            if key_v.root.is_present() {
                if builder.types.stored_type(p1).is_present() {
                    let borrowed = try builder.read_value(key_v, span, !builder.types.is_read_place(p1))
                    if let present(r) = key_v.root {
                        var owned_by_local = false
                        for lb in builder.locals.as_slice() {
                            if lb.value.root == present(r) { owned_by_local = true; break }
                        }
                        if !owned_by_local { temp_borrow.push(r) }
                    }
                    key_v = borrowed
                } else {
                    key_v = try builder.take_value(key_v, span)
                }
            } else if !key_v.value_type.is(p1) {
                if let present(c1) = try coerce_call_arg(mut builder, checked, key_v, p1, id.index, span, mut temp_forget) {
                    key_v = c1
                } else if builder.types.stored_type(p1).is_present() && builder.types.stored_type(key_v.value_type).is_none() && builder.types.as_place(key_v.value_type).is_present() {
                    try builder.address(key_v, span)
                    key_v = try builder.pop_value(span)
                } else if builder.types.stored_type(p1).is_none(), let present(st) = builder.types.stored_type(key_v.value_type), !owns_value(checked, builder.types, st) {
                    key_v = try builder.load(key_v, span)
                }
            }
        }
        builder.emit_value(Operation.Call(callee_id, alloc.vec.from_array([base_v.slot, key_v.slot])), callee.result, span)
        let opt_v = try builder.pop_value(span)
        for tr in temp_borrow.as_slice() {
            builder.blocks[builder.current].instructions.push(Instruction(Operation.DropOwned(tr), span))
        }
        for fr in temp_forget.as_slice() {
            builder.emit_value(Operation.MoveOwned(fr), builder.owned[fr].value_type, span)
            let mv = try builder.pop_value(span)
            builder.emit(Operation.Ext(ExtOp.make(24u8, DataType.from_scalar(Scalar.Unit), mv.slot)), Scalar.Unit, span)
            let _ = try builder.pop_value(span)
        }
        let present(payload) = builder.types.optional_payload_of(opt_v.value_type) else { throw LoweringError.Inconsistent(span) }
        let matched = builder.continuation(present(builder.types.copy_value_type(payload)), span)
        let missed = builder.continuation(none, span)
        let taken = builder.edge(matched)
        let skipped = builder.edge(missed)
        builder.close(Terminator.SwitchOptional(payload, opt_v.slot, take taken, take skipped))
        builder.enter(missed)
        builder.close(Terminator.Abort)
        builder.enter(matched)
        var elem = try builder.pop_value(span)
        if let present(rt) = value_type(mut builder.types, fact), !elem.value_type.is(rt) {
            if let present(_) = builder.types.pointer_of(elem.value_type) {
                if builder.types.stored_type(rt).is_present() {
                    builder.emit_value(Operation.Ext(ExtOp.make(3u8, rt, elem.slot)), rt, span)
                    elem = try builder.pop_value(span)
                } else if !owns_value(checked, builder.types, rt) {
                    builder.emit_value(Operation.Ext(ExtOp.make(5u8, rt, elem.slot)), rt, span)
                    elem = try builder.pop_value(span)
                }
            } else {
                elem = try coerce_value_to(mut builder, checked, elem, rt, span)
            }
        }
        builder.values.push(elem)
        return
    }
    if k == 36u8 {
        let raw_recv = try builder.pop_value(span)
        var recv_v = if raw_recv.root.is_present() { try builder.read_value(raw_recv, span, true) }
            else if builder.types.stored_type(raw_recv.value_type).is_none() {
                try builder.address(raw_recv, span)
                try builder.pop_value(span)
            } else { raw_recv }
        let present(cell_prod) = if let present((p, _)) = builder.types.product_place(recv_v.value_type) { present(p) } else { match recv_v.value_type {
            _ => none,
        } } else { throw LoweringError.Inconsistent(span) }
        let cell_pl = if let present(_) = builder.types.mut_product_place(recv_v.value_type) { recv_v } else {
            let pp = builder.types.place(Pointee.Product(cell_prod), PointerAccess.Mut)
            builder.emit_value(Operation.Ext(ExtOp.make(3u8, pp, recv_v.slot)), pp, span)
            try builder.pop_value(span)
        }
        let present(res_ty) = value_type(mut builder.types, fact) else { throw LoweringError.Inconsistent(span) }
        let present(out_ty) = builder.types.outcome_of(res_ty) else { throw LoweringError.Inconsistent(span) }
        let ok_ty = builder.types.effect_value_type(out_ty.ok)
        let err_ty = builder.types.effect_value_type(out_ty.err)
        let is_mut = if let present(ep) = builder.types.product_of(err_ty),
            checked[ep.module_index].products[ep.index].name.as_slice() == b"BorrowMutError" { true }
            else if let present(gp) = builder.types.product_of(ok_ty),
            checked[gp.module_index].products[gp.index].name.as_slice() == b"RefMut" { true }
            else { false }
        let res_owned = owns_value(checked, builder.types, res_ty)
        builder.emit_value(Operation.ProjectStorage(cell_prod, 0usize, cell_pl.slot), builder.types.place(Pointee.Scalar(Scalar.Isize), PointerAccess.Mut), span)
        let borrow_ptr = try builder.pop_value(span)
        let cur_borrow = try builder.load(borrow_ptr, span)
        builder.emit(Operation.Integer(Scalar.Isize, 0u128), Scalar.Isize, span)
        let zero_i = try builder.pop_value(span)
        let can_borrow = if is_mut {
            builder.emit(Operation.Compare(Comparison.Equal, Scalar.Isize, cur_borrow.slot, zero_i.slot), Scalar.Bool, span)
            try builder.pop_value(span)
        } else {
            builder.emit(Operation.Compare(Comparison.GreaterEqual, Scalar.Isize, cur_borrow.slot, zero_i.slot), Scalar.Bool, span)
            try builder.pop_value(span)
        }
        let out_root_opt = if res_owned { present(builder.new_root(res_ty)) } else { none }
        let base_vals = builder.values.len()
        let done = builder.continuation(if res_owned { none } else { present(res_ty) }, span)
        let ok_blk = builder.continuation(none, span)
        let err_blk = builder.continuation(none, span)
        builder.values.push(cell_pl)
        builder.values.push(borrow_ptr)
        builder.values.push(cur_borrow)
        let go_ok = builder.edge(ok_blk)
        builder.values.truncate(base_vals)
        let go_err = builder.edge(err_blk)
        builder.close(Terminator.Branch(can_borrow.slot, take go_ok, take go_err))

        builder.enter(ok_blk)
        let ok_cur_b = try builder.pop_value(span)
        let ok_bptr = try builder.pop_value(span)
        let ok_cell = try builder.pop_value(span)
        builder.emit(Operation.Integer(Scalar.Isize, 1u128), Scalar.Isize, span)
        let one_i = try builder.pop_value(span)
        let next_borrow = if is_mut {
            builder.emit(Operation.Integer(Scalar.Isize, 0u128), Scalar.Isize, span)
            let z_m = try builder.pop_value(span)
            builder.emit(Operation.WrappingSub(Scalar.Isize, z_m.slot, one_i.slot), Scalar.Isize, span)
            try builder.pop_value(span)
        } else {
            builder.emit(Operation.Arithmetic(Arithmetic.Add, Scalar.Isize, ok_cur_b.slot, one_i.slot), Scalar.Isize, span)
            try builder.pop_value(span)
        }
        let ok_bptr_slot = ok_bptr.slot
        let ok_bptr_ty = ok_bptr.value_type
        let next_borrow_slot = next_borrow.slot
        try builder.store(ok_bptr, next_borrow, span)
        let ok_val = if let present(gp) = builder.types.product_of(ok_ty) {
            if gp.module_index >= checked.len() || gp.index >= checked[gp.module_index].products.len() { throw LoweringError.Unsupported(span) }
            let gfields = read checked[gp.module_index].products[gp.index].fields
            if cell_prod.module_index >= checked.len() || cell_prod.index >= checked[cell_prod.module_index].products.len() { throw LoweringError.Unsupported(span) }
            let cell_fields = read checked[cell_prod.module_index].products[cell_prod.index].fields
            let val_f_dt = if cell_fields.len() >= 2usize {
                present(try field_data_type(mut builder.types, cell_fields[1usize].field_type, span))
            } else { none }
            var gargs = with_capacity<usize>(gfields.len())
            for fi in 0usize..gfields.len() {
                let fdt = try field_data_type(mut builder.types, gfields[fi].field_type, span)
                if fi == 0usize, let present(vdt) = val_f_dt {
                    if builder.types.is_thin_pointer(fdt) || builder.types.product_place(fdt).is_present() {
                        let p_ty = builder.types.as_place(vdt).or(builder.types.place(Pointee.Product(cell_prod), PointerAccess.Mut))
                        builder.emit_value(Operation.ProjectStorage(cell_prod, 1usize, ok_cell.slot), p_ty, span)
                        let vp = try builder.pop_value(span)
                        if vp.value_type.is(fdt) { gargs.push(vp.slot) }
                        else {
                            builder.emit_value(Operation.Ext(ExtOp.make(3u8, fdt, vp.slot)), fdt, span)
                            gargs.push((try builder.pop_value(span)).slot)
                        }
                    } else if vdt.is(fdt) && !owns_value(checked, builder.types, vdt) {
                        builder.emit_value(Operation.LoadField(cell_prod, 1usize, ok_cell.slot), vdt, span)
                        gargs.push((try builder.pop_value(span)).slot)
                    } else {
                        let zv = try emit_zero_value(mut builder, checked, fdt, span)
                        gargs.push(zv.slot)
                    }
                } else if fi == 1usize {
                    let bp_s = ok_bptr_slot
                    let nb_s = next_borrow_slot
                    if builder.types.is_thin_pointer(fdt) || builder.types.scalar_place(fdt).is_present() {
                        if ok_bptr_ty.is(fdt) { gargs.push(bp_s) }
                        else {
                            builder.emit_value(Operation.Ext(ExtOp.make(3u8, fdt, bp_s)), fdt, span)
                            gargs.push((try builder.pop_value(span)).slot)
                        }
                    } else if fdt.is_scalar(Scalar.Isize) {
                        gargs.push(nb_s)
                    } else {
                        let zv = try emit_zero_value(mut builder, checked, fdt, span)
                        gargs.push(zv.slot)
                    }
                } else {
                    let zv = try emit_zero_value(mut builder, checked, fdt, span)
                    gargs.push(zv.slot)
                }
            }
            builder.emit_value(Operation.Construct(gp, take gargs), ok_ty, span)
            try builder.pop_value(span)
        } else {
            builder.emit_value(Operation.Ext(ExtOp.make(3u8, ok_ty, ok_cell.slot)), ok_ty, span)
            try builder.pop_value(span)
        }
        builder.emit_value(Operation.ConstructOutcome(out_ty, false, ok_val.slot), res_ty, span)
        if let present(orv) = out_root_opt, let present(or_idx) = orv.root {
            let ov = try builder.pop_value(span)
            builder.blocks[builder.current].instructions.push(Instruction(Operation.InitOwned(or_idx, ov.slot), span))
        }
        let j_ok = builder.edge(done)
        builder.close(Terminator.Jump(take j_ok))

        builder.enter(err_blk)
        let err_val = try emit_zero_value(mut builder, checked, err_ty, span)
        builder.emit_value(Operation.ConstructOutcome(out_ty, true, err_val.slot), res_ty, span)
        if let present(orv) = out_root_opt, let present(or_idx) = orv.root {
            let ev = try builder.pop_value(span)
            builder.blocks[builder.current].instructions.push(Instruction(Operation.InitOwned(or_idx, ev.slot), span))
        }
        let j_err = builder.edge(done)
        builder.close(Terminator.Jump(take j_err))

        builder.enter(done)
        if let present(orv) = out_root_opt { builder.values.push(orv) }
        return
    }
    if k == 37u8 {
        let right = try builder.pop_value(span)
        let left = try builder.pop_value(span)
        let present(ord_vt) = value_type(mut builder.types, fact) else { throw LoweringError.Inconsistent(span) }
        let present(ord_id) = builder.types.enumeration_of(ord_vt) else { throw LoweringError.Inconsistent(span) }
        let ord_enum = read checked[ord_id.module_index].enumerations[ord_id.index]
        let present(less_idx) = ord_enum.variant_indices.get(b"Less".to_vec()) else { throw LoweringError.Inconsistent(span) }
        let present(eq_idx) = ord_enum.variant_indices.get(b"Equal".to_vec()) else { throw LoweringError.Inconsistent(span) }
        let present(gt_idx) = ord_enum.variant_indices.get(b"Greater".to_vec()) else { throw LoweringError.Inconsistent(span) }
        let less_bits = ord_enum.variants[*less_idx].discriminant_bits
        let eq_bits = ord_enum.variants[*eq_idx].discriminant_bits
        let gt_bits = ord_enum.variants[*gt_idx].discriminant_bits
        let ord_ty = builder.types.enumeration_data(ord_id)
        if flags == 2u8 {
            try lower_value_cmp(mut builder, checked, left, right, ord_id, less_bits, eq_bits, gt_bits, span)
            return
        }
        if flags == 1u8 {
            let anon_bytes = builder.types.tracked_slice(SliceElement.Byte, SliceBacking.Anonymous)
            let lhs_b = if builder.types.is_text_data(left.value_type) {
                builder.emit_value(Operation.TextBytes(left.slot), anon_bytes, span)
                let tb = try builder.pop_value(span)
                builder.emit_value(Operation.Ext(ExtOp.make(3u8, anon_bytes, tb.slot)), anon_bytes, span)
                try builder.pop_value(span)
            } else if let present(bp) = builder.types.read_byte_product_of(left.value_type) {
                builder.emit_value(Operation.ProjectByteTail(bp, left.slot), anon_bytes, span)
                try builder.pop_value(span)
            } else {
                builder.emit_value(Operation.Ext(ExtOp.make(3u8, anon_bytes, left.slot)), anon_bytes, span)
                try builder.pop_value(span)
            }
            let rhs_b = if builder.types.is_text_data(right.value_type) {
                builder.emit_value(Operation.TextBytes(right.slot), anon_bytes, span)
                let tb = try builder.pop_value(span)
                builder.emit_value(Operation.Ext(ExtOp.make(3u8, anon_bytes, tb.slot)), anon_bytes, span)
                try builder.pop_value(span)
            } else if let present(bp) = builder.types.read_byte_product_of(right.value_type) {
                builder.emit_value(Operation.ProjectByteTail(bp, right.slot), anon_bytes, span)
                try builder.pop_value(span)
            } else {
                builder.emit_value(Operation.Ext(ExtOp.make(3u8, anon_bytes, right.slot)), anon_bytes, span)
                try builder.pop_value(span)
            }
            builder.emit(Operation.SliceLength(lhs_b.slot), Scalar.Usize, span)
            let llen = try builder.pop_value(span)
            builder.emit(Operation.SliceLength(rhs_b.slot), Scalar.Usize, span)
            let rlen = try builder.pop_value(span)
            let done = builder.continuation(present(ord_ty), span)
            let base_v = builder.values.len()
            builder.values.push(lhs_b)
            builder.values.push(rhs_b)
            builder.values.push(llen)
            builder.values.push(rlen)
            builder.emit(Operation.Integer(Scalar.Usize, 0u128), Scalar.Usize, span)
            let hdr = builder.continuation(none, span)
            let go_hdr = builder.edge(hdr)
            builder.close(Terminator.Jump(take go_hdr))
            builder.enter(hdr)
            let c_l = builder.values[base_v]
            let c_r = builder.values[base_v + 1usize]
            let c_ll = builder.values[base_v + 2usize]
            let c_rl = builder.values[base_v + 3usize]
            let c_i = builder.values[base_v + 4usize]
            builder.emit(Operation.Compare(Comparison.Less, Scalar.Usize, c_i.slot, c_ll.slot), Scalar.Bool, span)
            let i_lt_l = try builder.pop_value(span)
            builder.emit(Operation.Compare(Comparison.Less, Scalar.Usize, c_i.slot, c_rl.slot), Scalar.Bool, span)
            let i_lt_r = try builder.pop_value(span)
            builder.emit(Operation.Bitwise(nylon_ir.Bitwise.And, Scalar.Bool, i_lt_l.slot, i_lt_r.slot), Scalar.Bool, span)
            let both_in = try builder.pop_value(span)
            let cmp_byte = builder.continuation(none, span)
            let cmp_len = builder.continuation(none, span)
            let go_b = builder.edge(cmp_byte)
            let go_l = builder.edge(cmp_len)
            builder.close(Terminator.Branch(both_in.slot, take go_b, take go_l))
            builder.enter(cmp_byte)
            let cb_l = builder.values[base_v]
            let cb_r = builder.values[base_v + 1usize]
            let cb_i = builder.values[base_v + 4usize]
            builder.emit_value(Operation.SliceIndex(cb_l.slot, cb_i.slot, Scalar.Usize, DataType.from_scalar(Scalar.U8), false), DataType.from_scalar(Scalar.U8), span)
            let lb = try builder.pop_value(span)
            builder.emit_value(Operation.SliceIndex(cb_r.slot, cb_i.slot, Scalar.Usize, DataType.from_scalar(Scalar.U8), false), DataType.from_scalar(Scalar.U8), span)
            let rb = try builder.pop_value(span)
            builder.emit(Operation.Compare(Comparison.Equal, Scalar.U8, lb.slot, rb.slot), Scalar.Bool, span)
            let beq = try builder.pop_value(span)
            let adv_blk = builder.continuation(none, span)
            let go_adv = builder.edge(adv_blk)
            builder.values.push(lb)
            builder.values.push(rb)
            let diff_hdr = builder.continuation(none, span)
            let go_diff = builder.edge(diff_hdr)
            let _ = try builder.pop_value(span)
            let _ = try builder.pop_value(span)
            builder.close(Terminator.Branch(beq.slot, take go_adv, take go_diff))
            builder.enter(adv_blk)
            let ai = builder.values[base_v + 4usize]
            builder.emit(Operation.Integer(Scalar.Usize, 1u128), Scalar.Usize, span)
            let one = try builder.pop_value(span)
            builder.emit(Operation.Arithmetic(Arithmetic.Add, Scalar.Usize, ai.slot, one.slot), Scalar.Usize, span)
            builder.values[base_v + 4usize] = try builder.pop_value(span)
            let back = builder.edge(hdr)
            builder.close(Terminator.Jump(take back))
            builder.enter(diff_hdr)
            let dr_b = try builder.pop_value(span)
            let dl_b = try builder.pop_value(span)
            builder.values.truncate(base_v)
            builder.emit(Operation.Compare(Comparison.Less, Scalar.U8, dl_b.slot, dr_b.slot), Scalar.Bool, span)
            let blt = try builder.pop_value(span)
            let blt_y = builder.continuation(none, span)
            let blt_n = builder.continuation(none, span)
            let gy = builder.edge(blt_y)
            let gn = builder.edge(blt_n)
            builder.close(Terminator.Branch(blt.slot, take gy, take gn))
            builder.enter(blt_y)
            builder.emit_value(Operation.EnumVariant(ord_id, less_bits), ord_ty, span)
            let d1 = builder.edge(done)
            builder.close(Terminator.Jump(take d1))
            builder.enter(blt_n)
            builder.emit_value(Operation.EnumVariant(ord_id, gt_bits), ord_ty, span)
            let d2 = builder.edge(done)
            builder.close(Terminator.Jump(take d2))
            builder.enter(cmp_len)
            let fin_ll = builder.values[base_v + 2usize]
            let fin_rl = builder.values[base_v + 3usize]
            builder.values.truncate(base_v)
            builder.emit(Operation.Compare(Comparison.Less, Scalar.Usize, fin_ll.slot, fin_rl.slot), Scalar.Bool, span)
            let llt = try builder.pop_value(span)
            builder.emit(Operation.Compare(Comparison.Greater, Scalar.Usize, fin_ll.slot, fin_rl.slot), Scalar.Bool, span)
            let lgt = try builder.pop_value(span)
            let llt_y = builder.continuation(none, span)
            let gly = builder.edge(llt_y)
            builder.values.push(lgt)
            let llt_n = builder.continuation(none, span)
            let gln = builder.edge(llt_n)
            let _ = try builder.pop_value(span)
            builder.close(Terminator.Branch(llt.slot, take gly, take gln))
            builder.enter(llt_y)
            builder.emit_value(Operation.EnumVariant(ord_id, less_bits), ord_ty, span)
            let d3 = builder.edge(done)
            builder.close(Terminator.Jump(take d3))
            builder.enter(llt_n)
            let lgt_in = try builder.pop_value(span)
            let lgt_y = builder.continuation(none, span)
            let lgt_n = builder.continuation(none, span)
            let ggy = builder.edge(lgt_y)
            let ggn = builder.edge(lgt_n)
            builder.close(Terminator.Branch(lgt_in.slot, take ggy, take ggn))
            builder.enter(lgt_y)
            builder.emit_value(Operation.EnumVariant(ord_id, gt_bits), ord_ty, span)
            let d4 = builder.edge(done)
            builder.close(Terminator.Jump(take d4))
            builder.enter(lgt_n)
            builder.emit_value(Operation.EnumVariant(ord_id, eq_bits), ord_ty, span)
            let d5 = builder.edge(done)
            builder.close(Terminator.Jump(take d5))
            builder.enter(done)
            return
        }
        let sc = try left.scalar(span)
        let done = builder.continuation(present(ord_ty), span)
        builder.emit(Operation.Compare(Comparison.Less, sc, left.slot, right.slot), Scalar.Bool, span)
        let is_lt = try builder.pop_value(span)
        builder.emit(Operation.Compare(Comparison.Greater, sc, left.slot, right.slot), Scalar.Bool, span)
        let is_gt = try builder.pop_value(span)
        let lt_blk = builder.continuation(none, span)
        let go_lt = builder.edge(lt_blk)
        builder.values.push(is_gt)
        let ge_blk = builder.continuation(none, span)
        let go_ge = builder.edge(ge_blk)
        let _ = try builder.pop_value(span)
        builder.close(Terminator.Branch(is_lt.slot, take go_lt, take go_ge))
        builder.enter(lt_blk)
        builder.emit_value(Operation.EnumVariant(ord_id, less_bits), ord_ty, span)
        let e_lt = builder.edge(done)
        builder.close(Terminator.Jump(take e_lt))
        builder.enter(ge_blk)
        let is_gt_in = try builder.pop_value(span)
        let gt_blk = builder.continuation(none, span)
        let eq_blk = builder.continuation(none, span)
        let go_gt = builder.edge(gt_blk)
        let go_eq = builder.edge(eq_blk)
        builder.close(Terminator.Branch(is_gt_in.slot, take go_gt, take go_eq))
        builder.enter(gt_blk)
        builder.emit_value(Operation.EnumVariant(ord_id, gt_bits), ord_ty, span)
        let e_gt = builder.edge(done)
        builder.close(Terminator.Jump(take e_gt))
        builder.enter(eq_blk)
        builder.emit_value(Operation.EnumVariant(ord_id, eq_bits), ord_ty, span)
        let e_eq = builder.edge(done)
        builder.close(Terminator.Jump(take e_eq))
        builder.enter(done)
        return
    }
    if k == 38u8 {
        let pat_val = try builder.pop_value(span)
        let recv_val = try builder.pop_value(span)
        let pat_bytes = try encode_char_utf8_bytes(mut builder, pat_val, span)
        builder.emit(Operation.SliceLength(pat_bytes.slot), Scalar.Usize, span)
        let plen_v = try builder.pop_value(span)
        let anon_bytes = builder.types.tracked_slice(SliceElement.Byte, SliceBacking.Anonymous)
        builder.emit_value(Operation.TextBytes(recv_val.slot), anon_bytes, span)
        let raw_tb = try builder.pop_value(span)
        builder.emit_value(Operation.Ext(ExtOp.make(3u8, anon_bytes, raw_tb.slot)), anon_bytes, span)
        let bytes = try builder.pop_value(span)
        builder.emit(Operation.SliceLength(bytes.slot), Scalar.Usize, span)
        let len_v = try builder.pop_value(span)
        let base_vals = builder.values.len()
        builder.values.push(bytes)
        builder.values.push(pat_bytes)
        builder.values.push(plen_v)
        builder.emit(Operation.Integer(Scalar.Usize, 0u128), Scalar.Usize, span)
        builder.values.push(len_v)
        let fwd_hdr = builder.continuation(none, span)
        let start_fwd = builder.edge(fwd_hdr)
        builder.close(Terminator.Jump(take start_fwd))
        builder.enter(fwd_hdr)
        let f_plen = builder.values[base_vals + 2usize]
        let f_lo = builder.values[base_vals + 3usize]
        let f_hi = builder.values[base_vals + 4usize]
        builder.emit(Operation.Arithmetic(Arithmetic.Subtract, Scalar.Usize, f_hi.slot, f_lo.slot), Scalar.Usize, span)
        let f_avail = try builder.pop_value(span)
        builder.emit(Operation.Compare(Comparison.GreaterEqual, Scalar.Usize, f_avail.slot, f_plen.slot), Scalar.Bool, span)
        let f_in = try builder.pop_value(span)
        let fwd_chk = builder.continuation(none, span)
        let bwd_hdr = builder.continuation(none, span)
        let go_fchk = builder.edge(fwd_chk)
        let go_bwd1 = builder.edge(bwd_hdr)
        builder.close(Terminator.Branch(f_in.slot, take go_fchk, take go_bwd1))
        builder.enter(fwd_chk)
        builder.emit(Operation.Integer(Scalar.Usize, 0u128), Scalar.Usize, span)
        let f_j0 = try builder.pop_value(span)
        builder.values.push(f_j0)
        let fwd_inner = builder.continuation(none, span)
        let g_fi = builder.edge(fwd_inner)
        builder.close(Terminator.Jump(take g_fi))
        builder.enter(fwd_inner)
        let fi_bytes = builder.values[base_vals]
        let fi_pat = builder.values[base_vals + 1usize]
        let fi_plen = builder.values[base_vals + 2usize]
        let fi_lo = builder.values[base_vals + 3usize]
        let fi_j = builder.values[base_vals + 5usize]
        builder.emit(Operation.Compare(Comparison.Less, Scalar.Usize, fi_j.slot, fi_plen.slot), Scalar.Bool, span)
        let fi_more = try builder.pop_value(span)
        let fi_byte = builder.continuation(none, span)
        let g_fib = builder.edge(fi_byte)
        // Advancing past a full match drops the inner index before re-entering the header.
        builder.values.truncate(base_vals + 5usize)
        let fwd_adv = builder.continuation(none, span)
        let go_fadv = builder.edge(fwd_adv)
        let fi_j_slot = fi_j.slot
        let fi_j2 = fi_j
        builder.values.push(fi_j)
        builder.close(Terminator.Branch(fi_more.slot, take g_fib, take go_fadv))
        builder.enter(fi_byte)
        builder.emit(Operation.Arithmetic(Arithmetic.Add, Scalar.Usize, fi_lo.slot, fi_j_slot), Scalar.Usize, span)
        let fi_idx = try builder.pop_value(span)
        builder.emit_value(Operation.SliceIndex(fi_bytes.slot, fi_idx.slot, Scalar.Usize, DataType.from_scalar(Scalar.U8), false), DataType.from_scalar(Scalar.U8), span)
        let fc_b = try builder.pop_value(span)
        builder.emit_value(Operation.SliceIndex(fi_pat.slot, fi_j_slot, Scalar.Usize, DataType.from_scalar(Scalar.U8), false), DataType.from_scalar(Scalar.U8), span)
        let fc_pb = try builder.pop_value(span)
        builder.emit(Operation.Compare(Comparison.Equal, Scalar.U8, fc_b.slot, fc_pb.slot), Scalar.Bool, span)
        let fc_eq = try builder.pop_value(span)
        let fi_next_j = builder.continuation(none, span)
        let go_fnj = builder.edge(fi_next_j)
        builder.values.truncate(base_vals + 5usize)
        let go_bwd2 = builder.edge(bwd_hdr)
        builder.values.push(fi_j2)
        builder.close(Terminator.Branch(fc_eq.slot, take go_fnj, take go_bwd2))
        builder.enter(fi_next_j)
        let fn_j = builder.values[base_vals + 5usize]
        builder.emit(Operation.Integer(Scalar.Usize, 1u128), Scalar.Usize, span)
        let one_fj = try builder.pop_value(span)
        builder.emit(Operation.Arithmetic(Arithmetic.Add, Scalar.Usize, fn_j.slot, one_fj.slot), Scalar.Usize, span)
        builder.values[base_vals + 5usize] = try builder.pop_value(span)
        let back_fi = builder.edge(fwd_inner)
        builder.close(Terminator.Jump(take back_fi))
        builder.enter(fwd_adv)
        let fa_plen = builder.values[base_vals + 2usize]
        let fa_lo = builder.values[base_vals + 3usize]
        builder.emit(Operation.Arithmetic(Arithmetic.Add, Scalar.Usize, fa_lo.slot, fa_plen.slot), Scalar.Usize, span)
        builder.values[base_vals + 3usize] = try builder.pop_value(span)
        let back_fwd = builder.edge(fwd_hdr)
        builder.close(Terminator.Jump(take back_fwd))
        builder.enter(bwd_hdr)
        let b_plen = builder.values[base_vals + 2usize]
        let b_lo = builder.values[base_vals + 3usize]
        let b_hi = builder.values[base_vals + 4usize]
        builder.emit(Operation.Arithmetic(Arithmetic.Subtract, Scalar.Usize, b_hi.slot, b_lo.slot), Scalar.Usize, span)
        let b_avail = try builder.pop_value(span)
        builder.emit(Operation.Compare(Comparison.GreaterEqual, Scalar.Usize, b_avail.slot, b_plen.slot), Scalar.Bool, span)
        let b_in = try builder.pop_value(span)
        let bwd_chk = builder.continuation(none, span)
        let finish_blk = builder.continuation(none, span)
        let go_bchk = builder.edge(bwd_chk)
        let go_fin1 = builder.edge(finish_blk)
        builder.close(Terminator.Branch(b_in.slot, take go_bchk, take go_fin1))
        builder.enter(bwd_chk)
        let bc_plen = builder.values[base_vals + 2usize]
        let bc_hi = builder.values[base_vals + 4usize]
        builder.emit(Operation.Arithmetic(Arithmetic.Subtract, Scalar.Usize, bc_hi.slot, bc_plen.slot), Scalar.Usize, span)
        let prev_hi = try builder.pop_value(span)
        builder.emit(Operation.Integer(Scalar.Usize, 0u128), Scalar.Usize, span)
        let b_j0 = try builder.pop_value(span)
        builder.values.push(prev_hi)
        builder.values.push(b_j0)
        let bwd_inner = builder.continuation(none, span)
        let g_bi = builder.edge(bwd_inner)
        builder.close(Terminator.Jump(take g_bi))
        builder.enter(bwd_inner)
        let bi_bytes = builder.values[base_vals]
        let bi_pat = builder.values[base_vals + 1usize]
        let bi_plen = builder.values[base_vals + 2usize]
        let bi_prev = builder.values[base_vals + 5usize]
        let bi_j = builder.values[base_vals + 6usize]
        builder.emit(Operation.Compare(Comparison.Less, Scalar.Usize, bi_j.slot, bi_plen.slot), Scalar.Bool, span)
        let bi_more = try builder.pop_value(span)
        let bi_byte = builder.continuation(none, span)
        let g_bib = builder.edge(bi_byte)
        builder.values.truncate(base_vals + 6usize)
        let bwd_adv = builder.continuation(none, span)
        let go_badv = builder.edge(bwd_adv)
        let bi_j_slot = bi_j.slot
        let bi_j2 = bi_j
        builder.values.push(bi_j)
        builder.close(Terminator.Branch(bi_more.slot, take g_bib, take go_badv))
        builder.enter(bi_byte)
        builder.emit(Operation.Arithmetic(Arithmetic.Add, Scalar.Usize, bi_prev.slot, bi_j_slot), Scalar.Usize, span)
        let bi_idx = try builder.pop_value(span)
        builder.emit_value(Operation.SliceIndex(bi_bytes.slot, bi_idx.slot, Scalar.Usize, DataType.from_scalar(Scalar.U8), false), DataType.from_scalar(Scalar.U8), span)
        let bc_b = try builder.pop_value(span)
        builder.emit_value(Operation.SliceIndex(bi_pat.slot, bi_j_slot, Scalar.Usize, DataType.from_scalar(Scalar.U8), false), DataType.from_scalar(Scalar.U8), span)
        let bc_pb = try builder.pop_value(span)
        builder.emit(Operation.Compare(Comparison.Equal, Scalar.U8, bc_b.slot, bc_pb.slot), Scalar.Bool, span)
        let bc_eq = try builder.pop_value(span)
        let bi_next_j = builder.continuation(none, span)
        let go_bnj = builder.edge(bi_next_j)
        builder.values.truncate(base_vals + 5usize)
        let go_fin2 = builder.edge(finish_blk)
        builder.values.push(bi_prev)
        builder.values.push(bi_j2)
        builder.close(Terminator.Branch(bc_eq.slot, take go_bnj, take go_fin2))
        builder.enter(bi_next_j)
        let bn_j = builder.values[base_vals + 6usize]
        builder.emit(Operation.Integer(Scalar.Usize, 1u128), Scalar.Usize, span)
        let one_bj = try builder.pop_value(span)
        builder.emit(Operation.Arithmetic(Arithmetic.Add, Scalar.Usize, bn_j.slot, one_bj.slot), Scalar.Usize, span)
        builder.values[base_vals + 6usize] = try builder.pop_value(span)
        let back_bi = builder.edge(bwd_inner)
        builder.close(Terminator.Jump(take back_bi))
        builder.enter(bwd_adv)
        let next_hi = builder.values[base_vals + 5usize]
        builder.values[base_vals + 4usize] = next_hi
        builder.values.truncate(base_vals + 5usize)
        let back_bwd = builder.edge(bwd_hdr)
        builder.close(Terminator.Jump(take back_bwd))
        builder.enter(finish_blk)
        let fin_bytes = builder.values[base_vals]
        let fin_lo = builder.values[base_vals + 3usize]
        let fin_hi = builder.values[base_vals + 4usize]
        builder.values.truncate(base_vals)
        let anon_bytes = builder.types.tracked_slice(SliceElement.Byte, SliceBacking.Anonymous)
        let anon_text = builder.types.text_data(SliceBacking.Anonymous)
        builder.emit_value(Operation.SliceRange(fin_bytes.slot, fin_lo.slot, present(fin_hi.slot), false, DataType.from_scalar(Scalar.U8)), anon_bytes, span)
        let sub_s = try builder.pop_value(span)
        builder.emit_value(Operation.Ext(ExtOp.make(3u8, anon_text, sub_s.slot)), anon_text, span)
        return
    }
    if k == 39u8 {
        let present(res_ty) = value_type(mut builder.types, fact) else { throw LoweringError.Inconsistent(span) }
        let place = try storage_place(mut builder, source, parsed, checked, expressions, signature, a, true)
        let present(st_list) = builder.types.stored_type(place.value_type) else { throw LoweringError.Inconsistent(span) }
        let present(list_prod) = builder.types.product_of(st_list) else { throw LoweringError.Inconsistent(span) }
        let ptr_dt = try field_data_type(mut builder.types, checked[list_prod.module_index].products[list_prod.index].fields[0usize].field_type, span)
        builder.emit_value(Operation.LoadField(list_prod, 0usize, place.slot), ptr_dt, span)
        let data_v = try builder.pop_value(span)
        builder.emit_value(Operation.LoadField(list_prod, 1usize, place.slot), DataType.from_scalar(Scalar.Usize), span)
        let len_v = try builder.pop_value(span)
        builder.emit_value(Operation.Ext(ExtOp.make(8u8, res_ty, data_v.slot, len_v.slot)), res_ty, span)
        return
    }
    if k == 40u8 {
        let pb = try builder.pop_value(span)
        let pa = try builder.pop_value(span)
        let present(pt) = builder.types.pointer_of(pa.value_type) else { throw LoweringError.Inconsistent(span) }
        let elem_ty = builder.types.pointee_value_type(pt.pointee)
        if !elem_ty.is_scalar(Scalar.Unit) {
            builder.emit_value(Operation.Ext(ExtOp.make(5u8, elem_ty, pa.slot)), elem_ty, span)
            let va = try builder.pop_value(span)
            builder.emit_value(Operation.Ext(ExtOp.make(5u8, elem_ty, pb.slot)), elem_ty, span)
            let vb = try builder.pop_value(span)
            builder.emit(Operation.Ext(ExtOp.make(6u8, elem_ty, pa.slot, vb.slot)), Scalar.Unit, span)
            let _ = try builder.pop_value(span)
            builder.emit(Operation.Ext(ExtOp.make(6u8, elem_ty, pb.slot, va.slot)), Scalar.Unit, span)
            return
        }
        builder.emit(Operation.Unit, Scalar.Unit, span)
        return
    }
    if k == 42u8 {
        let operand = try builder.pop_value(span)
        let present(res_ty) = value_type(mut builder.types, fact) else { throw LoweringError.Inconsistent(span) }
        builder.emit_value(Operation.Ext(ExtOp.make(42u8, res_ty, operand.slot)), res_ty, span)
        return
    }
    if k == 43u8 {
        let vc = try builder.pop_value(span)
        let vb = try builder.pop_value(span)
        let va = try builder.pop_value(span)
        let present(res_ty) = value_type(mut builder.types, fact) else { throw LoweringError.Inconsistent(span) }
        builder.emit_value(Operation.Ext(ExtOp.make(43u8, res_ty, va.slot, vb.slot, vc.slot)), res_ty, span)
        return
    }
    if k == 44u8 {
        let vc = if c.index != 0u32 { present(try builder.pop_value(span)) } else { none }
        let vb = if b.index != 0u32 { present(try builder.pop_value(span)) } else { none }
        let va = try builder.pop_value(span)
        let present(res_ty) = value_type(mut builder.types, fact) else { throw LoweringError.Inconsistent(span) }
        if flags == 56u8 {
            builder.values.push(va)
            return
        }
        if flags >= 60u8 && flags <= 64u8 {
            // The algebraic relaxations permit the strict result.
            let present(operand) = vb else { throw LoweringError.Inconsistent(span) }
            let fsc = try va.scalar(span)
            let arith = if flags == 60u8 { Arithmetic.Add } else if flags == 61u8 { Arithmetic.Subtract }
                else if flags == 62u8 { Arithmetic.Multiply } else if flags == 63u8 { Arithmetic.Divide } else { Arithmetic.Remainder }
            builder.emit(Operation.Arithmetic(arith, fsc, va.slot, operand.slot), fsc, span)
            return
        }
        if flags == 53u8 {
            let present(cat_id) = builder.types.enumeration_of(res_ty) else { throw LoweringError.Inconsistent(span) }
            let cat_enum = read checked[cat_id.module_index].enumerations[cat_id.index]
            let present(nan_i) = cat_enum.variant_indices.get(b"Nan".to_vec()) else { throw LoweringError.Inconsistent(span) }
            let present(inf_i) = cat_enum.variant_indices.get(b"Infinite".to_vec()) else { throw LoweringError.Inconsistent(span) }
            let present(zero_i) = cat_enum.variant_indices.get(b"Zero".to_vec()) else { throw LoweringError.Inconsistent(span) }
            let present(sub_i) = cat_enum.variant_indices.get(b"Subnormal".to_vec()) else { throw LoweringError.Inconsistent(span) }
            let present(norm_i) = cat_enum.variant_indices.get(b"Normal".to_vec()) else { throw LoweringError.Inconsistent(span) }
            let nan_b = cat_enum.variants[*nan_i].discriminant_bits
            let inf_b = cat_enum.variants[*inf_i].discriminant_bits
            let zero_b = cat_enum.variants[*zero_i].discriminant_bits
            let sub_b = cat_enum.variants[*sub_i].discriminant_bits
            let norm_b = cat_enum.variants[*norm_i].discriminant_bits
            let f_sc = try va.scalar(span)
            let is_f32 = f_sc.is(Scalar.F32)
            let u_sc = if is_f32 { Scalar.U32 } else { Scalar.U64 }
            let exp_mask: u128 = if is_f32 { 0x7f800000u128 } else { 0x7ff0000000000000u128 }
            let frac_mask: u128 = if is_f32 { 0x007fffffu128 } else { 0x000fffffffffffffu128 }
            builder.emit(Operation.Ext(ExtOp.make(22u8, DataType.from_scalar(u_sc), va.slot)), u_sc, span)
            let bits = try builder.pop_value(span)
            builder.emit(Operation.Integer(u_sc, exp_mask), u_sc, span)
            let em = try builder.pop_value(span)
            builder.emit(Operation.Bitwise(nylon_ir.Bitwise.And, u_sc, bits.slot, em.slot), u_sc, span)
            let exp = try builder.pop_value(span)
            builder.emit(Operation.Integer(u_sc, frac_mask), u_sc, span)
            let fm = try builder.pop_value(span)
            builder.emit(Operation.Bitwise(nylon_ir.Bitwise.And, u_sc, bits.slot, fm.slot), u_sc, span)
            let frac = try builder.pop_value(span)
            builder.emit(Operation.Integer(u_sc, 0u128), u_sc, span)
            let uz = try builder.pop_value(span)
            builder.emit(Operation.Compare(Comparison.Equal, u_sc, exp.slot, uz.slot), Scalar.Bool, span)
            let exp_z = try builder.pop_value(span)
            builder.emit(Operation.Compare(Comparison.Equal, u_sc, exp.slot, em.slot), Scalar.Bool, span)
            let exp_max = try builder.pop_value(span)
            builder.emit(Operation.Compare(Comparison.Equal, u_sc, frac.slot, uz.slot), Scalar.Bool, span)
            let frac_z = try builder.pop_value(span)
            let frac_z_slot = frac_z.slot
            let base_vals = builder.values.len()
            let done = builder.continuation(present(res_ty), span)
            builder.values.push(Value(frac_z_slot, DataType.from_scalar(Scalar.Bool), none))
            let ez_b = builder.continuation(none, span)
            let go_ez = builder.edge(ez_b)
            builder.values.truncate(base_vals)
            builder.values.push(exp_max)
            builder.values.push(Value(frac_z_slot, DataType.from_scalar(Scalar.Bool), none))
            let enz_b = builder.continuation(none, span)
            let go_enz = builder.edge(enz_b)
            builder.values.truncate(base_vals)
            builder.close(Terminator.Branch(exp_z.slot, take go_ez, take go_enz))
            builder.enter(ez_b)
            let fz0 = try builder.pop_value(span)
            let z_blk = builder.continuation(none, span)
            let sub_blk = builder.continuation(none, span)
            let gz = builder.edge(z_blk)
            let gsub = builder.edge(sub_blk)
            builder.close(Terminator.Branch(fz0.slot, take gz, take gsub))
            builder.enter(z_blk)
            builder.emit_value(Operation.EnumVariant(cat_id, zero_b), res_ty, span)
            let jz = builder.edge(done)
            builder.close(Terminator.Jump(take jz))
            builder.enter(sub_blk)
            builder.emit_value(Operation.EnumVariant(cat_id, sub_b), res_ty, span)
            let js = builder.edge(done)
            builder.close(Terminator.Jump(take js))
            builder.enter(enz_b)
            let fz1 = try builder.pop_value(span)
            let emx = try builder.pop_value(span)
            builder.values.push(fz1)
            let sp_blk = builder.continuation(none, span)
            let go_sp = builder.edge(sp_blk)
            builder.values.truncate(base_vals)
            let nm_blk = builder.continuation(none, span)
            let go_nm = builder.edge(nm_blk)
            builder.close(Terminator.Branch(emx.slot, take go_sp, take go_nm))
            builder.enter(nm_blk)
            builder.emit_value(Operation.EnumVariant(cat_id, norm_b), res_ty, span)
            let jn = builder.edge(done)
            builder.close(Terminator.Jump(take jn))
            builder.enter(sp_blk)
            let fz2 = try builder.pop_value(span)
            let inf_blk = builder.continuation(none, span)
            let nan_blk = builder.continuation(none, span)
            let gi = builder.edge(inf_blk)
            let gn = builder.edge(nan_blk)
            builder.close(Terminator.Branch(fz2.slot, take gi, take gn))
            builder.enter(inf_blk)
            builder.emit_value(Operation.EnumVariant(cat_id, inf_b), res_ty, span)
            let ji = builder.edge(done)
            builder.close(Terminator.Jump(take ji))
            builder.enter(nan_blk)
            builder.emit_value(Operation.EnumVariant(cat_id, nan_b), res_ty, span)
            let jna = builder.edge(done)
            builder.close(Terminator.Jump(take jna))
            builder.enter(done)
            return
        }
        if flags == 54u8 {
            let present(rb) = vb else { throw LoweringError.Inconsistent(span) }
            let present(ord_id) = builder.types.enumeration_of(res_ty) else { throw LoweringError.Inconsistent(span) }
            let ord_enum = read checked[ord_id.module_index].enumerations[ord_id.index]
            let present(less_i) = ord_enum.variant_indices.get(b"Less".to_vec()) else { throw LoweringError.Inconsistent(span) }
            let present(eq_i) = ord_enum.variant_indices.get(b"Equal".to_vec()) else { throw LoweringError.Inconsistent(span) }
            let present(gt_i) = ord_enum.variant_indices.get(b"Greater".to_vec()) else { throw LoweringError.Inconsistent(span) }
            let less_b = ord_enum.variants[*less_i].discriminant_bits
            let eq_b = ord_enum.variants[*eq_i].discriminant_bits
            let gt_b = ord_enum.variants[*gt_i].discriminant_bits
            let f_sc = try va.scalar(span)
            let is_f32 = f_sc.is(Scalar.F32)
            let u_sc = if is_f32 { Scalar.U32 } else { Scalar.U64 }
            let i_sc = if is_f32 { Scalar.I32 } else { Scalar.I64 }
            let sh_top: u128 = if is_f32 { 31u128 } else { 63u128 }
            builder.emit(Operation.Ext(ExtOp.make(22u8, DataType.from_scalar(u_sc), va.slot)), u_sc, span)
            let au = try builder.pop_value(span)
            builder.emit(Operation.Cast(u_sc, i_sc, au.slot), i_sc, span)
            let ai = try builder.pop_value(span)
            builder.emit(Operation.Integer(Scalar.U32, sh_top), Scalar.U32, span)
            let sht = try builder.pop_value(span)
            builder.emit(Operation.Integer(Scalar.U32, 1u128), Scalar.U32, span)
            let sh1 = try builder.pop_value(span)
            builder.emit(Operation.Shift(Shift.Right, i_sc, Scalar.U32, ai.slot, sht.slot), i_sc, span)
            let am0 = try builder.pop_value(span)
            builder.emit(Operation.Cast(i_sc, u_sc, am0.slot), u_sc, span)
            let am1 = try builder.pop_value(span)
            builder.emit(Operation.Shift(Shift.Right, u_sc, Scalar.U32, am1.slot, sh1.slot), u_sc, span)
            let am2 = try builder.pop_value(span)
            builder.emit(Operation.Cast(u_sc, i_sc, am2.slot), i_sc, span)
            let am3 = try builder.pop_value(span)
            builder.emit(Operation.Bitwise(nylon_ir.Bitwise.Xor, i_sc, ai.slot, am3.slot), i_sc, span)
            let ka = try builder.pop_value(span)
            builder.emit(Operation.Ext(ExtOp.make(22u8, DataType.from_scalar(u_sc), rb.slot)), u_sc, span)
            let bu = try builder.pop_value(span)
            builder.emit(Operation.Cast(u_sc, i_sc, bu.slot), i_sc, span)
            let bi = try builder.pop_value(span)
            builder.emit(Operation.Shift(Shift.Right, i_sc, Scalar.U32, bi.slot, sht.slot), i_sc, span)
            let bm0 = try builder.pop_value(span)
            builder.emit(Operation.Cast(i_sc, u_sc, bm0.slot), u_sc, span)
            let bm1 = try builder.pop_value(span)
            builder.emit(Operation.Shift(Shift.Right, u_sc, Scalar.U32, bm1.slot, sh1.slot), u_sc, span)
            let bm2 = try builder.pop_value(span)
            builder.emit(Operation.Cast(u_sc, i_sc, bm2.slot), i_sc, span)
            let bm3 = try builder.pop_value(span)
            builder.emit(Operation.Bitwise(nylon_ir.Bitwise.Xor, i_sc, bi.slot, bm3.slot), i_sc, span)
            let kb = try builder.pop_value(span)
            builder.emit(Operation.Compare(Comparison.Less, i_sc, ka.slot, kb.slot), Scalar.Bool, span)
            let is_lt = try builder.pop_value(span)
            builder.emit(Operation.Compare(Comparison.Equal, i_sc, ka.slot, kb.slot), Scalar.Bool, span)
            let is_eq = try builder.pop_value(span)
            let base_vals = builder.values.len()
            let done = builder.continuation(present(res_ty), span)
            let lt_blk = builder.continuation(none, span)
            let go_lt = builder.edge(lt_blk)
            builder.values.push(is_eq)
            let ge_blk = builder.continuation(none, span)
            let go_ge = builder.edge(ge_blk)
            builder.values.truncate(base_vals)
            builder.close(Terminator.Branch(is_lt.slot, take go_lt, take go_ge))
            builder.enter(lt_blk)
            builder.emit_value(Operation.EnumVariant(ord_id, less_b), res_ty, span)
            let jl = builder.edge(done)
            builder.close(Terminator.Jump(take jl))
            builder.enter(ge_blk)
            let eq_v = try builder.pop_value(span)
            let eq_blk = builder.continuation(none, span)
            let gt_blk = builder.continuation(none, span)
            let geq = builder.edge(eq_blk)
            let ggt = builder.edge(gt_blk)
            builder.close(Terminator.Branch(eq_v.slot, take geq, take ggt))
            builder.enter(eq_blk)
            builder.emit_value(Operation.EnumVariant(ord_id, eq_b), res_ty, span)
            let jeq = builder.edge(done)
            builder.close(Terminator.Jump(take jeq))
            builder.enter(gt_blk)
            builder.emit_value(Operation.EnumVariant(ord_id, gt_b), res_ty, span)
            let jgt = builder.edge(done)
            builder.close(Terminator.Jump(take jgt))
            builder.enter(done)
            return
        }
        if flags == 55u8 {
            let present(tuple_id) = builder.types.product_of(res_ty) else { throw LoweringError.Inconsistent(span) }
            let f_sc = try va.scalar(span)
            let f_ty = DataType.from_scalar(f_sc)
            builder.emit_value(Operation.Ext(ExtOp.make(44u8, f_ty, va.slot, 0usize, 0usize, 14u8)), f_ty, span)
            let sv = try builder.pop_value(span)
            builder.emit_value(Operation.Ext(ExtOp.make(44u8, f_ty, va.slot, 0usize, 0usize, 15u8)), f_ty, span)
            let cv = try builder.pop_value(span)
            builder.emit_value(Operation.Construct(tuple_id, alloc.vec.from_array([sv.slot, cv.slot])), res_ty, span)
            return
        }
        if flags == 52u8 {
            let present(vmin) = vb else { throw LoweringError.Inconsistent(span) }
            let present(vmax) = vc else { throw LoweringError.Inconsistent(span) }
            let f_sc = try va.scalar(span)
            builder.emit(Operation.Compare(Comparison.LessEqual, f_sc, vmin.slot, vmax.slot), Scalar.Bool, span)
            let bounds_ok = try builder.pop_value(span)
            let base_vals = builder.values.len()
            let done = builder.continuation(present(res_ty), span)
            builder.values.push(va)
            builder.values.push(vmin)
            builder.values.push(vmax)
            let ok_b = builder.continuation(none, span)
            let go_ok = builder.edge(ok_b)
            builder.values.truncate(base_vals)
            let bad_b = builder.continuation(none, span)
            let go_bad = builder.edge(bad_b)
            builder.close(Terminator.Branch(bounds_ok.slot, take go_ok, take go_bad))
            builder.enter(bad_b)
            let static_text = builder.types.text_data(SliceBacking.Static)
            builder.emit_value(Operation.StaticView(b"clamp bounds require non-NaN min <= max".to_vec(), true), static_text, span)
            let msg = try builder.pop_value(span)
            builder.close(Terminator.Panic(msg.slot))
            builder.enter(ok_b)
            let cmax = try builder.pop_value(span)
            let cmin = try builder.pop_value(span)
            let cx = try builder.pop_value(span)
            builder.emit_value(Operation.Ext(ExtOp.make(44u8, res_ty, cx.slot, cmin.slot, cmax.slot, 52u8)), res_ty, span)
            let jok = builder.edge(done)
            builder.close(Terminator.Jump(take jok))
            builder.enter(done)
            return
        }
        let b_slot = if let present(v) = vb { v.slot } else { 0usize }
        let c_slot = if let present(v) = vc { v.slot } else { 0usize }
        builder.emit_value(Operation.Ext(ExtOp.make(44u8, res_ty, va.slot, b_slot, c_slot, flags)), res_ty, span)
        return
    }
    if k == 45u8 {
        let va = try builder.pop_value(span)
        let present(res_ty) = value_type(mut builder.types, fact) else { throw LoweringError.Inconsistent(span) }
        builder.emit_value(Operation.Ext(ExtOp.make(45u8, res_ty, va.slot, 0usize, 0usize, flags)), res_ty, span)
        return
    }
    if k == 51u8 {
        let present(res_ty) = value_type(mut builder.types, fact) else { throw LoweringError.Inconsistent(span) }
        let cursor = try builder.pop_value(span)
        let cursor_ptr = if cursor.root.is_present() {
            try builder.read_value(cursor, span, true)
        } else { cursor }
        builder.emit_value(Operation.Ext(ExtOp.make(51u8, res_ty, cursor_ptr.slot)), res_ty, span)
        if let present(root) = cursor.root, !is_bound_root(builder, root) {
            builder.drop_value(cursor, span)
        }
        return
    }
    if k == 52u8 {
        let va_ty = {
            let candidate = value_type(mut builder.types, fact)
            if let present(ty) = candidate, builder.types.contains(ty.id()),
                builder.types.is_product(ty.id()),
                let nylon_types.store.records.AggregateKind.VarArgs = builder.types.product(ty.id()).kind {
                ty
            } else {
                DataType.Store(builder.types.structural(nylon_types.store.records.AggregateKind.VarArgs, List<TypeId>()))
            }
        }
        let src = try builder.pop_value(span)
        let src_ptr = if src.root.is_present() {
            try builder.read_value(src, span, false)
        } else { src }
        let dst_root = builder.new_root(va_ty)
        let present(dst_root_idx) = dst_root.root else { throw LoweringError.Inconsistent(span) }
        let init_val = if src_ptr.value_type.is(va_ty) {
            src_ptr
        } else {
            builder.emit_value(Operation.Ext(ExtOp.make(5u8, va_ty, src_ptr.slot)), va_ty, span)
            try builder.pop_value(span)
        }
        builder.blocks[builder.current].instructions.push(Instruction(Operation.InitOwned(dst_root_idx, init_val.slot), span))
        builder.emit_value(Operation.BorrowOwned(dst_root_idx, true), va_ty, span)
        let dst_ptr = try builder.pop_value(span)
        builder.emit(Operation.Ext(ExtOp.make(52u8, DataType.from_scalar(Scalar.Unit), dst_ptr.slot, src_ptr.slot)), Scalar.Unit, span)
        let _ = try builder.pop_value(span)
        if let present(root) = src.root, !is_bound_root(builder, root) {
            builder.drop_value(src, span)
        }
        builder.values.push(dst_root)
        return
    }
    if k == 53u8 {
        let cursor = try builder.pop_value(span)
        if cursor.root.is_present() {
            builder.drop_value(cursor, span)
            builder.emit(Operation.Unit, Scalar.Unit, span)
        } else {
            builder.emit(Operation.Ext(ExtOp.make(53u8, DataType.from_scalar(Scalar.Unit), cursor.slot)), Scalar.Unit, span)
        }
        return
    }
    if k == 54u8 {
        let operand = try builder.pop_value(span)
        if flags == 0u8 {
            builder.emit(Operation.Ext(ExtOp.make(54u8, DataType.from_scalar(Scalar.Unit), operand.slot)), Scalar.Unit, span)
        } else {
            builder.values.push(operand)
        }
        return
    }
    if k == 55u8 {
        var target_a = a
        while parsed.nodes[target_a.index as usize].kind.is(NodeKind.Group) {
            target_a = child(parsed, parsed.nodes[target_a.index as usize], 0usize)
        }
        let ak = parsed.nodes[target_a.index as usize].kind
        let a_is_place = ak.is(NodeKind.Name) || ak.is(NodeKind.Field) || ak.is(NodeKind.Index) || ak.is(NodeKind.Unary)
        if flags == 0u8 {
            let order = try builder.pop_value(span)
            let addr = if a_is_place {
                try storage_place(mut builder, source, parsed, checked, expressions, signature, a, false)
            } else {
                try builder.pop_value(span)
            }
            let present(sc) = fact.scalar else { throw LoweringError.Inconsistent(span) }
            builder.emit(Operation.AtomicLoad(addr.slot, order.slot), sc, span)
            return
        }
        // `fetch_not(order)` on a boolean atomic is `fetch_xor(true, order)`.
        if flags == 16u8 {
            let order = try builder.pop_value(span)
            builder.emit(Operation.Boolean(true), Scalar.Bool, span)
            let val = try builder.pop_value(span)
            let addr = if a_is_place {
                try storage_place(mut builder, source, parsed, checked, expressions, signature, a, false)
            } else {
                try builder.pop_value(span)
            }
            builder.emit(Operation.Ext(ExtOp.make(55u8, DataType.from_scalar(Scalar.Bool), addr.slot, val.slot, order.slot, 12u8)), Scalar.Bool, span)
            return
        }
        // `as_ptr()`: the atomic's storage address as a raw pointer to its value.
        if flags == 17u8 {
            let addr = if a_is_place {
                try storage_place(mut builder, source, parsed, checked, expressions, signature, a, false)
            } else {
                try builder.pop_value(span)
            }
            let present(res_ty) = value_type(mut builder.types, fact) else { throw LoweringError.Inconsistent(span) }
            builder.emit_value(Operation.Ext(ExtOp.make(0u8, res_ty, addr.slot)), res_ty, span)
            return
        }
        if (flags >= 1u8 && flags <= 4u8) || flags >= 10u8 {
            let order = try builder.pop_value(span)
            let val = try builder.pop_value(span)
            let addr = if a_is_place {
                try storage_place(mut builder, source, parsed, checked, expressions, signature, a, false)
            } else {
                try builder.pop_value(span)
            }
            let sc = try val.scalar(span)
            let res_sc = if flags == 1u8 { Scalar.Unit } else { sc }
            builder.emit(Operation.Ext(ExtOp.make(55u8, DataType.from_scalar(sc), addr.slot, val.slot, order.slot, flags)), res_sc, span)
            return
        }
        if flags == 5u8 {
            let failure_order = try builder.pop_value(span)
            let success_order = try builder.pop_value(span)
            let desired = try builder.pop_value(span)
            let expected = try builder.pop_value(span)
            let addr = if a_is_place {
                try storage_place(mut builder, source, parsed, checked, expressions, signature, a, false)
            } else {
                try builder.pop_value(span)
            }
            let present(outcome) = fact.outcome else { throw LoweringError.Inconsistent(span) }
            let out_ty = builder.types.outcome_data(outcome)
            builder.emit_value(Operation.AtomicCompareExchange(addr.slot, expected.slot, desired.slot, success_order.slot, failure_order.slot),
                out_ty, span)
            return
        }
    }
    throw LoweringError.Inconsistent(span)
}

fn is_bound_root<region r>(read builder: Builder<region r>, root: usize): bool {
    for binding in builder.locals.as_slice() {
        if let present(other) = binding.value.root, other == root { return true }
    }
    false
}

fn lower_bytes_cmp<region r>(mut builder: Builder<region r>, lhs_b: Value, rhs_b: Value, ord_id: EnumId,
    less_bits: u128, eq_bits: u128, gt_bits: u128, span: Span): Unit throws LoweringError {
    let ord_ty = builder.types.enumeration_data(ord_id)
    builder.emit(Operation.SliceLength(lhs_b.slot), Scalar.Usize, span)
    let llen = try builder.pop_value(span)
    builder.emit(Operation.SliceLength(rhs_b.slot), Scalar.Usize, span)
    let rlen = try builder.pop_value(span)
    let base_v = builder.values.len()
    let done = builder.continuation(present(ord_ty), span)
    builder.values.push(lhs_b)
    builder.values.push(rhs_b)
    builder.values.push(llen)
    builder.values.push(rlen)
    builder.emit(Operation.Integer(Scalar.Usize, 0u128), Scalar.Usize, span)
    let hdr = builder.continuation(none, span)
    let go_hdr = builder.edge(hdr)
    builder.close(Terminator.Jump(take go_hdr))
    builder.enter(hdr)
    let c_l = builder.values[base_v]
    let c_r = builder.values[base_v + 1usize]
    let c_ll = builder.values[base_v + 2usize]
    let c_rl = builder.values[base_v + 3usize]
    let c_i = builder.values[base_v + 4usize]
    builder.emit(Operation.Compare(Comparison.Less, Scalar.Usize, c_i.slot, c_ll.slot), Scalar.Bool, span)
    let i_lt_l = try builder.pop_value(span)
    builder.emit(Operation.Compare(Comparison.Less, Scalar.Usize, c_i.slot, c_rl.slot), Scalar.Bool, span)
    let i_lt_r = try builder.pop_value(span)
    builder.emit(Operation.Bitwise(Bitwise.And, Scalar.Bool, i_lt_l.slot, i_lt_r.slot), Scalar.Bool, span)
    let both_in = try builder.pop_value(span)
    let step_blk = builder.continuation(none, span)
    let fin_blk = builder.continuation(none, span)
    let go_step = builder.edge(step_blk)
    let go_fin = builder.edge(fin_blk)
    builder.close(Terminator.Branch(both_in.slot, take go_step, take go_fin))
    builder.enter(step_blk)
    let s_l = builder.values[base_v]
    let s_r = builder.values[base_v + 1usize]
    let s_ll = builder.values[base_v + 2usize]
    let s_rl = builder.values[base_v + 3usize]
    let s_i = builder.values[base_v + 4usize]
    builder.emit_value(Operation.SliceIndex(s_l.slot, s_i.slot, Scalar.Usize, DataType.from_scalar(Scalar.U8), false), DataType.from_scalar(Scalar.U8), span)
    let lb = try builder.pop_value(span)
    builder.emit_value(Operation.SliceIndex(s_r.slot, s_i.slot, Scalar.Usize, DataType.from_scalar(Scalar.U8), false), DataType.from_scalar(Scalar.U8), span)
    let rb = try builder.pop_value(span)
    builder.emit(Operation.Compare(Comparison.Less, Scalar.U8, lb.slot, rb.slot), Scalar.Bool, span)
    let b_lt = try builder.pop_value(span)
    builder.emit(Operation.Compare(Comparison.Greater, Scalar.U8, lb.slot, rb.slot), Scalar.Bool, span)
    let b_gt = try builder.pop_value(span)
    builder.values.truncate(base_v)
    let lt_hit = builder.continuation(none, span)
    let e_lt1 = builder.edge(lt_hit)
    builder.values.push(s_l)
    builder.values.push(s_r)
    builder.values.push(s_ll)
    builder.values.push(s_rl)
    builder.values.push(s_i)
    builder.values.push(b_gt)
    let not_lt2 = builder.continuation(none, span)
    let e_nlt = builder.edge(not_lt2)
    builder.close(Terminator.Branch(b_lt.slot, take e_lt1, take e_nlt))
    builder.enter(lt_hit)
    builder.emit_value(Operation.EnumVariant(ord_id, less_bits), ord_ty, span)
    let d1 = builder.edge(done)
    builder.close(Terminator.Jump(take d1))
    builder.enter(not_lt2)
    let nl_gt = try builder.pop_value(span)
    let nl_l = builder.values[base_v]
    let nl_r = builder.values[base_v + 1usize]
    let nl_ll = builder.values[base_v + 2usize]
    let nl_rl = builder.values[base_v + 3usize]
    let nl_i = builder.values[base_v + 4usize]
    builder.values.truncate(base_v)
    let gt_hit = builder.continuation(none, span)
    let e_gt1 = builder.edge(gt_hit)
    builder.values.push(nl_l)
    builder.values.push(nl_r)
    builder.values.push(nl_ll)
    builder.values.push(nl_rl)
    builder.values.push(nl_i)
    let adv_blk = builder.continuation(none, span)
    let e_adv = builder.edge(adv_blk)
    builder.close(Terminator.Branch(nl_gt.slot, take e_gt1, take e_adv))
    builder.enter(gt_hit)
    builder.emit_value(Operation.EnumVariant(ord_id, gt_bits), ord_ty, span)
    let d2 = builder.edge(done)
    builder.close(Terminator.Jump(take d2))
    builder.enter(adv_blk)
    let a_i = builder.values[base_v + 4usize]
    builder.emit(Operation.Integer(Scalar.Usize, 1u128), Scalar.Usize, span)
    let one_i = try builder.pop_value(span)
    builder.emit(Operation.Arithmetic(Arithmetic.Add, Scalar.Usize, a_i.slot, one_i.slot), Scalar.Usize, span)
    builder.values[base_v + 4usize] = try builder.pop_value(span)
    let back_hdr = builder.edge(hdr)
    builder.close(Terminator.Jump(take back_hdr))
    builder.enter(fin_blk)
    let fin_ll = builder.values[base_v + 2usize]
    let fin_rl = builder.values[base_v + 3usize]
    builder.values.truncate(base_v)
    builder.emit(Operation.Compare(Comparison.Less, Scalar.Usize, fin_ll.slot, fin_rl.slot), Scalar.Bool, span)
    let llt = try builder.pop_value(span)
    builder.emit(Operation.Compare(Comparison.Greater, Scalar.Usize, fin_ll.slot, fin_rl.slot), Scalar.Bool, span)
    let lgt = try builder.pop_value(span)
    let llt_y = builder.continuation(none, span)
    let gly = builder.edge(llt_y)
    builder.values.push(lgt)
    let llt_n = builder.continuation(none, span)
    let gln = builder.edge(llt_n)
    let _ = try builder.pop_value(span)
    builder.close(Terminator.Branch(llt.slot, take gly, take gln))
    builder.enter(llt_y)
    builder.emit_value(Operation.EnumVariant(ord_id, less_bits), ord_ty, span)
    let d3 = builder.edge(done)
    builder.close(Terminator.Jump(take d3))
    builder.enter(llt_n)
    let lgt_in = try builder.pop_value(span)
    let lgt_y = builder.continuation(none, span)
    let lgt_n = builder.continuation(none, span)
    let ggy = builder.edge(lgt_y)
    let ggn = builder.edge(lgt_n)
    builder.close(Terminator.Branch(lgt_in.slot, take ggy, take ggn))
    builder.enter(lgt_y)
    builder.emit_value(Operation.EnumVariant(ord_id, gt_bits), ord_ty, span)
    let d4 = builder.edge(done)
    builder.close(Terminator.Jump(take d4))
    builder.enter(lgt_n)
    builder.emit_value(Operation.EnumVariant(ord_id, eq_bits), ord_ty, span)
    let d5 = builder.edge(done)
    builder.close(Terminator.Jump(take d5))
    builder.enter(done)
}

// The view of a scalar array's elements, or none for any other value.
fn array_as_slice<region r>(mut builder: Builder<region r>, value: Value, span: Span): Value? throws LoweringError {
    var array: ScalarArray? = builder.types.array_of(value.value_type)
    var is_place = false
    if let present((found, _)) = builder.types.array_place(value.value_type) {
        array = present(found)
        is_place = true
    }
    let present(found) = array else { return none }
    let address = if is_place { value } else {
        try builder.address(value, span)
        try builder.pop_value(span)
    }
    let pointer_ty = builder.types.thin_pointer(nylon_types.ThinPointer(PointerAccess.Read, Pointee.Scalar(found.element)))
    let element = if found.element.is(Scalar.U8) { SliceElement.Byte } else { SliceElement.Scalar(found.element) }
    let slice_ty = builder.types.backing_view(SliceBacking.Anonymous, element)
    builder.emit_value(Operation.Ext(ExtOp.make(3u8, pointer_ty, address.slot)), pointer_ty, span)
    let pointer = try builder.pop_value(span)
    builder.emit(Operation.Integer(Scalar.Usize, found.count as u128), Scalar.Usize, span)
    let length = try builder.pop_value(span)
    builder.emit_value(Operation.Ext(ExtOp.make(8u8, slice_ty, pointer.slot, length.slot)), slice_ty, span)
    present(try builder.pop_value(span))
}

// Lexicographic order: the first unequal element decides, otherwise the lengths do.
fn lower_sequence_cmp<region r>(mut builder: Builder<region r>, read checked: List<CheckedModule>, left: Value, right: Value,
    ord_id: EnumId, less_bits: u128, eq_bits: u128, gt_bits: u128, span: Span): Unit throws LoweringError {
    let present(element_ty) = builder.types.slice_element_of(left.value_type) else { throw LoweringError.Inconsistent(span) }
    let ord_ty = builder.types.enumeration_data(ord_id)
    builder.emit(Operation.SliceLength(left.slot), Scalar.Usize, span)
    let left_length = try builder.pop_value(span)
    builder.emit(Operation.SliceLength(right.slot), Scalar.Usize, span)
    let right_length = try builder.pop_value(span)
    builder.emit(Operation.Integer(Scalar.Usize, 0u128), Scalar.Usize, span)
    let zero = try builder.pop_value(span)
    let done = builder.continuation(present(ord_ty), span)
    let base = builder.values.len()
    builder.values.push(zero)
    builder.values.push(left_length)
    builder.values.push(right_length)
    builder.values.push(left)
    builder.values.push(right)
    let header = builder.continuation(none, span)
    let enter_loop = builder.edge(header)
    builder.close(Terminator.Jump(take enter_loop))
    builder.enter(header)
    let index = builder.values[base]
    let in_left = builder.values[base + 1usize]
    builder.emit(Operation.Compare(Comparison.Less, Scalar.Usize, index.slot, in_left.slot), Scalar.Bool, span)
    let below_left = try builder.pop_value(span)
    let index_again = builder.values[base]
    let in_right = builder.values[base + 2usize]
    builder.emit(Operation.Compare(Comparison.Less, Scalar.Usize, index_again.slot, in_right.slot), Scalar.Bool, span)
    let below_right = try builder.pop_value(span)
    builder.emit(Operation.Bitwise(Bitwise.And, Scalar.Bool, below_left.slot, below_right.slot), Scalar.Bool, span)
    let in_both = try builder.pop_value(span)
    let step = builder.continuation(none, span)
    let go_step = builder.edge(step)
    let tail_left = builder.values[base + 1usize]
    let tail_right = builder.values[base + 2usize]
    builder.values.truncate(base)
    builder.values.push(tail_left)
    builder.values.push(tail_right)
    let tail = builder.continuation(none, span)
    let go_tail = builder.edge(tail)
    builder.values.truncate(base)
    builder.close(Terminator.Branch(in_both.slot, take go_step, take go_tail))
    builder.enter(step)
    let at_index = builder.values[base]
    let from_left = builder.values[base + 3usize]
    let from_right = builder.values[base + 4usize]
    let (first, second) = if let present(product) = builder.types.product_of(element_ty) {
        let place_ty = builder.types.place(Pointee.Product(product), PointerAccess.Read)
        builder.emit_value(Operation.Ext(ExtOp(21u8, 0u8, 1u8, Scalar.Unit, product.module_index, product.index, from_left.slot, at_index.slot, 0usize)), place_ty, span)
        let found = try builder.pop_value(span)
        builder.emit_value(Operation.Ext(ExtOp(21u8, 0u8, 1u8, Scalar.Unit, product.module_index, product.index, from_right.slot, at_index.slot, 0usize)), place_ty, span)
        (found, try builder.pop_value(span))
    } else {
        let read_ty = if owns_value(checked, builder.types, element_ty) { builder.types.borrowed_field(element_ty) } else { element_ty }
        builder.emit_value(Operation.SliceIndex(from_left.slot, at_index.slot, Scalar.Usize, read_ty, false), read_ty, span)
        let found = try builder.pop_value(span)
        builder.emit_value(Operation.SliceIndex(from_right.slot, at_index.slot, Scalar.Usize, read_ty, false), read_ty, span)
        (found, try builder.pop_value(span))
    }
    try lower_value_cmp(mut builder, checked, first, second, ord_id, less_bits, eq_bits, gt_bits, span)
    let order = try builder.pop_value(span)
    // The nested comparison may have opened blocks, so the loop state is read again.
    let current = builder.values[base]
    builder.emit(Operation.Integer(Scalar.Usize, 1u128), Scalar.Usize, span)
    let one = try builder.pop_value(span)
    builder.emit(Operation.Arithmetic(Arithmetic.Add, Scalar.Usize, current.slot, one.slot), Scalar.Usize, span)
    let next = try builder.pop_value(span)
    builder.emit(Operation.EnumTest(ord_id, eq_bits, order.slot), Scalar.Bool, span)
    let same = try builder.pop_value(span)
    let keep_left = builder.values[base + 1usize]
    let keep_right = builder.values[base + 2usize]
    let keep_first = builder.values[base + 3usize]
    let keep_second = builder.values[base + 4usize]
    builder.values.truncate(base)
    builder.values.push(next)
    builder.values.push(keep_left)
    builder.values.push(keep_right)
    builder.values.push(keep_first)
    builder.values.push(keep_second)
    let again = builder.edge(header)
    builder.values.truncate(base)
    builder.values.push(order)
    let decided = builder.edge(done)
    builder.values.truncate(base)
    builder.close(Terminator.Branch(same.slot, take again, take decided))
    builder.enter(tail)
    let length_left = builder.values[base]
    let length_right = builder.values[base + 1usize]
    builder.values.truncate(base)
    try lower_value_cmp(mut builder, checked, length_left, length_right, ord_id, less_bits, eq_bits, gt_bits, span)
    let by_length = builder.edge(done)
    builder.close(Terminator.Jump(take by_length))
    builder.enter(done)
}

// `none` orders before every present value; two present values order by their payloads.
fn lower_optional_cmp<region r>(mut builder: Builder<region r>, read checked: List<CheckedModule>, left_in: Value, right_in: Value,
    ord_id: EnumId, less_bits: u128, eq_bits: u128, gt_bits: u128, span: Span): Unit throws LoweringError {
    var left = left_in
    var right = right_in
    if left.root.is_present(), let present(payload) = builder.types.optional_payload_of(left.value_type),
        let CopyPayload.Product(_) = payload {
        try builder.borrow_owned_optional(left, span)
        left = try builder.pop_value(span)
    }
    if right.root.is_present(), let present(payload) = builder.types.optional_payload_of(right.value_type),
        let CopyPayload.Product(_) = payload {
        try builder.borrow_owned_optional(right, span)
        right = try builder.pop_value(span)
    }
    let present(left_payload) = builder.types.optional_payload_of(left.value_type) else { throw LoweringError.Inconsistent(span) }
    let present(right_payload) = builder.types.optional_payload_of(right.value_type) else { throw LoweringError.Inconsistent(span) }
    let ord_ty = builder.types.enumeration_data(ord_id)
    let done = builder.continuation(present(ord_ty), span)
    let base = builder.values.len()
    builder.values.push(right)
    let left_some = builder.continuation(present(builder.types.copy_value_type(left_payload)), span)
    let left_none = builder.continuation(none, span)
    let to_some = builder.edge(left_some)
    let to_none = builder.edge(left_none)
    builder.values.truncate(base)
    builder.close(Terminator.SwitchOptional(left_payload, left.slot, take to_some, take to_none))
    builder.enter(left_none)
    let other = builder.values[base]
    builder.values.truncate(base)
    let none_some = builder.continuation(present(builder.types.copy_value_type(right_payload)), span)
    let none_none = builder.continuation(none, span)
    let to_none_some = builder.edge(none_some)
    let to_none_none = builder.edge(none_none)
    builder.close(Terminator.SwitchOptional(right_payload, other.slot, take to_none_some, take to_none_none))
    builder.enter(none_some)
    let _ = try builder.pop_value(span)
    builder.emit_value(Operation.EnumVariant(ord_id, less_bits), ord_ty, span)
    let first = builder.edge(done)
    builder.close(Terminator.Jump(take first))
    builder.enter(none_none)
    builder.emit_value(Operation.EnumVariant(ord_id, eq_bits), ord_ty, span)
    let second = builder.edge(done)
    builder.close(Terminator.Jump(take second))
    builder.enter(left_some)
    let left_value = try builder.pop_value(span)
    let pending = builder.values[base]
    builder.values.truncate(base)
    let some_none = builder.continuation(none, span)
    builder.values.push(left_value)
    let some_some = builder.continuation(present(builder.types.copy_value_type(right_payload)), span)
    let to_some_some = builder.edge(some_some)
    builder.values.truncate(base)
    let to_some_none = builder.edge(some_none)
    builder.close(Terminator.SwitchOptional(right_payload, pending.slot, take to_some_some, take to_some_none))
    builder.enter(some_none)
    builder.emit_value(Operation.EnumVariant(ord_id, gt_bits), ord_ty, span)
    let third = builder.edge(done)
    builder.close(Terminator.Jump(take third))
    builder.enter(some_some)
    let right_value = try builder.pop_value(span)
    let held = builder.values[base]
    builder.values.truncate(base)
    try lower_value_cmp(mut builder, checked, held, right_value, ord_id, less_bits, eq_bits, gt_bits, span)
    let fourth = builder.edge(done)
    builder.close(Terminator.Jump(take fourth))
    builder.enter(done)
}

// The element view of a `List<T>`, or none for any other value.
fn list_as_slice<region r>(mut builder: Builder<region r>, read checked: List<CheckedModule>, value: Value,
    span: Span): Value? throws LoweringError {
    let present(id) = builder.types.product_or_place(value.value_type) else { return none }
    let product = read checked[id.module_index].products[id.index]
    if product.name.as_slice() != b"List" || product.fields.len() != 4usize { return none }
    let present(field_pointer) = builder.types.field_pointer_of(product.fields[0usize].field_type) else { return none }
    let present(element) = SliceElement.from_pointee(field_pointer.pointee) else { return none }
    var place = if value.root.is_present() { try builder.read_value(value, span, false) } else { value }
    if builder.types.stored_type(place.value_type).is_none() {
        try builder.address(place, span)
        place = try builder.pop_value(span)
    }
    let pointer_ty = try field_data_type(mut builder.types, product.fields[0usize].field_type, span)
    let slice_ty = builder.types.backing_view(SliceBacking.Anonymous, element)
    builder.emit_value(Operation.LoadField(id, 0usize, place.slot), pointer_ty, span)
    let pointer = try builder.pop_value(span)
    builder.emit(Operation.LoadField(id, 1usize, place.slot), Scalar.Usize, span)
    let length = try builder.pop_value(span)
    builder.emit_value(Operation.Ext(ExtOp.make(8u8, slice_ty, pointer.slot, length.slot)), slice_ty, span)
    present(try builder.pop_value(span))
}

fn sequence_view<region r>(mut builder: Builder<region r>, read checked: List<CheckedModule>, value: Value,
    span: Span): Value? throws LoweringError {
    if builder.types.slice_element_of(value.value_type).is_present() { return present(value) }
    if let present(view) = try array_as_slice(mut builder, value, span) { return present(view) }
    try list_as_slice(mut builder, checked, value, span)
}

// Equality between two different sequence shapes, such as a list and an array, compares their elements.
// Returns false when the operands are not such a pair.
pub parent fn lower_mixed_sequence_eq<region r>(mut builder: Builder<region r>, read checked: List<CheckedModule>,
    left: Value, right: Value, want_eq: bool, span: Span): bool throws LoweringError {
    let left_list = if let present(id) = builder.types.product_or_place(left.value_type) {
        checked[id.module_index].products[id.index].name.as_slice() == b"List"
    } else { false }
    let right_list = if let present(id) = builder.types.product_or_place(right.value_type) {
        checked[id.module_index].products[id.index].name.as_slice() == b"List"
    } else { false }
    let left_sequence = left_list || builder.types.slice_element_of(left.value_type).is_present() ||
        builder.types.array_of(left.value_type).is_present() || builder.types.array_place(left.value_type).is_present()
    let right_sequence = right_list || builder.types.slice_element_of(right.value_type).is_present() ||
        builder.types.array_of(right.value_type).is_present() || builder.types.array_place(right.value_type).is_present()
    // Two lists, two arrays and two slices already compare in `lower_value_eq`.
    if !left_sequence || !right_sequence || left_list == right_list { return false }
    let present(first) = try sequence_view(mut builder, checked, left, span) else { return false }
    builder.values.push(first)
    let present(second) = try sequence_view(mut builder, checked, right, span) else { throw LoweringError.Inconsistent(span) }
    let held = try builder.pop_value(span)
    try lower_value_eq(mut builder, checked, held, second, want_eq, span)
    true
}

// `<`, `<=`, `>` and `>=` on arrays, slices and optionals, through the structural `Ordering`.
pub parent fn lower_structural_order<region r>(mut builder: Builder<region r>, read checked: List<CheckedModule>,
    read op: [u8], left: Value, right: Value, span: Span): Unit throws LoweringError {
    var found: EnumId? = none
    var less_bits = 0u128
    var eq_bits = 0u128
    var gt_bits = 0u128
    for module_index in 0usize..checked.len() {
        for index in 0usize..checked[module_index].enumerations.len() {
            let candidate = read checked[module_index].enumerations[index]
            if candidate.name.as_slice() != b"Ordering" || candidate.has_payloads || candidate.variants.len() != 3usize { continue }
            if let present(less) = candidate.variant_indices.get(b"Less".to_vec()),
                let present(equal) = candidate.variant_indices.get(b"Equal".to_vec()),
                let present(greater) = candidate.variant_indices.get(b"Greater".to_vec()) {
                found = present(EnumId(module_index, index))
                less_bits = candidate.variants[*less].discriminant_bits
                eq_bits = candidate.variants[*equal].discriminant_bits
                gt_bits = candidate.variants[*greater].discriminant_bits
            }
        }
        if found.is_present() { break }
    }
    let present(ord_id) = found else { throw LoweringError.Unsupported(span) }
    try lower_value_cmp(mut builder, checked, left, right, ord_id, less_bits, eq_bits, gt_bits, span)
    let order = try builder.pop_value(span)
    // `<` and `>` test for their variant; `<=` and `>=` exclude the opposite one.
    let wanted = if read op == b"<" || read op == b">=" { less_bits } else { gt_bits }
    builder.emit(Operation.EnumTest(ord_id, wanted, order.slot), Scalar.Bool, span)
    if read op == b"<=" || read op == b">=" {
        let test = try builder.pop_value(span)
        builder.emit(Operation.Boolean(false), Scalar.Bool, span)
        let no = try builder.pop_value(span)
        builder.emit(Operation.Compare(Comparison.Equal, Scalar.Bool, test.slot, no.slot), Scalar.Bool, span)
    }
}

fn lower_value_cmp<region r>(mut builder: Builder<region r>, read checked: List<CheckedModule>, left: Value, right: Value,
    ord_id: EnumId, less_bits: u128, eq_bits: u128, gt_bits: u128, span: Span): Unit throws LoweringError {
    let ord_ty = builder.types.enumeration_data(ord_id)
    if let present(sc) = left.value_type.scalar() {
        if sc.is(Scalar.Unit) {
            builder.emit_value(Operation.EnumVariant(ord_id, eq_bits), ord_ty, span)
            return
        }
        let done = builder.continuation(present(ord_ty), span)
        builder.emit(Operation.Compare(Comparison.Less, sc, left.slot, right.slot), Scalar.Bool, span)
        let is_lt = try builder.pop_value(span)
        builder.emit(Operation.Compare(Comparison.Greater, sc, left.slot, right.slot), Scalar.Bool, span)
        let is_gt = try builder.pop_value(span)
        let lt_blk = builder.continuation(none, span)
        let go_lt = builder.edge(lt_blk)
        builder.values.push(is_gt)
        let ge_blk = builder.continuation(none, span)
        let go_ge = builder.edge(ge_blk)
        let _ = try builder.pop_value(span)
        builder.close(Terminator.Branch(is_lt.slot, take go_lt, take go_ge))
        builder.enter(lt_blk)
        builder.emit_value(Operation.EnumVariant(ord_id, less_bits), ord_ty, span)
        let e_lt = builder.edge(done)
        builder.close(Terminator.Jump(take e_lt))
        builder.enter(ge_blk)
        let is_gt_in = try builder.pop_value(span)
        let gt_blk = builder.continuation(none, span)
        let eq_blk = builder.continuation(none, span)
        let go_gt = builder.edge(gt_blk)
        let go_eq = builder.edge(eq_blk)
        builder.close(Terminator.Branch(is_gt_in.slot, take go_gt, take go_eq))
        builder.enter(gt_blk)
        builder.emit_value(Operation.EnumVariant(ord_id, gt_bits), ord_ty, span)
        let e_gt = builder.edge(done)
        builder.close(Terminator.Jump(take e_gt))
        builder.enter(eq_blk)
        builder.emit_value(Operation.EnumVariant(ord_id, eq_bits), ord_ty, span)
        let e_eq = builder.edge(done)
        builder.close(Terminator.Jump(take e_eq))
        builder.enter(done)
        return
    }
    if builder.types.is_text_data(left.value_type) || builder.types.is_byte_view_data(left.value_type) {
        let anon_bytes = builder.types.tracked_slice(SliceElement.Byte, SliceBacking.Anonymous)
        let lb = if builder.types.is_text_data(left.value_type) {
            builder.emit_value(Operation.TextBytes(left.slot), anon_bytes, span)
            try builder.pop_value(span)
        } else { left }
        let rb = if builder.types.is_text_data(right.value_type) {
            builder.emit_value(Operation.TextBytes(right.slot), anon_bytes, span)
            try builder.pop_value(span)
        } else { right }
        try lower_bytes_cmp(mut builder, lb, rb, ord_id, less_bits, eq_bits, gt_bits, span)
        return
    }
    if let present(bp) = builder.types.read_byte_product_of(left.value_type) {
        let anon_bytes = builder.types.tracked_slice(SliceElement.Byte, SliceBacking.Anonymous)
        builder.emit_value(Operation.ProjectByteTail(bp, left.slot), anon_bytes, span)
        let lb = try builder.pop_value(span)
        builder.emit_value(Operation.ProjectByteTail(bp, right.slot), anon_bytes, span)
        let rb = try builder.pop_value(span)
        try lower_bytes_cmp(mut builder, lb, rb, ord_id, less_bits, eq_bits, gt_bits, span)
        return
    }
    if builder.types.optional_payload_of(left.value_type).is_present() {
        try lower_optional_cmp(mut builder, checked, left, right, ord_id, less_bits, eq_bits, gt_bits, span)
        return
    }
    if let present(as_slice) = try array_as_slice(mut builder, left, span) {
        builder.values.push(as_slice)
        let present(other) = try array_as_slice(mut builder, right, span) else { throw LoweringError.Inconsistent(span) }
        let first = try builder.pop_value(span)
        try lower_value_cmp(mut builder, checked, first, other, ord_id, less_bits, eq_bits, gt_bits, span)
        return
    }
    if builder.types.slice_element_of(left.value_type).is_present() {
        try lower_sequence_cmp(mut builder, checked, left, right, ord_id, less_bits, eq_bits, gt_bits, span)
        return
    }
    if let present(prod) = builder.types.product_or_place(left.value_type) {
        var cur_l = if left.root.is_present() { try builder.read_value(left, span, false) } else { left }
        var cur_r = if right.root.is_present() { try builder.read_value(right, span, false) } else { right }
        let l_is_place = builder.types.stored_type(cur_l.value_type).is_present()
        let r_is_place = builder.types.stored_type(cur_r.value_type).is_present()
        if let present(chain) = take unwrap_byte_list_chain(checked, builder.types, prod) {
            var l_place = cur_l
            if builder.types.stored_type(l_place.value_type).is_none() {
                try builder.address(l_place, span)
                l_place = try builder.pop_value(span)
            }
            var r_place = cur_r
            if builder.types.stored_type(r_place.value_type).is_none() {
                try builder.address(r_place, span)
                r_place = try builder.pop_value(span)
            }
            for ci in 1usize..chain.len() {
                let outer = chain[ci - 1usize]
                let inner = chain[ci]
                builder.emit_value(Operation.ProjectStorage(outer, 0usize, l_place.slot), builder.types.place(Pointee.Product(inner), PointerAccess.Read), span)
                l_place = try builder.pop_value(span)
                builder.emit_value(Operation.ProjectStorage(outer, 0usize, r_place.slot), builder.types.place(Pointee.Product(inner), PointerAccess.Read), span)
                r_place = try builder.pop_value(span)
            }
            let list_p = chain[chain.len() - 1usize]
            let ptr_dt = try field_data_type(mut builder.types, checked[list_p.module_index].products[list_p.index].fields[0usize].field_type, span)
            let anon_bytes = builder.types.tracked_slice(SliceElement.Byte, SliceBacking.Anonymous)
            builder.emit_value(Operation.LoadField(list_p, 0usize, l_place.slot), ptr_dt, span)
            let lb_ptr = try builder.pop_value(span)
            builder.emit(Operation.LoadField(list_p, 1usize, l_place.slot), Scalar.Usize, span)
            let lb_len = try builder.pop_value(span)
            builder.emit_value(Operation.Ext(ExtOp.make(8u8, anon_bytes, lb_ptr.slot, lb_len.slot)), anon_bytes, span)
            let lp = try builder.pop_value(span)
            builder.emit_value(Operation.LoadField(list_p, 0usize, r_place.slot), ptr_dt, span)
            let rb_ptr = try builder.pop_value(span)
            builder.emit(Operation.LoadField(list_p, 1usize, r_place.slot), Scalar.Usize, span)
            let rb_len = try builder.pop_value(span)
            builder.emit_value(Operation.Ext(ExtOp.make(8u8, anon_bytes, rb_ptr.slot, rb_len.slot)), anon_bytes, span)
            let rp = try builder.pop_value(span)
            try lower_bytes_cmp(mut builder, lp, rp, ord_id, less_bits, eq_bits, gt_bits, span)
            return
        }
        if prod.module_index >= checked.len() || prod.index >= checked[prod.module_index].products.len() { throw LoweringError.Unsupported(span) }
        let fields = read checked[prod.module_index].products[prod.index].fields
        if fields.is_empty() {
            builder.emit_value(Operation.EnumVariant(ord_id, eq_bits), ord_ty, span)
            return
        }
        let base_vals = builder.values.len()
        let done = builder.continuation(present(ord_ty), span)
        for fi in 0usize..fields.len() {
            let fdt = try field_data_type(mut builder.types, fields[fi].field_type, span)
            let l_slot = cur_l.slot
            let r_slot = cur_r.slot
            let l_save = cur_l
            let r_save = cur_r
            let lf = if l_is_place {
                if let present(fp) = builder.types.product_of(fdt), !checked[fp.module_index].products[fp.index].copyable {
                    builder.emit_value(Operation.ProjectStorage(prod, fi, l_slot), builder.types.place(Pointee.Product(fp), PointerAccess.Read), span)
                    try builder.pop_value(span)
                } else {
                    builder.emit_value(Operation.LoadField(prod, fi, l_slot), fdt, span)
                    try builder.pop_value(span)
                }
            } else {
                builder.emit_value(Operation.Project(prod, fi, l_slot), fdt, span)
                try builder.pop_value(span)
            }
            let rf = if r_is_place {
                if let present(fp) = builder.types.product_of(fdt), !checked[fp.module_index].products[fp.index].copyable {
                    builder.emit_value(Operation.ProjectStorage(prod, fi, r_slot), builder.types.place(Pointee.Product(fp), PointerAccess.Read), span)
                    try builder.pop_value(span)
                } else {
                    builder.emit_value(Operation.LoadField(prod, fi, r_slot), fdt, span)
                    try builder.pop_value(span)
                }
            } else {
                builder.emit_value(Operation.Project(prod, fi, r_slot), fdt, span)
                try builder.pop_value(span)
            }
            let has_more = fi + 1usize < fields.len()
            if has_more {
                builder.values.push(l_save)
                builder.values.push(r_save)
            }
            try lower_value_cmp(mut builder, checked, lf, rf, ord_id, less_bits, eq_bits, gt_bits, span)
            let f_ord = try builder.pop_value(span)
            if has_more {
                let r_next = try builder.pop_value(span)
                let l_next = try builder.pop_value(span)
                builder.emit(Operation.EnumTest(ord_id, eq_bits, f_ord.slot), Scalar.Bool, span)
                let is_eq = try builder.pop_value(span)
                let f_ord_c = f_ord
                builder.values.push(l_next)
                builder.values.push(r_next)
                let next_blk = builder.continuation(none, span)
                let go_next = builder.edge(next_blk)
                builder.values.truncate(base_vals)
                builder.values.push(f_ord_c)
                let go_done = builder.edge(done)
                builder.values.truncate(base_vals)
                builder.close(Terminator.Branch(is_eq.slot, take go_next, take go_done))
                builder.enter(next_blk)
                cur_r = try builder.pop_value(span)
                cur_l = try builder.pop_value(span)
            } else {
                builder.values.push(f_ord)
                let go_done = builder.edge(done)
                builder.close(Terminator.Jump(take go_done))
            }
        }
        builder.enter(done)
        return
    }
    if let present(eid) = builder.types.enumeration_of(left.value_type) {
        let edef = read checked[eid.module_index].enumerations[eid.index]
        if !edef.has_payloads, let present(tag) = edef.representation.tag() {
            builder.emit(Operation.Cast(tag, Scalar.U64, left.slot), Scalar.U64, span)
            let lt = try builder.pop_value(span)
            builder.emit(Operation.Cast(tag, Scalar.U64, right.slot), Scalar.U64, span)
            let rt = try builder.pop_value(span)
            try lower_value_cmp(mut builder, checked, lt, rt, ord_id, less_bits, eq_bits, gt_bits, span)
            return
        }
    }
    if builder.types.product_of(left.value_type).is_none() && builder.types.enumeration_of(left.value_type).is_none() &&
        builder.types.byte_slice_pointer_of(left.value_type).is_none() && builder.types.read_atomic_of(left.value_type).is_none() &&
        !builder.types.is_ordering(left.value_type) && builder.types.callable_of(left.value_type).is_none() &&
        builder.types.erased_of(left.value_type).is_none() && builder.types.read_byte_product_of(left.value_type).is_none() &&
        builder.types.optional_cell_of(left.value_type).is_none() && !builder.types.is_raw_byte_pointer(left.value_type) &&
        builder.types.array_of(left.value_type).is_none() && builder.types.optional_payload_of(left.value_type).is_none() &&
        builder.types.outcome_of(left.value_type).is_none() &&
        builder.types.text_backing_of(left.value_type).is_none() && builder.types.mutable_bytes_of(left.value_type).is_none() &&
        builder.types.tracked_slice_of(left.value_type).is_none() && builder.types.region_product_of(left.value_type).is_none() &&
        builder.types.exclusive_byte_descriptor_of(left.value_type).is_none(),
        let DataType.Store(id) = left.value_type {
        if checked.is_empty() || !builder.types.contains(id) { throw LoweringError.Inconsistent(span) }
        let ord_ty = builder.types.enumeration_data(ord_id)
        if let present(sc) = store_builtin_scalar(id) {
            if sc.is(Scalar.Unit) || sc.is(Scalar.Never) {
                builder.emit_value(Operation.EnumVariant(ord_id, eq_bits), ord_ty, span)
                return
            }
            let st = DataType.from_scalar(sc)
            builder.emit_value(Operation.Ext(ExtOp.make(3u8, st, left.slot)), st, span)
            let ls = try builder.pop_value(span)
            builder.emit_value(Operation.Ext(ExtOp.make(3u8, st, right.slot)), st, span)
            let rs = try builder.pop_value(span)
            try lower_value_cmp(mut builder, checked, ls, rs, ord_id, less_bits, eq_bits, gt_bits, span)
            return
        }
        if builder.types.is_pointer(id) {
            let pty = builder.types.thin_pointer(nylon_types.ThinPointer(PointerAccess.Read, Pointee.Scalar(Scalar.U8)))
            builder.emit_value(Operation.Ext(ExtOp.make(3u8, pty, left.slot)), pty, span)
            let lp = try builder.pop_value(span)
            builder.emit_value(Operation.Ext(ExtOp.make(3u8, pty, right.slot)), pty, span)
            let rp = try builder.pop_value(span)
            builder.emit(Operation.Ext(ExtOp.make(1u8, DataType.from_scalar(Scalar.Usize), lp.slot)), Scalar.Usize, span)
            let la = try builder.pop_value(span)
            builder.emit(Operation.Ext(ExtOp.make(1u8, DataType.from_scalar(Scalar.Usize), rp.slot)), Scalar.Usize, span)
            let ra = try builder.pop_value(span)
            try lower_value_cmp(mut builder, checked, la, ra, ord_id, less_bits, eq_bits, gt_bits, span)
            return
        }
        let present(lay) = nylon_types.store.layout.object_layout(builder.types, id) else { throw LoweringError.Unsupported(span) }
        if lay.size == 0u64 {
            builder.emit_value(Operation.EnumVariant(ord_id, eq_bits), ord_ty, span)
            return
        }
        let (l_place, sz) = try spill_store_value(mut builder, checked, left, span)
        let (r_place, _) = try spill_store_value(mut builder, checked, right, span)
        let u8_ptr = builder.types.thin_pointer(nylon_types.ThinPointer(PointerAccess.Read, Pointee.Scalar(Scalar.U8)))
        builder.emit_value(Operation.Ext(ExtOp.make(3u8, u8_ptr, l_place.slot)), u8_ptr, span)
        var cur_l = try builder.pop_value(span)
        builder.emit_value(Operation.Ext(ExtOp.make(3u8, u8_ptr, r_place.slot)), u8_ptr, span)
        var cur_r = try builder.pop_value(span)
        if builder.types.is_product(id) && !builder.types.is_sum(id) {
            var field_tys = List<nylon_types.TypeId>()
            for f in builder.types.product(id).fields.as_slice() { let copied = f.ty; field_tys.push(copied) }
            if !field_tys.is_empty() && lay.fields.len() == field_tys.len() {
                let base_vals = builder.values.len()
                let done = builder.continuation(present(ord_ty), span)
                for fi in 0usize..field_tys.len() {
                    let fty = DataType.Store(field_tys[fi])
                    let l_save = cur_l
                    let r_save = cur_r
                    builder.emit(Operation.Integer(Scalar.Usize, lay.fields[fi] as u128), Scalar.Usize, span)
                    let off_v = try builder.pop_value(span)
                    builder.emit_value(Operation.Ext(ExtOp.make(4u8, DataType.from_scalar(Scalar.U8), cur_l.slot, off_v.slot)), u8_ptr, span)
                    let lfp = try builder.pop_value(span)
                    builder.emit_value(Operation.Ext(ExtOp.make(5u8, fty, lfp.slot)), fty, span)
                    let lfv = try builder.pop_value(span)
                    builder.emit_value(Operation.Ext(ExtOp.make(4u8, DataType.from_scalar(Scalar.U8), cur_r.slot, off_v.slot)), u8_ptr, span)
                    let rfp = try builder.pop_value(span)
                    builder.emit_value(Operation.Ext(ExtOp.make(5u8, fty, rfp.slot)), fty, span)
                    let rfv = try builder.pop_value(span)
                    let has_more = fi + 1usize < field_tys.len()
                    if has_more {
                        builder.values.push(l_save)
                        builder.values.push(r_save)
                    }
                    try lower_value_cmp(mut builder, checked, lfv, rfv, ord_id, less_bits, eq_bits, gt_bits, span)
                    let f_ord = try builder.pop_value(span)
                    if has_more {
                        let r_next = try builder.pop_value(span)
                        let l_next = try builder.pop_value(span)
                        builder.emit(Operation.EnumTest(ord_id, eq_bits, f_ord.slot), Scalar.Bool, span)
                        let is_eq = try builder.pop_value(span)
                        let f_ord_c = f_ord
                        builder.values.push(l_next)
                        builder.values.push(r_next)
                        let next_blk = builder.continuation(none, span)
                        let go_next = builder.edge(next_blk)
                        builder.values.truncate(base_vals)
                        builder.values.push(f_ord_c)
                        let go_done = builder.edge(done)
                        builder.values.truncate(base_vals)
                        builder.close(Terminator.Branch(is_eq.slot, take go_next, take go_done))
                        builder.enter(next_blk)
                        cur_r = try builder.pop_value(span)
                        cur_l = try builder.pop_value(span)
                    } else {
                        builder.values.push(f_ord)
                        let go_done = builder.edge(done)
                        builder.close(Terminator.Jump(take go_done))
                    }
                }
                builder.enter(done)
                return
            }
        }
        builder.emit(Operation.Integer(Scalar.Usize, sz as u128), Scalar.Usize, span)
        let sz_v = try builder.pop_value(span)
        let anon_bytes = builder.types.tracked_slice(SliceElement.Byte, SliceBacking.Anonymous)
        builder.emit_value(Operation.Ext(ExtOp.make(8u8, anon_bytes, cur_l.slot, sz_v.slot)), anon_bytes, span)
        let l_bs = try builder.pop_value(span)
        builder.emit_value(Operation.Ext(ExtOp.make(8u8, anon_bytes, cur_r.slot, sz_v.slot)), anon_bytes, span)
        let r_bs = try builder.pop_value(span)
        try lower_bytes_cmp(mut builder, l_bs, r_bs, ord_id, less_bits, eq_bits, gt_bits, span)
        return
    }
    throw LoweringError.Unsupported(span)
}
