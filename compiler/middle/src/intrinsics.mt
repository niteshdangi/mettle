import alloc.vec.{ List, with_capacity }
import mettle_foundation.{ Span }
import mettle_frontend.{ Binding, BodyFacts, CheckedModule, MutArgument, SourceFile }
import mettle_ir.{ Arithmetic, Bitwise, Comparison, ExtOp, FunctionId, Instruction, Operation, Shift, Terminator }
import mettle_syntax.{ NodeId, NodeKind, Parsed }
import mettle_types.{ CopyPayload, DataType, EffectPayload, EnumId, FieldType, Pointee, PointerAccess, ProductId, Scalar, ScalarArray, SliceBacking, SliceElement }
import mettle_frontend as frontend
import super.{ Builder, LocalEvent, LoweringError, Value, Work, child, emit_zero_value, owns_value, parameter_value, unwrap_byte_list_chain, value_type }
import super.places.{ lower_read_slice_element, storage_place }
import super.coercions.{ coerce_call_arg, coerce_value_to }
import super.patterns.{ field_data_type, split_owned_product }
import super.values.lower_value_eq

pub parent fn lower_pointer_method(mut builder: Builder, read parsed: Parsed,
    read expressions: BodyFacts, id: NodeId): Unit throws LoweringError {
    let span = parsed.nodes[id.index as usize].span
    let present(fact) = expressions.expression(id) else { throw LoweringError.Inconsistent(span) }
    match fact.binding {
        present(Binding.AtomicLoad(_)) => {
            let order = try builder.pop_value(span)
            let address = try builder.pop_value(span)
            let present(pointer) = fact.pointer else { throw LoweringError.Inconsistent(span) }
            builder.emit_value(Operation.AtomicLoad(address.slot, order.slot), DataType.Pointer(pointer), span)
        },
        present(Binding.AtomicCompareExchange(_)) => {
            let failure_order = try builder.pop_value(span)
            let success_order = try builder.pop_value(span)
            let desired = try builder.pop_value(span)
            let expected = try builder.pop_value(span)
            let address = try builder.pop_value(span)
            let present(outcome) = fact.outcome else { throw LoweringError.Inconsistent(span) }
            builder.emit_value(Operation.AtomicCompareExchange(address.slot, expected.slot, desired.slot, success_order.slot, failure_order.slot),
                DataType.Outcome(outcome), span)
        },
        present(Binding.PointerAdd) => {
            let offset = try builder.pop_value(span)
            let base = try builder.pop_value(span)
            let present(pointer) = fact.pointer else { throw LoweringError.Inconsistent(span) }
            if let present(scalar) = pointer.scalar() {
                builder.emit_value(Operation.PointerAdd(scalar, base.slot, offset.slot), DataType.Pointer(pointer), span)
            } else {
                let elem_ty = pointer.pointee.value_type()
                builder.emit_value(Operation.Ext(ExtOp.make(4u8, elem_ty, base.slot, offset.slot)), DataType.Pointer(pointer), span)
            }
        },
        present(Binding.PointerCast) => {
            let operand = try builder.pop_value(span)
            let present(pointer) = fact.pointer else { throw LoweringError.Inconsistent(span) }
            if let present(scalar) = pointer.scalar() {
                builder.emit_value(Operation.PointerCast(scalar, operand.slot), DataType.Pointer(pointer), span)
            } else {
                builder.emit_value(Operation.Ext(ExtOp.make(3u8, DataType.Pointer(pointer), operand.slot)), DataType.Pointer(pointer), span)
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

pub parent fn schedule_ptr_intrinsic(mut builder: Builder, read parsed: Parsed, id: NodeId, binding: Binding?, span: Span): bool {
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
        Binding.ScalarMethod(op, recv, arg0, arg1) => {
            builder.work.push(Work.PtrIntrinsic(id))
            if op <= 50u8 {
                if op == 50u8 { builder.work.push(Work.Evaluate(arg1)) }
                if op >= 22u8 { builder.work.push(Work.Evaluate(arg0)) }
                builder.work.push(Work.Evaluate(recv))
            }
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
        if flags == 1u8 || flags == 2u8 {
            builder.work.push(Work.Evaluate(a))
        }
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
        builder.work.push(Work.Evaluate(b))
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
    if k == 7u8 {
        builder.work.push(Work.Evaluate(c))
        builder.work.push(Work.Evaluate(b))
        builder.work.push(Work.Evaluate(a))
    } else if k == 33u8 && flags == 2u8 {
        builder.work.push(Work.Evaluate(b))
    } else if k == 4u8 || k == 6u8 || k == 8u8 || (k >= 9u8 && k <= 14u8) || k == 16u8 || k == 23u8 || k == 24u8 || k == 30u8 || k == 33u8 || k == 34u8 || k == 37u8 || k == 38u8 || k == 40u8 {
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

fn encode_char_utf8_bytes(mut builder: Builder, ch: Value, at: Span): Value throws LoweringError {
    builder.emit(Operation.Cast(Scalar.Char, Scalar.U32, ch.slot), Scalar.U32, at)
    let cp = try builder.pop_value(at)
    let base_vals = builder.values.len()
    let done = builder.continuation(present(DataType.BorrowedBytes), at)
    let cp_slot = cp.slot
    builder.values.push(cp)
    builder.emit(Operation.Integer(Scalar.U32, 0x80u128), Scalar.U32, at)
    let lim1 = try builder.pop_value(at)
    builder.emit(Operation.Compare(Comparison.Less, Scalar.U32, cp_slot, lim1.slot), Scalar.Bool, at)
    let is_1 = try builder.pop_value(at)
    let b1 = builder.continuation(none, at)
    let b2_plus = builder.continuation(none, at)
    let e_1 = builder.edge(b1)
    let e_2p = builder.edge(b2_plus)
    builder.values.truncate(base_vals)
    builder.close(Terminator.Branch(is_1.slot, take e_1, take e_2p))
    let arr_ty = ScalarArray(Scalar.U8, 4usize)
    builder.enter(b1)
    let cp1 = builder.values[base_vals]
    builder.values.truncate(base_vals)
    builder.emit(Operation.Cast(Scalar.U32, Scalar.U8, cp1.slot), Scalar.U8, at)
    let c1_0 = try builder.pop_value(at)
    builder.emit(Operation.Integer(Scalar.U8, 0u128), Scalar.U8, at)
    let z8_1 = try builder.pop_value(at)
    builder.emit_value(Operation.ConstructArray(arr_ty, alloc.vec.from_array([c1_0.slot, z8_1.slot, z8_1.slot, z8_1.slot])), DataType.Array(arr_ty), at)
    let a1 = try builder.pop_value(at)
    builder.emit(Operation.Integer(Scalar.Usize, 0u128), Scalar.Usize, at)
    let z1 = try builder.pop_value(at)
    builder.emit(Operation.Integer(Scalar.Usize, 1u128), Scalar.Usize, at)
    let l1 = try builder.pop_value(at)
    builder.emit_value(Operation.SliceRange(a1.slot, z1.slot, present(l1.slot), false, DataType.Scalar(Scalar.U8)), DataType.BorrowedBytes, at)
    let j1 = builder.edge(done)
    builder.close(Terminator.Jump(take j1))

    builder.enter(b2_plus)
    let cp2p = builder.values[base_vals]
    builder.emit(Operation.Integer(Scalar.U32, 0x800u128), Scalar.U32, at)
    let lim2 = try builder.pop_value(at)
    builder.emit(Operation.Compare(Comparison.Less, Scalar.U32, cp2p.slot, lim2.slot), Scalar.Bool, at)
    let is_2 = try builder.pop_value(at)
    let b2 = builder.continuation(none, at)
    let b3_plus = builder.continuation(none, at)
    let e_2 = builder.edge(b2)
    let e_3p = builder.edge(b3_plus)
    builder.values.truncate(base_vals)
    builder.close(Terminator.Branch(is_2.slot, take e_2, take e_3p))

    builder.enter(b2)
    let cp2 = builder.values[base_vals]
    builder.values.truncate(base_vals)
    builder.emit(Operation.Integer(Scalar.U32, 6u128), Scalar.U32, at)
    let sh6 = try builder.pop_value(at)
    builder.emit(Operation.Integer(Scalar.U32, 0x3fu128), Scalar.U32, at)
    let m6 = try builder.pop_value(at)
    builder.emit(Operation.Integer(Scalar.U8, 0xc0u128), Scalar.U8, at)
    let p2_0 = try builder.pop_value(at)
    builder.emit(Operation.Integer(Scalar.U8, 0x80u128), Scalar.U8, at)
    let p2_c = try builder.pop_value(at)
    builder.emit(Operation.Shift(Shift.Right, Scalar.U32, Scalar.U32, cp2.slot, sh6.slot), Scalar.U32, at)
    let t2_0 = try builder.pop_value(at)
    builder.emit(Operation.Cast(Scalar.U32, Scalar.U8, t2_0.slot), Scalar.U8, at)
    let b2_0_raw = try builder.pop_value(at)
    builder.emit(Operation.Bitwise(Bitwise.Or, Scalar.U8, p2_0.slot, b2_0_raw.slot), Scalar.U8, at)
    let b2_0 = try builder.pop_value(at)
    builder.emit(Operation.Bitwise(Bitwise.And, Scalar.U32, cp2.slot, m6.slot), Scalar.U32, at)
    let t2_1 = try builder.pop_value(at)
    builder.emit(Operation.Cast(Scalar.U32, Scalar.U8, t2_1.slot), Scalar.U8, at)
    let b2_1_raw = try builder.pop_value(at)
    builder.emit(Operation.Bitwise(Bitwise.Or, Scalar.U8, p2_c.slot, b2_1_raw.slot), Scalar.U8, at)
    let b2_1 = try builder.pop_value(at)
    builder.emit(Operation.Integer(Scalar.U8, 0u128), Scalar.U8, at)
    let z8_2 = try builder.pop_value(at)
    builder.emit_value(Operation.ConstructArray(arr_ty, alloc.vec.from_array([b2_0.slot, b2_1.slot, z8_2.slot, z8_2.slot])), DataType.Array(arr_ty), at)
    let a2 = try builder.pop_value(at)
    builder.emit(Operation.Integer(Scalar.Usize, 0u128), Scalar.Usize, at)
    let z2 = try builder.pop_value(at)
    builder.emit(Operation.Integer(Scalar.Usize, 2u128), Scalar.Usize, at)
    let l2 = try builder.pop_value(at)
    builder.emit_value(Operation.SliceRange(a2.slot, z2.slot, present(l2.slot), false, DataType.Scalar(Scalar.U8)), DataType.BorrowedBytes, at)
    let j2 = builder.edge(done)
    builder.close(Terminator.Jump(take j2))

    builder.enter(b3_plus)
    let cp3p = builder.values[base_vals]
    builder.emit(Operation.Integer(Scalar.U32, 0x10000u128), Scalar.U32, at)
    let lim3 = try builder.pop_value(at)
    builder.emit(Operation.Compare(Comparison.Less, Scalar.U32, cp3p.slot, lim3.slot), Scalar.Bool, at)
    let is_3 = try builder.pop_value(at)
    let b3 = builder.continuation(none, at)
    let b4 = builder.continuation(none, at)
    let e_3 = builder.edge(b3)
    let e_4 = builder.edge(b4)
    builder.values.truncate(base_vals)
    builder.close(Terminator.Branch(is_3.slot, take e_3, take e_4))

    builder.enter(b3)
    let cp3 = builder.values[base_vals]
    builder.values.truncate(base_vals)
    builder.emit(Operation.Integer(Scalar.U32, 12u128), Scalar.U32, at)
    let sh12_3 = try builder.pop_value(at)
    builder.emit(Operation.Integer(Scalar.U32, 6u128), Scalar.U32, at)
    let sh6_3 = try builder.pop_value(at)
    builder.emit(Operation.Integer(Scalar.U32, 0x3fu128), Scalar.U32, at)
    let m6_3 = try builder.pop_value(at)
    builder.emit(Operation.Integer(Scalar.U8, 0xe0u128), Scalar.U8, at)
    let p3_0 = try builder.pop_value(at)
    builder.emit(Operation.Integer(Scalar.U8, 0x80u128), Scalar.U8, at)
    let p3_c = try builder.pop_value(at)
    builder.emit(Operation.Shift(Shift.Right, Scalar.U32, Scalar.U32, cp3.slot, sh12_3.slot), Scalar.U32, at)
    let t3_0 = try builder.pop_value(at)
    builder.emit(Operation.Cast(Scalar.U32, Scalar.U8, t3_0.slot), Scalar.U8, at)
    let r3_0 = try builder.pop_value(at)
    builder.emit(Operation.Bitwise(Bitwise.Or, Scalar.U8, p3_0.slot, r3_0.slot), Scalar.U8, at)
    let b3_0 = try builder.pop_value(at)
    builder.emit(Operation.Shift(Shift.Right, Scalar.U32, Scalar.U32, cp3.slot, sh6_3.slot), Scalar.U32, at)
    let t3_1a = try builder.pop_value(at)
    builder.emit(Operation.Bitwise(Bitwise.And, Scalar.U32, t3_1a.slot, m6_3.slot), Scalar.U32, at)
    let t3_1 = try builder.pop_value(at)
    builder.emit(Operation.Cast(Scalar.U32, Scalar.U8, t3_1.slot), Scalar.U8, at)
    let r3_1 = try builder.pop_value(at)
    builder.emit(Operation.Bitwise(Bitwise.Or, Scalar.U8, p3_c.slot, r3_1.slot), Scalar.U8, at)
    let b3_1 = try builder.pop_value(at)
    builder.emit(Operation.Bitwise(Bitwise.And, Scalar.U32, cp3.slot, m6_3.slot), Scalar.U32, at)
    let t3_2 = try builder.pop_value(at)
    builder.emit(Operation.Cast(Scalar.U32, Scalar.U8, t3_2.slot), Scalar.U8, at)
    let r3_2 = try builder.pop_value(at)
    builder.emit(Operation.Bitwise(Bitwise.Or, Scalar.U8, p3_c.slot, r3_2.slot), Scalar.U8, at)
    let b3_2 = try builder.pop_value(at)
    builder.emit(Operation.Integer(Scalar.U8, 0u128), Scalar.U8, at)
    let z8_3 = try builder.pop_value(at)
    builder.emit_value(Operation.ConstructArray(arr_ty, alloc.vec.from_array([b3_0.slot, b3_1.slot, b3_2.slot, z8_3.slot])), DataType.Array(arr_ty), at)
    let a3 = try builder.pop_value(at)
    builder.emit(Operation.Integer(Scalar.Usize, 0u128), Scalar.Usize, at)
    let z3 = try builder.pop_value(at)
    builder.emit(Operation.Integer(Scalar.Usize, 3u128), Scalar.Usize, at)
    let l3 = try builder.pop_value(at)
    builder.emit_value(Operation.SliceRange(a3.slot, z3.slot, present(l3.slot), false, DataType.Scalar(Scalar.U8)), DataType.BorrowedBytes, at)
    let j3 = builder.edge(done)
    builder.close(Terminator.Jump(take j3))

    builder.enter(b4)
    let cp4 = builder.values[base_vals]
    builder.values.truncate(base_vals)
    builder.emit(Operation.Integer(Scalar.U32, 18u128), Scalar.U32, at)
    let sh18_4 = try builder.pop_value(at)
    builder.emit(Operation.Integer(Scalar.U32, 12u128), Scalar.U32, at)
    let sh12_4 = try builder.pop_value(at)
    builder.emit(Operation.Integer(Scalar.U32, 6u128), Scalar.U32, at)
    let sh6_4 = try builder.pop_value(at)
    builder.emit(Operation.Integer(Scalar.U32, 0x3fu128), Scalar.U32, at)
    let m6_4 = try builder.pop_value(at)
    builder.emit(Operation.Integer(Scalar.U8, 0xf0u128), Scalar.U8, at)
    let p4_0 = try builder.pop_value(at)
    builder.emit(Operation.Integer(Scalar.U8, 0x80u128), Scalar.U8, at)
    let p4_c = try builder.pop_value(at)
    builder.emit(Operation.Shift(Shift.Right, Scalar.U32, Scalar.U32, cp4.slot, sh18_4.slot), Scalar.U32, at)
    let t4_0 = try builder.pop_value(at)
    builder.emit(Operation.Cast(Scalar.U32, Scalar.U8, t4_0.slot), Scalar.U8, at)
    let r4_0 = try builder.pop_value(at)
    builder.emit(Operation.Bitwise(Bitwise.Or, Scalar.U8, p4_0.slot, r4_0.slot), Scalar.U8, at)
    let b4_0 = try builder.pop_value(at)
    builder.emit(Operation.Shift(Shift.Right, Scalar.U32, Scalar.U32, cp4.slot, sh12_4.slot), Scalar.U32, at)
    let t4_1a = try builder.pop_value(at)
    builder.emit(Operation.Bitwise(Bitwise.And, Scalar.U32, t4_1a.slot, m6_4.slot), Scalar.U32, at)
    let t4_1 = try builder.pop_value(at)
    builder.emit(Operation.Cast(Scalar.U32, Scalar.U8, t4_1.slot), Scalar.U8, at)
    let r4_1 = try builder.pop_value(at)
    builder.emit(Operation.Bitwise(Bitwise.Or, Scalar.U8, p4_c.slot, r4_1.slot), Scalar.U8, at)
    let b4_1 = try builder.pop_value(at)
    builder.emit(Operation.Shift(Shift.Right, Scalar.U32, Scalar.U32, cp4.slot, sh6_4.slot), Scalar.U32, at)
    let t4_2a = try builder.pop_value(at)
    builder.emit(Operation.Bitwise(Bitwise.And, Scalar.U32, t4_2a.slot, m6_4.slot), Scalar.U32, at)
    let t4_2 = try builder.pop_value(at)
    builder.emit(Operation.Cast(Scalar.U32, Scalar.U8, t4_2.slot), Scalar.U8, at)
    let r4_2 = try builder.pop_value(at)
    builder.emit(Operation.Bitwise(Bitwise.Or, Scalar.U8, p4_c.slot, r4_2.slot), Scalar.U8, at)
    let b4_2 = try builder.pop_value(at)
    builder.emit(Operation.Bitwise(Bitwise.And, Scalar.U32, cp4.slot, m6_4.slot), Scalar.U32, at)
    let t4_3 = try builder.pop_value(at)
    builder.emit(Operation.Cast(Scalar.U32, Scalar.U8, t4_3.slot), Scalar.U8, at)
    let r4_3 = try builder.pop_value(at)
    builder.emit(Operation.Bitwise(Bitwise.Or, Scalar.U8, p4_c.slot, r4_3.slot), Scalar.U8, at)
    let b4_3 = try builder.pop_value(at)
    builder.emit_value(Operation.ConstructArray(arr_ty, alloc.vec.from_array([b4_0.slot, b4_1.slot, b4_2.slot, b4_3.slot])), DataType.Array(arr_ty), at)
    let a4 = try builder.pop_value(at)
    builder.emit(Operation.Integer(Scalar.Usize, 0u128), Scalar.Usize, at)
    let z4 = try builder.pop_value(at)
    builder.emit(Operation.Integer(Scalar.Usize, 4u128), Scalar.Usize, at)
    let l4 = try builder.pop_value(at)
    builder.emit_value(Operation.SliceRange(a4.slot, z4.slot, present(l4.slot), false, DataType.Scalar(Scalar.U8)), DataType.BorrowedBytes, at)
    let j4 = builder.edge(done)
    builder.close(Terminator.Jump(take j4))

    builder.enter(done)
    try builder.pop_value(at)
}

fn lower_byte_view_op(mut builder: Builder, haystack: Value, needle_in: Value, flags: u8, fact_res: DataType?, at: Span): Unit throws LoweringError {
    let hay = if haystack.value_type.is_text() {
        builder.emit_value(Operation.TextBytes(haystack.slot), DataType.BorrowedBytes, at)
        try builder.pop_value(at)
    } else { haystack }
    let needle = if let DataType.Scalar(Scalar.Char) = needle_in.value_type {
        try encode_char_utf8_bytes(mut builder, needle_in, at)
    } else { needle_in }
    if flags == 2u8 || flags == 3u8 || flags == 5u8 {
        if let DataType.Scalar(Scalar.U8) = needle.value_type {
            builder.emit(Operation.SliceLength(hay.slot), Scalar.Usize, at)
            let hlen = try builder.pop_value(at)
            let res_ty = if flags == 2u8 { DataType.Scalar(Scalar.Bool) } else { DataType.Optional(CopyPayload.Scalar(Scalar.Usize)) }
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
                builder.emit_value(Operation.SliceIndex(s_hay.slot, prev_i.slot, Scalar.Usize, DataType.Scalar(Scalar.U8), false), DataType.Scalar(Scalar.U8), at)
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
            builder.emit_value(Operation.SliceIndex(s_hay.slot, s_i.slot, Scalar.Usize, DataType.Scalar(Scalar.U8), false), DataType.Scalar(Scalar.U8), at)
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
        let ndl = if needle.value_type.is_text() {
            builder.emit_value(Operation.TextBytes(needle.slot), DataType.BorrowedBytes, at)
            try builder.pop_value(at)
        } else { needle }
        builder.emit(Operation.SliceLength(hay.slot), Scalar.Usize, at)
        let hlen = try builder.pop_value(at)
        builder.emit(Operation.SliceLength(ndl.slot), Scalar.Usize, at)
        let nlen = try builder.pop_value(at)
        let res_ty = if flags == 2u8 { DataType.Scalar(Scalar.Bool) } else { DataType.Optional(CopyPayload.Scalar(Scalar.Usize)) }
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
        builder.emit_value(Operation.SliceIndex(c_hay.slot, h_idx.slot, Scalar.Usize, DataType.Scalar(Scalar.U8), false), DataType.Scalar(Scalar.U8), at)
        let hb = try builder.pop_value(at)
        builder.emit_value(Operation.SliceIndex(c_ndl.slot, c_j.slot, Scalar.Usize, DataType.Scalar(Scalar.U8), false), DataType.Scalar(Scalar.U8), at)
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
    let pat = if needle.value_type.is_text() {
        builder.emit_value(Operation.TextBytes(needle.slot), DataType.BorrowedBytes, at)
        try builder.pop_value(at)
    } else { needle }
    builder.emit(Operation.SliceLength(hay.slot), Scalar.Usize, at)
    let hlen = try builder.pop_value(at)
    builder.emit(Operation.SliceLength(pat.slot), Scalar.Usize, at)
    let plen = try builder.pop_value(at)
    let is_strip = flags == 4u8
    let is_text_recv = haystack.value_type.is_text()
    let res_ty = if !is_strip {
        DataType.Scalar(Scalar.Bool)
    } else if is_text_recv {
        DataType.Optional(CopyPayload.Text)
    } else if let present(fr) = fact_res {
        match fr {
            DataType.ByteSlicePointer(_) | DataType.Optional(_) | DataType.BorrowedBytes | DataType.StaticBytes => fr,
            _ => DataType.ByteSlicePointer(PointerAccess.Read)
        }
    } else {
        DataType.ByteSlicePointer(PointerAccess.Read)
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
    builder.emit_value(Operation.SliceIndex(s_hay.slot, h_idx.slot, Scalar.Usize, DataType.Scalar(Scalar.U8), false), DataType.Scalar(Scalar.U8), at)
    let hb = try builder.pop_value(at)
    builder.emit_value(Operation.SliceIndex(s_pat.slot, s_i.slot, Scalar.Usize, DataType.Scalar(Scalar.U8), false), DataType.Scalar(Scalar.U8), at)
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
        match res_ty {
            DataType.Optional(cp) => {
                builder.emit_value(Operation.ConstructOptional(cp, none), res_ty, at)
            },
            DataType.ByteSlicePointer(acc) => {
                let ptr_ty = mettle_types.ThinPointer(acc, Pointee.Scalar(Scalar.U8))
                builder.emit_value(Operation.NullPointer(ptr_ty), DataType.Pointer(ptr_ty), at)
                let np = try builder.pop_value(at)
                builder.emit(Operation.Integer(Scalar.Usize, 0u128), Scalar.Usize, at)
                let z = try builder.pop_value(at)
                builder.emit_value(Operation.Ext(ExtOp.make(8u8, res_ty, np.slot, z.slot, 0usize, 1u8)), res_ty, at)
            },
            DataType.StaticBytes => {
                builder.emit_value(Operation.StaticView(List<u8>(), false), DataType.StaticBytes, at)
            },
            _ => {
                builder.emit_value(Operation.StaticView(List<u8>(), false), DataType.StaticBytes, at)
                let sv = try builder.pop_value(at)
                builder.emit_value(Operation.Ext(ExtOp.make(3u8, res_ty, sv.slot)), res_ty, at)
            }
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
        builder.emit_value(Operation.SliceRange(ok_hay.slot, ok_plen.slot, none, false, DataType.Scalar(Scalar.U8)), DataType.BorrowedBytes, at)
        let tail_slice = try builder.pop_value(at)
        match res_ty {
            DataType.Optional(cp) => {
                let pay_ty = cp.value_type()
                builder.emit_value(Operation.Ext(ExtOp.make(3u8, pay_ty, tail_slice.slot)), pay_ty, at)
                let pay_val = try builder.pop_value(at)
                builder.emit_value(Operation.ConstructOptional(cp, present(pay_val.slot)), res_ty, at)
            },
            DataType.ByteSlicePointer(acc) => {
                builder.emit_value(Operation.ByteSliceToRaw(acc, tail_slice.slot), res_ty, at)
            },
            DataType.BorrowedBytes => {
                builder.values.push(tail_slice)
            },
            _ => {
                builder.emit_value(Operation.Ext(ExtOp.make(3u8, res_ty, tail_slice.slot)), res_ty, at)
            }
        }
    } else {
        builder.emit(Operation.Boolean(true), Scalar.Bool, at)
    }
    let e2 = builder.edge(done)
    builder.close(Terminator.Jump(take e2))
    builder.enter(done)
}

pub parent fn lower_bytes_eq(mut builder: Builder, left: Value, right: Value, want_eq: bool, at: Span): Unit throws LoweringError {
    let lhs = if left.value_type.is_text() {
        builder.emit_value(Operation.TextBytes(left.slot), DataType.BorrowedBytes, at)
        try builder.pop_value(at)
    } else { left }
    let rhs = if right.value_type.is_text() {
        builder.emit_value(Operation.TextBytes(right.slot), DataType.BorrowedBytes, at)
        try builder.pop_value(at)
    } else { right }
    builder.emit(Operation.SliceLength(lhs.slot), Scalar.Usize, at)
    let llen = try builder.pop_value(at)
    builder.emit(Operation.SliceLength(rhs.slot), Scalar.Usize, at)
    let rlen = try builder.pop_value(at)
    builder.emit(Operation.Compare(Comparison.Equal, Scalar.Usize, llen.slot, rlen.slot), Scalar.Bool, at)
    let same_len = try builder.pop_value(at)
    let done = builder.continuation(present(DataType.Scalar(Scalar.Bool)), at)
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
    builder.emit_value(Operation.SliceIndex(s_lhs.slot, s_i.slot, Scalar.Usize, DataType.Scalar(Scalar.U8), false), DataType.Scalar(Scalar.U8), at)
    let lb = try builder.pop_value(at)
    builder.emit_value(Operation.SliceIndex(s_rhs.slot, s_i.slot, Scalar.Usize, DataType.Scalar(Scalar.U8), false), DataType.Scalar(Scalar.U8), at)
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
            if let present(sym) = fns[fi].c_symbol.as_view(), sym.name.as_slice() == b"mettle_rt_alloc" {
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

fn emit_ilog2(mut builder: Builder, sc: Scalar, x: Value, checked_mode: bool, at: Span): Unit throws LoweringError {
    let width = sc.integer_width()
    builder.emit(Operation.Integer(sc, 0u128), sc, at)
    let zero = try builder.pop_value(at)
    builder.emit(Operation.Compare(Comparison.LessEqual, sc, x.slot, zero.slot), Scalar.Bool, at)
    let bad = try builder.pop_value(at)
    let res_ty = if checked_mode { DataType.Optional(CopyPayload.Scalar(Scalar.U32)) } else { DataType.Scalar(Scalar.U32) }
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
        builder.emit_value(Operation.StaticView(b"argument of integer logarithm must be positive".to_vec(), true), DataType.StaticText, at)
        let msg = try builder.pop_value(at)
        builder.close(Terminator.Panic(msg.slot))
    }
    builder.enter(ok_blk)
    let cur_x = try builder.pop_value(at)
    builder.emit(Operation.Ext(ExtOp.make(15u8, DataType.Scalar(sc), cur_x.slot, 0usize, 0usize, 1u8)), Scalar.U32, at)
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

fn emit_ilog_base(mut builder: Builder, sc: Scalar, x: Value, base_v: Value, checked_mode: bool, at: Span): Unit throws LoweringError {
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
    let res_ty = if checked_mode { DataType.Optional(CopyPayload.Scalar(Scalar.U32)) } else { DataType.Scalar(Scalar.U32) }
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
        builder.emit_value(Operation.StaticView(b"argument of integer logarithm must be positive".to_vec(), true), DataType.StaticText, at)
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
    let fin_blk = builder.continuation(none, at)
    let go_step = builder.edge(step_blk)
    builder.values.truncate(base_vals)
    builder.values.push(c_cnt)
    let go_fin = builder.edge(fin_blk)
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

fn emit_pow(mut builder: Builder, sc: Scalar, base_in: Value, exp_in: Value, mode: u8, at: Span): Unit throws LoweringError {
    let exp_u32 = if let DataType.Scalar(es) = exp_in.value_type, !es.is(Scalar.U32) {
        builder.emit(Operation.Cast(es, Scalar.U32, exp_in.slot), Scalar.U32, at)
        try builder.pop_value(at)
    } else { exp_in }
    let signed = sc.is_signed()
    let is_opt = mode == 3u8
    let res_ty = if is_opt { DataType.Optional(CopyPayload.Scalar(sc)) } else { DataType.Scalar(sc) }
    builder.emit(Operation.Integer(sc, 1u128), sc, at)
    let acc0 = try builder.pop_value(at)
    let base_vals = builder.values.len()
    let done = builder.continuation(present(res_ty), at)
    let hit_blk = builder.continuation(none, at)
    let ovf_blk = builder.continuation(none, at)
    let base_in2 = base_in
    let exp_u32_2 = exp_u32
    builder.values.push(acc0)
    builder.values.push(base_in)
    builder.values.push(exp_u32)
    if mode == 2u8 {
        builder.values.push(base_in2)
        builder.values.push(exp_u32_2)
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
        builder.emit_value(Operation.Ext(ExtOp.make(11u8, DataType.Scalar(sc), m_acc.slot, m_b.slot)), DataType.Optional(CopyPayload.Scalar(sc)), at)
        let chk_m = try builder.pop_value(at)
        let m_ok = builder.continuation(present(DataType.Scalar(sc)), at)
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
        builder.emit_value(Operation.Ext(ExtOp.make(11u8, DataType.Scalar(sc), sq_b.slot, sq_b.slot)), DataType.Optional(CopyPayload.Scalar(sc)), at)
        let chk_sq = try builder.pop_value(at)
        let sq_ok = builder.continuation(present(DataType.Scalar(sc)), at)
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

fn emit_div_or_rem(mut builder: Builder, sc: Scalar, recv: Value, arg0: Value, is_rem: bool, is_euclid: bool, mode: u8, at: Span): Unit throws LoweringError {
    // mode: 0 = wrapping, 1 = saturating, 2 = checked (Optional), 3 = panicking euclid
    let signed = sc.is_signed()
    let is_opt = mode == 2u8
    let res_ty = if is_opt { DataType.Optional(CopyPayload.Scalar(sc)) } else { DataType.Scalar(sc) }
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
        builder.emit_value(Operation.StaticView(b"attempt to divide by zero".to_vec(), true), DataType.StaticText, at)
        let msg = try builder.pop_value(at)
        builder.close(Terminator.Panic(msg.slot))
    }

    builder.enter(non_zero_blk)
    let nz_arg = try builder.pop_value(at)
    let nz_recv = try builder.pop_value(at)
    let compute_blk = builder.continuation(none, at)
    if signed {
        builder.emit(Operation.Integer(sc, scalar_min_bits(sc)), sc, at)
        let min_v = try builder.pop_value(at)
        builder.emit(Operation.Integer(sc, sc.integer_mask()), sc, at)
        let neg_one = try builder.pop_value(at)
        builder.emit(Operation.Compare(Comparison.Equal, sc, nz_recv.slot, min_v.slot), Scalar.Bool, at)
        let eq_min = try builder.pop_value(at)
        builder.emit(Operation.Compare(Comparison.Equal, sc, nz_arg.slot, neg_one.slot), Scalar.Bool, at)
        let eq_neg1 = try builder.pop_value(at)
        builder.emit(Operation.Bitwise(Bitwise.And, Scalar.Bool, eq_min.slot, eq_neg1.slot), Scalar.Bool, at)
        let is_min_neg1 = try builder.pop_value(at)
        let min_neg1_blk = builder.continuation(none, at)
        builder.values.push(nz_recv)
        builder.values.push(nz_arg)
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
            builder.emit_value(Operation.StaticView(b"attempt to divide with overflow".to_vec(), true), DataType.StaticText, at)
            let msg = try builder.pop_value(at)
            builder.close(Terminator.Panic(msg.slot))
        } else {
            let bits = if is_rem { 0u128 } else if mode == 1u8 { scalar_max_bits(sc) } else { scalar_min_bits(sc) }
            builder.emit(Operation.Integer(sc, bits), sc, at)
            let j_w = builder.edge(done)
            builder.close(Terminator.Jump(take j_w))
        }
    } else {
        builder.values.push(nz_recv)
        builder.values.push(nz_arg)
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
        let adj_blk = builder.continuation(none, at)
        let keep_blk = builder.continuation(none, at)
        let rem_v2 = rem_v
        builder.values.push(rem_v)
        builder.values.push(c_arg)
        let go_adj = builder.edge(adj_blk)
        builder.values.truncate(base_vals)
        builder.values.push(rem_v2)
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
        let pos_b = builder.continuation(none, at)
        let neg_b = builder.continuation(none, at)
        builder.values.push(a_rem)
        builder.values.push(a_arg)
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
    let adj_q_blk = builder.continuation(none, at)
    let keep_q_blk = builder.continuation(none, at)
    let q_v2 = q_v
    builder.values.push(q_v)
    builder.values.push(c_arg)
    let go_aq = builder.edge(adj_q_blk)
    builder.values.truncate(base_vals)
    builder.values.push(q_v2)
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
    let qp_b = builder.continuation(none, at)
    let qn_b = builder.continuation(none, at)
    builder.values.push(aq_q)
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

fn lower_scalar_method(mut builder: Builder, op: u8, recv: Value, arg0_opt: Value?, arg1_opt: Value?, at: Span): Unit throws LoweringError {
    let sc = try recv.scalar(at)
    if op == 50u8 {
        let present(min_v) = arg0_opt else { throw LoweringError.Inconsistent(at) }
        let present(max_v) = arg1_opt else { throw LoweringError.Inconsistent(at) }
        builder.emit(Operation.Compare(Comparison.Greater, sc, min_v.slot, max_v.slot), Scalar.Bool, at)
        let bad_bounds = try builder.pop_value(at)
        let base_vals = builder.values.len()
        let done = builder.continuation(present(DataType.Scalar(sc)), at)
        let bad_blk = builder.continuation(none, at)
        let ok_blk = builder.continuation(none, at)
        builder.values.push(recv)
        builder.values.push(min_v)
        builder.values.push(max_v)
        let go_ok = builder.edge(ok_blk)
        builder.values.truncate(base_vals)
        let go_bad = builder.edge(bad_blk)
        builder.close(Terminator.Branch(bad_bounds.slot, take go_bad, take go_ok))
        builder.enter(bad_blk)
        builder.emit_value(Operation.StaticView(b"min > max in clamp".to_vec(), true), DataType.StaticText, at)
        let msg = try builder.pop_value(at)
        builder.close(Terminator.Panic(msg.slot))
        builder.enter(ok_blk)
        let c_max = try builder.pop_value(at)
        let c_min = try builder.pop_value(at)
        let c_recv = try builder.pop_value(at)
        builder.emit(Operation.Compare(Comparison.Less, sc, c_recv.slot, c_min.slot), Scalar.Bool, at)
        let lt_min = try builder.pop_value(at)
        let ret_min = builder.continuation(none, at)
        let chk_max = builder.continuation(none, at)
        builder.values.push(c_min)
        let gm = builder.edge(ret_min)
        builder.values.truncate(base_vals)
        builder.values.push(c_recv)
        builder.values.push(c_max)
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
        let ret_max = builder.continuation(none, at)
        let ret_self = builder.continuation(none, at)
        builder.values.push(m_max)
        let gx = builder.edge(ret_max)
        builder.values.truncate(base_vals)
        builder.values.push(m_recv)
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
    if op == 0u8 {
        builder.emit(Operation.Ext(ExtOp.make(15u8, DataType.Scalar(sc), recv.slot, 0usize, 0usize, 0u8)), Scalar.U32, at)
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
            builder.emit(Operation.Ext(ExtOp.make(15u8, DataType.Scalar(sc), inv.slot, 0usize, 0usize, 1u8)), Scalar.U32, at)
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
        let done = builder.continuation(present(DataType.Scalar(sc)), at)
        let pos_b = builder.continuation(none, at)
        let non_pos_b = builder.continuation(none, at)
        let gp = builder.edge(pos_b)
        builder.values.push(recv)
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
        let done = builder.continuation(present(DataType.Scalar(out_sc)), at)
        let neg_b = builder.continuation(none, at)
        let pos_b = builder.continuation(none, at)
        builder.values.push(recv)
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
            let sub_b = builder.continuation(none, at)
            let gs = builder.edge(sat_b)
            builder.values.push(nr)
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
        let done = builder.continuation(present(DataType.Scalar(sc)), at)
        let sat_b = builder.continuation(none, at)
        let sub_b = builder.continuation(none, at)
        let gs = builder.edge(sat_b)
        builder.values.push(recv)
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
        let res_ty = if is_chk { DataType.Optional(CopyPayload.Scalar(sc)) } else { DataType.Scalar(sc) }
        builder.emit(Operation.Integer(sc, 1u128), sc, at)
        let one = try builder.pop_value(at)
        builder.emit(Operation.Compare(Comparison.LessEqual, sc, recv.slot, one.slot), Scalar.Bool, at)
        let le_one = try builder.pop_value(at)
        let base_vals = builder.values.len()
        let done = builder.continuation(present(res_ty), at)
        let one_blk = builder.continuation(none, at)
        let gt_blk = builder.continuation(none, at)
        let go_one = builder.edge(one_blk)
        builder.values.push(recv)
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
        builder.emit(Operation.Ext(ExtOp.make(15u8, DataType.Scalar(sc), xm1.slot, 0usize, 0usize, 1u8)), Scalar.U32, at)
        let lz = try builder.pop_value(at)
        builder.emit(Operation.Integer(Scalar.U32, 0u128), Scalar.U32, at)
        let z32 = try builder.pop_value(at)
        builder.emit(Operation.Compare(Comparison.Equal, Scalar.U32, lz.slot, z32.slot), Scalar.Bool, at)
        let ovf = try builder.pop_value(at)
        let ovf_blk = builder.continuation(none, at)
        let ok_blk = builder.continuation(none, at)
        let go_ovf = builder.edge(ovf_blk)
        builder.values.push(lz)
        let go_ok = builder.edge(ok_blk)
        builder.values.truncate(base_vals)
        builder.close(Terminator.Branch(ovf.slot, take go_ovf, take go_ok))
        builder.enter(ovf_blk)
        if is_chk {
            builder.emit_value(Operation.ConstructOptional(CopyPayload.Scalar(sc), none), res_ty, at)
            let jo = builder.edge(done)
            builder.close(Terminator.Jump(take jo))
        } else {
            builder.emit_value(Operation.StaticView(b"next_power_of_two overflow".to_vec(), true), DataType.StaticText, at)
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
        let done = builder.continuation(present(DataType.Scalar(sc)), at)
        let z_blk = builder.continuation(none, at)
        let nz_blk = builder.continuation(none, at)
        let gz = builder.edge(z_blk)
        builder.values.push(recv)
        let gnz = builder.edge(nz_blk)
        builder.values.truncate(base_vals)
        builder.close(Terminator.Branch(is_z.slot, take gz, take gnz))
        builder.enter(z_blk)
        builder.emit(Operation.Integer(sc, 0u128), sc, at)
        let jz = builder.edge(done)
        builder.close(Terminator.Jump(take jz))
        builder.enter(nz_blk)
        let nzr = try builder.pop_value(at)
        builder.emit(Operation.Ext(ExtOp.make(15u8, DataType.Scalar(sc), nzr.slot, 0usize, 0usize, 1u8)), Scalar.U32, at)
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
        let res_ty = DataType.Optional(CopyPayload.Scalar(sc))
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
        let ok_b = builder.continuation(none, at)
        let go_bad = builder.edge(bad_b)
        builder.values.push(recv)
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
            let neg_b = builder.continuation(none, at)
            let pos_b = builder.continuation(none, at)
            builder.values.push(ok_r)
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
    let present(arg0) = arg0_opt else { throw LoweringError.Inconsistent(at) }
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
        let done = builder.continuation(present(DataType.Scalar(u_sc)), at)
        let a_blk = builder.continuation(none, at)
        let b_blk = builder.continuation(none, at)
        builder.values.push(u_lhs)
        builder.values.push(u_rhs)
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
    if op == 37u8 || op == 46u8 {
        let arg_sc = try arg0.scalar(at)
        let is_chk = op == 46u8
        let res_ty = if is_chk { DataType.Optional(CopyPayload.Scalar(sc)) } else { DataType.Scalar(sc) }
        builder.emit(Operation.Integer(arg_sc, 0u128), arg_sc, at)
        let z_a = try builder.pop_value(at)
        builder.emit(Operation.Compare(Comparison.Less, arg_sc, arg0.slot, z_a.slot), Scalar.Bool, at)
        let is_neg = try builder.pop_value(at)
        let base_vals = builder.values.len()
        let done = builder.continuation(present(res_ty), at)
        let neg_b = builder.continuation(none, at)
        let pos_b = builder.continuation(none, at)
        builder.values.push(recv)
        builder.values.push(arg0)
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
            builder.emit_value(Operation.Ext(ExtOp.make(10u8, DataType.Scalar(sc), nr.slot, u_sub.slot)), res_ty, at)
        } else {
            builder.emit(Operation.Ext(ExtOp.make(13u8, DataType.Scalar(sc), nr.slot, u_sub.slot)), sc, at)
        }
        let jn = builder.edge(done)
        builder.close(Terminator.Jump(take jn))
        builder.enter(pos_b)
        let pa = try builder.pop_value(at)
        let pr = try builder.pop_value(at)
        builder.emit(Operation.Cast(arg_sc, sc, pa.slot), sc, at)
        let u_add = try builder.pop_value(at)
        if is_chk {
            builder.emit_value(Operation.Ext(ExtOp.make(9u8, DataType.Scalar(sc), pr.slot, u_add.slot)), res_ty, at)
        } else {
            builder.emit(Operation.Ext(ExtOp.make(12u8, DataType.Scalar(sc), pr.slot, u_add.slot)), sc, at)
        }
        let jp = builder.edge(done)
        builder.close(Terminator.Jump(take jp))
        builder.enter(done)
        return
    }
    if op == 38u8 || op == 47u8 {
        let u_sc = try arg0.scalar(at)
        let is_chk = op == 47u8
        let res_ty = if is_chk { DataType.Optional(CopyPayload.Scalar(sc)) } else { DataType.Scalar(sc) }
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
        let ok_b = builder.continuation(none, at)
        let go_ovf = builder.edge(ovf_b)
        builder.values.push(recv_u)
        builder.values.push(arg0)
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
        let res_ty = DataType.Optional(CopyPayload.Scalar(sc))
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
        let ok_b = builder.continuation(none, at)
        let go_ovf = builder.edge(ovf_b)
        builder.values.push(recv_u)
        builder.values.push(arg0)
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
        let res_ty = DataType.Optional(CopyPayload.Scalar(sc))
        builder.emit(Operation.Integer(amt_sc, width as u128), amt_sc, at)
        let w_amt = try builder.pop_value(at)
        builder.emit(Operation.Compare(Comparison.GreaterEqual, amt_sc, arg0.slot, w_amt.slot), Scalar.Bool, at)
        let ovf = try builder.pop_value(at)
        let base_vals = builder.values.len()
        let done = builder.continuation(present(res_ty), at)
        let ovf_b = builder.continuation(none, at)
        let ok_b = builder.continuation(none, at)
        let go_ovf = builder.edge(ovf_b)
        builder.values.push(recv)
        builder.values.push(arg0)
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
    throw LoweringError.Inconsistent(at)
}

// Structural hashing feeds the hasher exactly the bytes the library `Hash`
// impls in core.hash (and List, String) feed it, so native-built and seed-built
// code agree: scalars at their own width, little-endian, with usize/isize
// widened to 8 bytes (`write_usize`); bool as one byte; char as four.
// `wf` is normally the hasher's `write(bytes)`. A scalar `write_uN` writer is
// only chosen for a scalar receiver of that width, where calling it is exact.
// Never starts a block, so callers' values stay valid across it.
fn emit_hash_scalar(mut builder: Builder, wf: FunctionId, wf_param: DataType, state_place: Value, raw_val: Value, span: Span): Unit throws LoweringError {
    let DataType.Scalar(raw_sc) = raw_val.value_type else { throw LoweringError.Inconsistent(span) }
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
        builder.emit(Operation.Ext(ExtOp.make(22u8, DataType.Scalar(bits), v.slot)), bits, span)
        v = try builder.pop_value(span)
        sc = bits
    }
    if wf_param.is_scalar(sc) {
        builder.emit_value(Operation.Call(wf, alloc.vec.from_array([state_place.slot, v.slot])), DataType.Scalar(Scalar.Unit), span)
        let _ = try builder.pop_value(span)
        return
    }
    if !wf_param.is_byte_view() {
        // A scalar writer of another width: the frontend only pairs these with
        // scalar receivers, so this is a last resort that converts the value.
        let DataType.Scalar(wf_sc) = wf_param else { throw LoweringError.Unsupported(span) }
        builder.emit(Operation.Cast(sc, wf_sc, v.slot), wf_sc, span)
        let arg = try builder.pop_value(span)
        builder.emit_value(Operation.Call(wf, alloc.vec.from_array([state_place.slot, arg.slot])), DataType.Scalar(Scalar.Unit), span)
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
        builder.emit(Operation.Ext(ExtOp.make(15u8, DataType.Scalar(sc), v.slot, 0usize, 0usize, 2u8)), sc, span)
        try builder.pop_value(span)
    }
    builder.emit_value(Operation.IntegerBigEndianBytes(sc, ordered.slot), DataType.Array(ScalarArray(Scalar.U8, (width / 8u32) as usize)), span)
    let arr = try builder.pop_value(span)
    builder.emit(Operation.Integer(Scalar.Usize, 0u128), Scalar.Usize, span)
    let z = try builder.pop_value(span)
    builder.emit_value(Operation.SliceRange(arr.slot, z.slot, none, false, DataType.Scalar(Scalar.U8)), DataType.BorrowedBytes, span)
    let bytes = try builder.pop_value(span)
    builder.emit_value(Operation.Call(wf, alloc.vec.from_array([state_place.slot, bytes.slot])), DataType.Scalar(Scalar.Unit), span)
    let _ = try builder.pop_value(span)
}

// Writes a constant of scalar `sc` (a tag, a length or a terminator byte).
fn emit_hash_constant(mut builder: Builder, wf: FunctionId, wf_param: DataType, state_place: Value, sc: Scalar, bits: u128, span: Span): Unit throws LoweringError {
    builder.emit(Operation.Integer(sc, bits), sc, span)
    let v = try builder.pop_value(span)
    try emit_hash_scalar(mut builder, wf, wf_param, state_place, v, span)
}

// `[u8]` hashes as `write_usize(len)` followed by the bytes.
fn emit_hash_byte_slice(mut builder: Builder, wf: FunctionId, wf_param: DataType, state_place: Value, bytes_val: Value, span: Span): Unit throws LoweringError {
    builder.emit(Operation.SliceLength(bytes_val.slot), Scalar.Usize, span)
    let len_v = try builder.pop_value(span)
    try emit_hash_scalar(mut builder, wf, wf_param, state_place, len_v, span)
    try emit_hash_bytes(mut builder, wf, wf_param, state_place, bytes_val, span)
}

// `Text` hashes as its bytes followed by a 0xff terminator.
fn emit_hash_text_bytes(mut builder: Builder, wf: FunctionId, wf_param: DataType, state_place: Value, bytes_val: Value, span: Span): Unit throws LoweringError {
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
fn emit_hash_bytes(mut builder: Builder, wf: FunctionId, wf_param: DataType, state_place: Value, bytes_val: Value, span: Span): Unit throws LoweringError {
    if wf_param.is_byte_view() {
        builder.emit_value(Operation.Call(wf, alloc.vec.from_array([state_place.slot, bytes_val.slot])), DataType.Scalar(Scalar.Unit), span)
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
    builder.emit_value(Operation.SliceIndex(s_b.slot, s_i.slot, Scalar.Usize, DataType.Scalar(Scalar.U8), false), DataType.Scalar(Scalar.U8), span)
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
fn hash_list_element(read checked: List<CheckedModule>, prod: ProductId): Pointee? {
    let def = read checked[prod.module_index].products[prod.index]
    if def.name.as_slice() == b"List" && def.fields.len() == 4usize,
        let FieldType.ThinPointer(_, pointee) = def.fields[0usize].field_type,
        let FieldType.Scalar(Scalar.Usize) = def.fields[1usize].field_type,
        let FieldType.Scalar(Scalar.Usize) = def.fields[2usize].field_type {
        return present(pointee)
    }
    none
}

// The List<u8> inside an alloc.string.String instance.
fn hash_string_list(read checked: List<CheckedModule>, prod: ProductId): ProductId? {
    let def = read checked[prod.module_index].products[prod.index]
    if def.name.as_slice() == b"String" && def.fields.len() == 1usize,
        let FieldType.Product(inner) = def.fields[0usize].field_type,
        let present(Pointee.Scalar(Scalar.U8)) = hash_list_element(checked, inner) {
        return present(inner)
    }
    none
}

fn hash_opaque_product(read checked: List<CheckedModule>, prod: ProductId): bool {
    let def = read checked[prod.module_index].products[prod.index]
    if def.copyable { return false }
    for field in def.fields.as_slice() {
        match field.field_type {
            FieldType.ThinPointer(_, _) | FieldType.ByteSlicePointer(_) | FieldType.ErasedMutWrite(_, _) => { return true },
            _ => {}
        }
    }
    false
}

// A borrowed slice over a List place's live elements (BorrowedBytes for List<u8>).
fn hash_list_view(mut builder: Builder, read checked: List<CheckedModule>, list: ProductId, place: Value, span: Span): Value throws LoweringError {
    let present(pointee) = hash_list_element(checked, list) else { throw LoweringError.Inconsistent(span) }
    let present(element) = SliceElement.from_pointee(pointee) else { throw LoweringError.Unsupported(span) }
    let ptr_dt = try field_data_type(checked[list.module_index].products[list.index].fields[0usize].field_type, span)
    builder.emit_value(Operation.LoadField(list, 0usize, place.slot), ptr_dt, span)
    let data = try builder.pop_value(span)
    builder.emit_value(Operation.LoadField(list, 1usize, place.slot), DataType.Scalar(Scalar.Usize), span)
    let length = try builder.pop_value(span)
    let view_ty = SliceBacking.Anonymous.view(element)
    builder.emit_value(Operation.Ext(ExtOp.make(8u8, view_ty, data.slot, length.slot)), view_ty, span)
    try builder.pop_value(span)
}

fn lower_hash_write(mut builder: Builder, read checked: List<CheckedModule>, wf: FunctionId, wf_param: DataType,
    state_place: Value, val_in: Value, span: Span): Unit throws LoweringError {
    var val = val_in
    if let present(st) = val.value_type.stored_type(), !owns_value(checked, st) {
        if let DataType.ArrayPlace(_) | DataType.ReadArrayPlace(_) = val.value_type {}
        else { val = try builder.load(val, span) }
    }
    if val.value_type.is_text() {
        builder.emit_value(Operation.TextBytes(val.slot), DataType.BorrowedBytes, span)
        let tb = try builder.pop_value(span)
        try emit_hash_text_bytes(mut builder, wf, wf_param, state_place, tb, span)
        return
    }
    if let DataType.ReadByteProduct(prod) = val.value_type {
        // Byte-tail products (OsStr, CStr) hash as their byte slice.
        builder.emit_value(Operation.ProjectByteTail(prod, val.slot), DataType.BorrowedBytes, span)
        let pb = try builder.pop_value(span)
        try emit_hash_byte_slice(mut builder, wf, wf_param, state_place, pb, span)
        return
    }
    if val.value_type.is_byte_view() || (if let DataType.MutableBytes(_) = val.value_type { true } else { false }) {
        let bval = if val.value_type.is(DataType.BorrowedBytes) { val } else {
            builder.emit_value(Operation.Ext(ExtOp.make(3u8, DataType.BorrowedBytes, val.slot)), DataType.BorrowedBytes, span)
            try builder.pop_value(span)
        }
        try emit_hash_byte_slice(mut builder, wf, wf_param, state_place, bval, span)
        return
    }
    if let present(elem_ty) = val.value_type.slice_element() {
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
        let el_val = if let DataType.Product(ep) = elem_ty {
            builder.emit_value(Operation.Ext(ExtOp(21u8, 0u8, 1u8, Scalar.Unit, ep.module_index, ep.index, s_sl.slot, s_i.slot, 0usize)), DataType.ReadProductPlace(ep), span)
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
    if let DataType.Array(arr) | DataType.ArrayPlace(arr) | DataType.ReadArrayPlace(arr) = val.value_type {
        if arr.element.is(Scalar.U8) {
            builder.emit(Operation.Integer(Scalar.Usize, 0u128), Scalar.Usize, span)
            let z = try builder.pop_value(span)
            builder.emit_value(Operation.SliceRange(val.slot, z.slot, none, false, DataType.Scalar(Scalar.U8)), DataType.BorrowedBytes, span)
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
        builder.emit_value(Operation.SliceIndex(s_arr.slot, s_i.slot, Scalar.Usize, DataType.Scalar(arr.element), false), DataType.Scalar(arr.element), span)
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
    if let DataType.Product(prod) | DataType.ReadProductPlace(prod) | DataType.ProductPlace(prod) = val.value_type {
        if prod.module_index >= checked.len() || prod.index >= checked[prod.module_index].products.len() { throw LoweringError.Unsupported(span) }
        var p_val = if val.root.is_present() { try builder.read_value(val, span, false) } else { val }
        if p_val.value_type.stored_type().is_none() && !checked[prod.module_index].products[prod.index].copyable {
            try builder.address(p_val, span)
            p_val = try builder.pop_value(span)
        }
        let is_place = p_val.value_type.stored_type().is_present()
        // List<T> hashes exactly like its slice view (length, then each element).
        if is_place && hash_list_element(checked, prod).is_present() {
            let view = try hash_list_view(mut builder, checked, prod, p_val, span)
            try lower_hash_write(mut builder, checked, wf, wf_param, state_place, view, span)
            return
        }
        // String hashes as its Text: the bytes, then 0xff.
        if is_place, let present(inner) = hash_string_list(checked, prod) {
            builder.emit_value(Operation.ProjectStorage(prod, 0usize, p_val.slot), DataType.ReadProductPlace(inner), span)
            let list_place = try builder.pop_value(span)
            let bytes = try hash_list_view(mut builder, checked, inner, list_place, span)
            if !bytes.value_type.is(DataType.BorrowedBytes) { throw LoweringError.Inconsistent(span) }
            try emit_hash_text_bytes(mut builder, wf, wf_param, state_place, bytes, span)
            return
        }
        // Any other owned product that holds a raw pointer (Map, Heap, ...)
        // cannot be hashed by structure: its address would make equal values
        // hash differently. It contributes nothing, as it always has.
        if hash_opaque_product(checked, prod) { return }
        // Plain products and tuples hash each field in turn; no fields, no bytes.
        let pfields = read checked[prod.module_index].products[prod.index].fields
        if pfields.is_empty() { return }
        var cur_p_val = p_val
        var cur_st = state_place
        for fi in 0usize..pfields.len() {
            let fdt = try field_data_type(pfields[fi].field_type, span)
            let p_slot = cur_p_val.slot
            let p_save = cur_p_val
            let st_save = cur_st
            let st_for_call = cur_st
            let fv = if is_place {
                if let DataType.Product(fp) = fdt, !checked[fp.module_index].products[fp.index].copyable {
                    builder.emit_value(Operation.ProjectStorage(prod, fi, p_slot), DataType.ReadProductPlace(fp), span)
                    try builder.pop_value(span)
                } else if let DataType.Enumeration(fe) = fdt, !checked[fe.module_index].enumerations[fe.index].copyable {
                    builder.emit_value(Operation.ProjectStorage(prod, fi, p_slot), DataType.ReadEnumPlace(fe), span)
                    try builder.pop_value(span)
                } else if let DataType.Array(arr) = fdt {
                    builder.emit_value(Operation.ProjectStorage(prod, fi, p_slot), DataType.ReadArrayPlace(arr), span)
                    try builder.pop_value(span)
                } else if let DataType.Optional(CopyPayload.Product(op)) = fdt, !checked[op.module_index].products[op.index].copyable {
                    builder.emit_value(Operation.ProjectOptionalField(op, prod, fi, p_slot), DataType.RawOptionalCell(op), span)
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
    if let DataType.Optional(_) | DataType.RawOptionalCell(_) = val.value_type {
        var o_val = val
        if o_val.root.is_present(), let DataType.Optional(op) = o_val.value_type {
            if let CopyPayload.Product(_) = op {
                try builder.borrow_owned_optional(o_val, span)
                o_val = try builder.pop_value(span)
            } else if let CopyPayload.Enumeration(eid) = op, !checked[eid.module_index].enumerations[eid.index].copyable,
                let present(oroot) = o_val.root {
                builder.emit_value(Operation.BorrowOwned(oroot, false), o_val.value_type, span)
                let bv = try builder.pop_value(span)
                let re_ty = DataType.Optional(CopyPayload.ReadEnumeration(eid))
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
        let some_blk = match o_val.value_type {
            DataType.RawOptionalCell(prod) => builder.continuation(none, span, false, alloc.vec.from_array([DataType.ReadProductPlace(prod)])),
            DataType.Optional(op) => builder.continuation(present(op.value_type()), span),
            _ => { throw LoweringError.Inconsistent(span) }
        }
        let none_blk = builder.continuation(none, span)
        let e_some = builder.edge(some_blk)
        let e_none = builder.edge(none_blk)
        builder.values.truncate(base_vals)
        match o_val.value_type {
            DataType.RawOptionalCell(prod) => builder.close(Terminator.BranchOptionalCell(prod, o_val.slot, take e_some, take e_none)),
            DataType.Optional(op) => builder.close(Terminator.SwitchOptional(op, o_val.slot, take e_some, take e_none)),
            _ => { throw LoweringError.Inconsistent(span) }
        }
        // `T?`: u8 0 for none; u8 1 then the payload for present.
        builder.enter(none_blk)
        let st_n = try builder.pop_value(span)
        try emit_hash_constant(mut builder, wf, wf_param, st_n, Scalar.U8, 0u128, span)
        let j1 = builder.edge(done)
        builder.close(Terminator.Jump(take j1))
        if let DataType.RawOptionalCell(_) = o_val.value_type { builder.enter(some_blk, 1usize) } else { builder.enter(some_blk) }
        let pay_v = try builder.pop_value(span)
        let st_s = try builder.pop_value(span)
        try emit_hash_constant(mut builder, wf, wf_param, st_s, Scalar.U8, 1u128, span)
        try lower_hash_write(mut builder, checked, wf, wf_param, st_s, pay_v, span)
        let j2 = builder.edge(done)
        builder.close(Terminator.Jump(take j2))
        builder.enter(done)
        return
    }
    if let DataType.Outcome(out_ty) = val.value_type {
        var o_val = val
        if let present(oroot) = o_val.root {
            builder.emit_value(Operation.BorrowOwned(oroot, false), o_val.value_type, span)
            let bv = try builder.pop_value(span)
            builder.emit_value(Operation.Ext(ExtOp.make(5u8, o_val.value_type, bv.slot)), o_val.value_type, span)
            o_val = try builder.pop_value(span)
        }
        let ok_ty = out_ty.ok.value_type()
        let err_ty = out_ty.err.value_type()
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
    if let DataType.Enumeration(owner) | DataType.ReadEnumPlace(owner) = val.value_type {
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
        let is_read = if let DataType.ReadEnumPlace(_) = ev.value_type { true } else { false }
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
                    read_fields.push(if owns_value(checked, fty) { fty.borrowed_field() } else { fty })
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
    if let DataType.Pointer(_) = val.value_type {
        builder.emit(Operation.Ext(ExtOp.make(1u8, DataType.Scalar(Scalar.Usize), val.slot)), Scalar.Usize, span)
        let pv = try builder.pop_value(span)
        try emit_hash_scalar(mut builder, wf, wf_param, state_place, pv, span)
        return
    }
    // A nullable byte-slice pointer is the representation of `[u8]?`: hash it
    // like `T?` over `[u8]` (u8 0 for none; u8 1, length, bytes for present).
    if let DataType.ByteSlicePointer(acc) = val.value_type {
        let ptr_ty = mettle_types.ThinPointer(acc, Pointee.Scalar(Scalar.U8))
        builder.emit_value(Operation.Ext(ExtOp.make(25u8, DataType.Pointer(ptr_ty), val.slot)), DataType.Pointer(ptr_ty), span)
        let rp = try builder.pop_value(span)
        builder.emit_value(Operation.NullPointer(ptr_ty), DataType.Pointer(ptr_ty), span)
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
        builder.emit_value(Operation.RawToByteSlice(v_nn.slot), DataType.BorrowedBytes, span)
        let bs = try builder.pop_value(span)
        try emit_hash_byte_slice(mut builder, wf, wf_param, st_nn, bs, span)
        let j2 = builder.edge(done)
        builder.close(Terminator.Jump(take j2))
        builder.enter(done)
        return
    }
    if let DataType.Scalar(_) = val.value_type {
        // Unit and Never write nothing; u128/i128 write 16 bytes (low half first),
        // exactly `write_u128`; floats (no library impl) write their bits.
        try emit_hash_scalar(mut builder, wf, wf_param, state_place, val, span)
        return
    }
    throw LoweringError.Unsupported(span)
}

fn emit_is_ascii_ws(mut builder: Builder, b: Value, span: Span): Value throws LoweringError {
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

fn store_text_slice_part(mut b: Builder, buf: Value, idx: Value, src_hay: Value, lo: Value, hi: Value, at: Span): Unit throws LoweringError {
    b.emit_value(Operation.SliceRange(src_hay.slot, lo.slot, present(hi.slot), false, DataType.Scalar(Scalar.U8)), DataType.BorrowedBytes, at)
    let seg_b = try b.pop_value(at)
    b.emit_value(Operation.Ext(ExtOp.make(3u8, DataType.BorrowedText, seg_b.slot)), DataType.BorrowedText, at)
    let seg_t = try b.pop_value(at)
    b.emit_value(Operation.Ext(ExtOp.make(4u8, DataType.BorrowedText, buf.slot, idx.slot)), buf.value_type, at)
    let dst_p = try b.pop_value(at)
    b.emit(Operation.Ext(ExtOp.make(6u8, DataType.BorrowedText, dst_p.slot, seg_t.slot)), Scalar.Unit, at)
    let _ = try b.pop_value(at)
}

// A missing field means the product was not instantiated for this use: report it, do not panic.
fn field_type_at(read fields: List<frontend.ProductField>, index: usize, span: Span): DataType throws LoweringError {
    if index >= fields.len() { throw LoweringError.Unsupported(span) }
    try field_data_type(fields[index].field_type, span)
}

fn lower_text_split(mut builder: Builder, read checked: List<CheckedModule>, kind: u8, recv: Value, arg_opt: Value?, fact_res: DataType?, span: Span): Unit throws LoweringError {
    if kind == 3u8 {
        let present(pat_in) = arg_opt else { throw LoweringError.Inconsistent(span) }
        let present(DataType.Optional(CopyPayload.Product(tuple_id))) = fact_res else { throw LoweringError.Inconsistent(span) }
        if tuple_id.module_index >= checked.len() || tuple_id.index >= checked[tuple_id.module_index].products.len() { throw LoweringError.Unsupported(span) }
        let tfields = read checked[tuple_id.module_index].products[tuple_id.index].fields
        let f0_ty = try field_type_at(tfields, 0usize, span)
        let f1_ty = try field_type_at(tfields, 1usize, span)
        builder.emit_value(Operation.TextBytes(recv.slot), DataType.BorrowedBytes, span)
        let hay = try builder.pop_value(span)
        let pat_b = if let DataType.Scalar(Scalar.Char) = pat_in.value_type {
            try encode_char_utf8_bytes(mut builder, pat_in, span)
        } else if pat_in.value_type.is_text() {
            builder.emit_value(Operation.TextBytes(pat_in.slot), DataType.BorrowedBytes, span)
            try builder.pop_value(span)
        } else if let DataType.Scalar(Scalar.U8) = pat_in.value_type {
            let arr_ty = ScalarArray(Scalar.U8, 4usize)
            builder.emit(Operation.Integer(Scalar.U8, 0u128), Scalar.U8, span)
            let z8 = try builder.pop_value(span)
            builder.emit_value(Operation.ConstructArray(arr_ty, alloc.vec.from_array([pat_in.slot, z8.slot, z8.slot, z8.slot])), DataType.Array(arr_ty), span)
            let a1 = try builder.pop_value(span)
            builder.emit(Operation.Integer(Scalar.Usize, 0u128), Scalar.Usize, span)
            let z0 = try builder.pop_value(span)
            builder.emit(Operation.Integer(Scalar.Usize, 1u128), Scalar.Usize, span)
            let l1 = try builder.pop_value(span)
            builder.emit_value(Operation.SliceRange(a1.slot, z0.slot, present(l1.slot), false, DataType.Scalar(Scalar.U8)), DataType.BorrowedBytes, span)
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
        let res_ty = DataType.Optional(CopyPayload.Product(tuple_id))
        let matched = builder.continuation(present(DataType.Scalar(Scalar.Usize)), span)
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
        builder.emit_value(Operation.SliceRange(m_hay.slot, z0.slot, present(found_i.slot), false, DataType.Scalar(Scalar.U8)), DataType.BorrowedBytes, span)
        let left_raw = try builder.pop_value(span)
        builder.emit(Operation.Arithmetic(Arithmetic.Add, Scalar.Usize, found_i.slot, m_plen.slot), Scalar.Usize, span)
        let tail_start = try builder.pop_value(span)
        builder.emit_value(Operation.SliceRange(m_hay.slot, tail_start.slot, none, false, DataType.Scalar(Scalar.U8)), DataType.BorrowedBytes, span)
        let right_raw = try builder.pop_value(span)
        builder.emit_value(Operation.Ext(ExtOp.make(3u8, f0_ty, left_raw.slot)), f0_ty, span)
        let left_t = try builder.pop_value(span)
        builder.emit_value(Operation.Ext(ExtOp.make(3u8, f1_ty, right_raw.slot)), f1_ty, span)
        let right_t = try builder.pop_value(span)
        builder.emit_value(Operation.Construct(tuple_id, alloc.vec.from_array([left_t.slot, right_t.slot])), DataType.Product(tuple_id), span)
        let tup_v = try builder.pop_value(span)
        builder.emit_value(Operation.ConstructOptional(CopyPayload.Product(tuple_id), present(tup_v.slot)), res_ty, span)
        let j2 = builder.edge(done)
        builder.close(Terminator.Jump(take j2))
        builder.enter(done)
        return
    }
    if let present(DataType.Product(iter_prod) | DataType.RegionProduct(iter_prod, _)) = fact_res {
        if iter_prod.module_index >= checked.len() || iter_prod.index >= checked[iter_prod.module_index].products.len() { throw LoweringError.Unsupported(span) }
        let iprod = read checked[iter_prod.module_index].products[iter_prod.index]
        let pname = iprod.name.as_slice()
        let out_ty = DataType.Product(iter_prod)
        if pname == b"SplitWhitespace" && iprod.fields.len() == 2usize {
            let f0_ty = try field_type_at(iprod.fields, 0usize, span)
            let recv_f = if recv.value_type.is(f0_ty) { recv } else {
                builder.emit_value(Operation.Ext(ExtOp.make(3u8, f0_ty, recv.slot)), f0_ty, span)
                try builder.pop_value(span)
            }
            builder.emit(Operation.Boolean(kind == 1u8), Scalar.Bool, span)
            let asc = try builder.pop_value(span)
            builder.emit_value(Operation.Construct(iter_prod, alloc.vec.from_array([recv_f.slot, asc.slot])), out_ty, span)
            return
        }
        if pname == b"Lines" && iprod.fields.len() == 4usize {
            let f0_ty = try field_type_at(iprod.fields, 0usize, span)
            let f3_ty = try field_type_at(iprod.fields, 3usize, span)
            let recv_f = if recv.value_type.is(f0_ty) { recv } else {
                builder.emit_value(Operation.Ext(ExtOp.make(3u8, f0_ty, recv.slot)), f0_ty, span)
                try builder.pop_value(span)
            }
            builder.emit_value(Operation.TextBytes(recv.slot), DataType.BorrowedBytes, span)
            let tb = try builder.pop_value(span)
            builder.emit(Operation.SliceLength(tb.slot), Scalar.Usize, span)
            let back_v = try builder.pop_value(span)
            builder.emit(Operation.Integer(Scalar.Usize, 0u128), Scalar.Usize, span)
            let front_v = try builder.pop_value(span)
            builder.emit_value(Operation.StaticView(b"\n".to_vec(), true), DataType.StaticText, span)
            let nl_raw = try builder.pop_value(span)
            let nl_v = if nl_raw.value_type.is(f3_ty) { nl_raw } else {
                builder.emit_value(Operation.Ext(ExtOp.make(3u8, f3_ty, nl_raw.slot)), f3_ty, span)
                try builder.pop_value(span)
            }
            builder.emit_value(Operation.Construct(iter_prod, alloc.vec.from_array([recv_f.slot, front_v.slot, back_v.slot, nl_v.slot])), out_ty, span)
            return
        }
        if pname == b"Split" && iprod.fields.len() == 5usize {
            let f0_ty = try field_type_at(iprod.fields, 0usize, span)
            let f1_ty = try field_type_at(iprod.fields, 1usize, span)
            let recv_f = if recv.value_type.is(f0_ty) { recv } else {
                builder.emit_value(Operation.Ext(ExtOp.make(3u8, f0_ty, recv.slot)), f0_ty, span)
                try builder.pop_value(span)
            }
            let present(pat_raw) = arg_opt else { throw LoweringError.Inconsistent(span) }
            let pat_f = if pat_raw.value_type.is(f1_ty) { pat_raw } else {
                builder.emit_value(Operation.Ext(ExtOp.make(3u8, f1_ty, pat_raw.slot)), f1_ty, span)
                try builder.pop_value(span)
            }
            builder.emit(Operation.Boolean(false), Scalar.Bool, span)
            let b_false = try builder.pop_value(span)
            builder.emit(Operation.Boolean(true), Scalar.Bool, span)
            let b_true = try builder.pop_value(span)
            builder.emit_value(Operation.Construct(iter_prod, alloc.vec.from_array([recv_f.slot, pat_f.slot, b_false.slot, b_true.slot, b_true.slot])), out_ty, span)
            return
        }
        throw LoweringError.Unsupported(span)
    }
    let slice_ty = fact_res.or(DataType.TrackedSlice(SliceElement.Text, SliceBacking.Anonymous))
    let present(alloc_fn) = find_c_allocator(checked) else { throw LoweringError.Unsupported(span) }
    builder.emit_value(Operation.TextBytes(recv.slot), DataType.BorrowedBytes, span)
    let hay = try builder.pop_value(span)
    builder.emit(Operation.SliceLength(hay.slot), Scalar.Usize, span)
    let hlen = try builder.pop_value(span)
    let pat_b = if kind == 0u8 {
        let present(p_in) = arg_opt else { throw LoweringError.Inconsistent(span) }
        if let DataType.Scalar(Scalar.Char) = p_in.value_type {
            try encode_char_utf8_bytes(mut builder, p_in, span)
        } else if p_in.value_type.is_text() {
            builder.emit_value(Operation.TextBytes(p_in.slot), DataType.BorrowedBytes, span)
            try builder.pop_value(span)
        } else if let DataType.Scalar(Scalar.U8) = p_in.value_type {
            let arr_ty = ScalarArray(Scalar.U8, 4usize)
            builder.emit(Operation.Integer(Scalar.U8, 0u128), Scalar.U8, span)
            let z8 = try builder.pop_value(span)
            builder.emit_value(Operation.ConstructArray(arr_ty, alloc.vec.from_array([p_in.slot, z8.slot, z8.slot, z8.slot])), DataType.Array(arr_ty), span)
            let a1 = try builder.pop_value(span)
            builder.emit(Operation.Integer(Scalar.Usize, 0u128), Scalar.Usize, span)
            let z0 = try builder.pop_value(span)
            builder.emit(Operation.Integer(Scalar.Usize, 1u128), Scalar.Usize, span)
            let l1 = try builder.pop_value(span)
            builder.emit_value(Operation.SliceRange(a1.slot, z0.slot, present(l1.slot), false, DataType.Scalar(Scalar.U8)), DataType.BorrowedBytes, span)
            try builder.pop_value(span)
        } else { p_in }
    } else {
        builder.emit_value(Operation.StaticView(List<u8>(), false), DataType.StaticBytes, span)
        let sv = try builder.pop_value(span)
        builder.emit_value(Operation.Ext(ExtOp.make(3u8, DataType.BorrowedBytes, sv.slot)), DataType.BorrowedBytes, span)
        try builder.pop_value(span)
    }
    builder.emit(Operation.SliceLength(pat_b.slot), Scalar.Usize, span)
    let plen = try builder.pop_value(span)
    let base_vals = builder.values.len()
    let done = builder.continuation(present(slice_ty), span)
    let alloc_blk = builder.continuation(none, span)
    let empty_blk = builder.continuation(none, span)
    let zero_u = {
        builder.emit(Operation.Integer(Scalar.Usize, 0u128), Scalar.Usize, span)
        try builder.pop_value(span)
    }
    let plen_slot = plen.slot
    let pat_b2 = pat_b
    let plen2 = plen
    if kind == 1u8 {
        // split_ascii_whitespace: pass 1 count
        let zu0 = zero_u
        let zu1 = zero_u
        builder.values.push(zu0)
        builder.values.push(zu1)
        builder.values.push(hlen)
        builder.values.push(hay)
        let p1_hdr = builder.continuation(none, span)
        let go_p1 = builder.edge(p1_hdr)
        builder.values.truncate(base_vals)
        builder.close(Terminator.Jump(take go_p1))
        builder.enter(p1_hdr)
        let s1_i = builder.values[base_vals]
        let s1_cnt = builder.values[base_vals + 1usize]
        let s1_len = builder.values[base_vals + 2usize]
        builder.emit(Operation.Compare(Comparison.Less, Scalar.Usize, s1_i.slot, s1_len.slot), Scalar.Bool, span)
        let in1 = try builder.pop_value(span)
        let ws1_chk = builder.continuation(none, span)
        let p1_word = builder.continuation(none, span)
        let go_ws1 = builder.edge(ws1_chk)
        let go_chk_cnt1 = builder.edge(alloc_blk)
        builder.close(Terminator.Branch(in1.slot, take go_ws1, take go_chk_cnt1))
        builder.enter(ws1_chk)
        let w1_i = builder.values[base_vals]
        let w1_hay = builder.values[base_vals + 3usize]
        builder.emit_value(Operation.SliceIndex(w1_hay.slot, w1_i.slot, Scalar.Usize, DataType.Scalar(Scalar.U8), false), DataType.Scalar(Scalar.U8), span)
        let wb1 = try builder.pop_value(span)
        let is_ws1 = try emit_is_ascii_ws(mut builder, wb1, span)
        let ws1_adv = builder.continuation(none, span)
        let go_wsa1 = builder.edge(ws1_adv)
        let go_word1 = builder.edge(p1_word)
        builder.close(Terminator.Branch(is_ws1.slot, take go_wsa1, take go_word1))
        builder.enter(ws1_adv)
        let a1_i = builder.values[base_vals]
        builder.emit(Operation.Integer(Scalar.Usize, 1u128), Scalar.Usize, span)
        let one1 = try builder.pop_value(span)
        builder.emit(Operation.Arithmetic(Arithmetic.Add, Scalar.Usize, a1_i.slot, one1.slot), Scalar.Usize, span)
        builder.values[base_vals] = try builder.pop_value(span)
        let b_p1 = builder.edge(p1_hdr)
        builder.close(Terminator.Jump(take b_p1))
        builder.enter(p1_word)
        builder.emit(Operation.Integer(Scalar.Usize, 1u128), Scalar.Usize, span)
        let one1c = try builder.pop_value(span)
        let c1_cnt = builder.values[base_vals + 1usize]
        builder.emit(Operation.Arithmetic(Arithmetic.Add, Scalar.Usize, c1_cnt.slot, one1c.slot), Scalar.Usize, span)
        builder.values[base_vals + 1usize] = try builder.pop_value(span)
        let word1_hdr = builder.continuation(none, span)
        let gw1 = builder.edge(word1_hdr)
        builder.close(Terminator.Jump(take gw1))
        builder.enter(word1_hdr)
        let wh1_i = builder.values[base_vals]
        let wh1_len = builder.values[base_vals + 2usize]
        builder.emit(Operation.Compare(Comparison.Less, Scalar.Usize, wh1_i.slot, wh1_len.slot), Scalar.Bool, span)
        let win1 = try builder.pop_value(span)
        let word1_chk = builder.continuation(none, span)
        let gw1c = builder.edge(word1_chk)
        let gw1d = builder.edge(p1_hdr)
        builder.close(Terminator.Branch(win1.slot, take gw1c, take gw1d))
        builder.enter(word1_chk)
        let wc1_i = builder.values[base_vals]
        let wc1_hay = builder.values[base_vals + 3usize]
        builder.emit_value(Operation.SliceIndex(wc1_hay.slot, wc1_i.slot, Scalar.Usize, DataType.Scalar(Scalar.U8), false), DataType.Scalar(Scalar.U8), span)
        let wcb1 = try builder.pop_value(span)
        let is_wsc1 = try emit_is_ascii_ws(mut builder, wcb1, span)
        let word1_adv = builder.continuation(none, span)
        let gw1d_2 = builder.edge(p1_hdr)
        let gwa1 = builder.edge(word1_adv)
        builder.close(Terminator.Branch(is_wsc1.slot, take gw1d_2, take gwa1))
        builder.enter(word1_adv)
        let wa1_i = builder.values[base_vals]
        builder.emit(Operation.Integer(Scalar.Usize, 1u128), Scalar.Usize, span)
        let one1w = try builder.pop_value(span)
        builder.emit(Operation.Arithmetic(Arithmetic.Add, Scalar.Usize, wa1_i.slot, one1w.slot), Scalar.Usize, span)
        builder.values[base_vals] = try builder.pop_value(span)
        let bw1 = builder.edge(word1_hdr)
        builder.close(Terminator.Jump(take bw1))
    } else if kind == 2u8 {
        // lines: pass 1 count
        let zu0 = zero_u
        let zu1 = zero_u
        builder.values.push(zu0)
        builder.values.push(zu1)
        builder.values.push(hlen)
        builder.values.push(hay)
        let p1_hdr = builder.continuation(none, span)
        let go_p1 = builder.edge(p1_hdr)
        builder.values.truncate(base_vals)
        builder.close(Terminator.Jump(take go_p1))
        builder.enter(p1_hdr)
        let l1_i = builder.values[base_vals]
        let l1_cnt = builder.values[base_vals + 1usize]
        let l1_len = builder.values[base_vals + 2usize]
        builder.emit(Operation.Compare(Comparison.Less, Scalar.Usize, l1_i.slot, l1_len.slot), Scalar.Bool, span)
        let in_l1 = try builder.pop_value(span)
        let scan_l1 = builder.continuation(none, span)
        let go_sl1 = builder.edge(scan_l1)
        let go_al1 = builder.edge(alloc_blk)
        builder.close(Terminator.Branch(in_l1.slot, take go_sl1, take go_al1))
        builder.enter(scan_l1)
        builder.emit(Operation.Integer(Scalar.Usize, 1u128), Scalar.Usize, span)
        let one_l1 = try builder.pop_value(span)
        builder.emit(Operation.Arithmetic(Arithmetic.Add, Scalar.Usize, l1_cnt.slot, one_l1.slot), Scalar.Usize, span)
        builder.values[base_vals + 1usize] = try builder.pop_value(span)
        let nl1_hdr = builder.continuation(none, span)
        let gnl1 = builder.edge(nl1_hdr)
        builder.close(Terminator.Jump(take gnl1))
        builder.enter(nl1_hdr)
        let n1_i = builder.values[base_vals]
        let n1_len = builder.values[base_vals + 2usize]
        builder.emit(Operation.Compare(Comparison.Less, Scalar.Usize, n1_i.slot, n1_len.slot), Scalar.Bool, span)
        let nin1 = try builder.pop_value(span)
        let nl1_chk = builder.continuation(none, span)
        let gnc1 = builder.edge(nl1_chk)
        let gnd1 = builder.edge(p1_hdr)
        builder.close(Terminator.Branch(nin1.slot, take gnc1, take gnd1))
        builder.enter(nl1_chk)
        let nc1_i = builder.values[base_vals]
        let nc1_hay = builder.values[base_vals + 3usize]
        builder.emit_value(Operation.SliceIndex(nc1_hay.slot, nc1_i.slot, Scalar.Usize, DataType.Scalar(Scalar.U8), false), DataType.Scalar(Scalar.U8), span)
        let nb1 = try builder.pop_value(span)
        builder.emit(Operation.Integer(Scalar.U8, 0x0au128), Scalar.U8, span)
        let nl_byte = try builder.pop_value(span)
        builder.emit(Operation.Compare(Comparison.Equal, Scalar.U8, nb1.slot, nl_byte.slot), Scalar.Bool, span)
        let is_nl1 = try builder.pop_value(span)
        builder.emit(Operation.Integer(Scalar.Usize, 1u128), Scalar.Usize, span)
        let one_n1 = try builder.pop_value(span)
        builder.emit(Operation.Arithmetic(Arithmetic.Add, Scalar.Usize, nc1_i.slot, one_n1.slot), Scalar.Usize, span)
        builder.values[base_vals] = try builder.pop_value(span)
        let g_hit1 = builder.edge(p1_hdr)
        let g_cont1 = builder.edge(nl1_hdr)
        builder.close(Terminator.Branch(is_nl1.slot, take g_hit1, take g_cont1))
    } else {
        // split(pat): pass 1 count (works for both plen == 0 and plen > 0)
        builder.emit(Operation.Integer(Scalar.Usize, 0u128), Scalar.Usize, span)
        let z_sp = try builder.pop_value(span)
        builder.emit(Operation.Compare(Comparison.Equal, Scalar.Usize, plen.slot, z_sp.slot), Scalar.Bool, span)
        let empty_pat = try builder.pop_value(span)
        let ep_cnt_hdr = builder.continuation(none, span)
        let np_cnt_hdr = builder.continuation(none, span)
        let zu0 = zero_u
        let zu1 = zero_u
        let zu2 = zero_u
        let zu3 = zero_u
        let hlen2 = hlen
        let hay2 = hay
        builder.values.push(zu0)
        builder.values.push(zu1)
        builder.values.push(hlen)
        builder.values.push(hay)
        let go_ep1 = builder.edge(ep_cnt_hdr)
        builder.values.truncate(base_vals)
        builder.values.push(zu2)
        builder.values.push(zu3)
        builder.values.push(hlen2)
        builder.values.push(hay2)
        builder.values.push(pat_b)
        builder.values.push(plen)
        let go_np1 = builder.edge(np_cnt_hdr)
        builder.values.truncate(base_vals)
        builder.close(Terminator.Branch(empty_pat.slot, take go_ep1, take go_np1))
        // empty pattern count: 2 + number of UTF-8 scalar starts
        builder.enter(ep_cnt_hdr)
        let ep_i = builder.values[base_vals]
        let ep_cnt = builder.values[base_vals + 1usize]
        let ep_len = builder.values[base_vals + 2usize]
        let ep_hay = builder.values[base_vals + 3usize]
        builder.emit(Operation.Compare(Comparison.Less, Scalar.Usize, ep_i.slot, ep_len.slot), Scalar.Bool, span)
        let ep_in = try builder.pop_value(span)
        let ep_step = builder.continuation(none, span)
        let ep_fin = builder.continuation(none, span)
        let gep_s = builder.edge(ep_step)
        let gep_f = builder.edge(ep_fin)
        builder.close(Terminator.Branch(ep_in.slot, take gep_s, take gep_f))
        builder.enter(ep_step)
        builder.emit_value(Operation.SliceIndex(ep_hay.slot, ep_i.slot, Scalar.Usize, DataType.Scalar(Scalar.U8), false), DataType.Scalar(Scalar.U8), span)
        let eb = try builder.pop_value(span)
        builder.emit(Operation.Integer(Scalar.U8, 0xc0u128), Scalar.U8, span)
        let m_c0 = try builder.pop_value(span)
        builder.emit(Operation.Integer(Scalar.U8, 0x80u128), Scalar.U8, span)
        let m_80 = try builder.pop_value(span)
        builder.emit(Operation.Bitwise(Bitwise.And, Scalar.U8, eb.slot, m_c0.slot), Scalar.U8, span)
        let masked_b = try builder.pop_value(span)
        builder.emit(Operation.Compare(Comparison.NotEqual, Scalar.U8, masked_b.slot, m_80.slot), Scalar.Bool, span)
        let is_lead = try builder.pop_value(span)
        builder.emit(Operation.Cast(Scalar.Bool, Scalar.Usize, is_lead.slot), Scalar.Usize, span)
        let inc = try builder.pop_value(span)
        builder.emit(Operation.Arithmetic(Arithmetic.Add, Scalar.Usize, ep_cnt.slot, inc.slot), Scalar.Usize, span)
        builder.values[base_vals + 1usize] = try builder.pop_value(span)
        builder.emit(Operation.Integer(Scalar.Usize, 1u128), Scalar.Usize, span)
        let one_ep = try builder.pop_value(span)
        builder.emit(Operation.Arithmetic(Arithmetic.Add, Scalar.Usize, ep_i.slot, one_ep.slot), Scalar.Usize, span)
        builder.values[base_vals] = try builder.pop_value(span)
        let gep_back = builder.edge(ep_cnt_hdr)
        builder.close(Terminator.Jump(take gep_back))
        builder.enter(ep_fin)
        let ep_fcnt = builder.values[base_vals + 1usize]
        builder.emit(Operation.Integer(Scalar.Usize, 2u128), Scalar.Usize, span)
        let two_ep = try builder.pop_value(span)
        builder.emit(Operation.Arithmetic(Arithmetic.Add, Scalar.Usize, ep_fcnt.slot, two_ep.slot), Scalar.Usize, span)
        builder.values[base_vals + 1usize] = try builder.pop_value(span)
        let gep_alloc = builder.edge(alloc_blk)
        builder.close(Terminator.Jump(take gep_alloc))

        // non-empty pattern count
        builder.enter(np_cnt_hdr)
        let np_start = builder.values[base_vals]
        let np_cnt = builder.values[base_vals + 1usize]
        let np_hlen = builder.values[base_vals + 2usize]
        let np_plen = builder.values[base_vals + 5usize]
        builder.emit(Operation.Integer(Scalar.Usize, 1u128), Scalar.Usize, span)
        let one_np = try builder.pop_value(span)
        builder.emit(Operation.Arithmetic(Arithmetic.Add, Scalar.Usize, np_cnt.slot, one_np.slot), Scalar.Usize, span)
        builder.values[base_vals + 1usize] = try builder.pop_value(span)
        let np_search = builder.continuation(none, span)
        let gnp_s = builder.edge(np_search)
        builder.close(Terminator.Jump(take gnp_s))
        builder.enter(np_search)
        let ns_pos = builder.values[base_vals]
        let ns_hlen = builder.values[base_vals + 2usize]
        let ns_plen = builder.values[base_vals + 5usize]
        builder.emit(Operation.Arithmetic(Arithmetic.Add, Scalar.Usize, ns_pos.slot, ns_plen.slot), Scalar.Usize, span)
        let ns_end = try builder.pop_value(span)
        builder.emit(Operation.Compare(Comparison.LessEqual, Scalar.Usize, ns_end.slot, ns_hlen.slot), Scalar.Bool, span)
        let ns_fits = try builder.pop_value(span)
        let ns_cmp = builder.continuation(none, span)
        let gns_c = builder.edge(ns_cmp)
        builder.values.truncate(base_vals + 4usize)
        let gns_a = builder.edge(alloc_blk)
        builder.close(Terminator.Branch(ns_fits.slot, take gns_c, take gns_a))
        builder.enter(ns_cmp)
        let zu_ns = zero_u
        builder.values.push(zu_ns)
        let ns_inner = builder.continuation(none, span)
        let gns_i = builder.edge(ns_inner)
        builder.close(Terminator.Jump(take gns_i))
        builder.enter(ns_inner)
        let ni_pos = builder.values[base_vals]
        let ni_hay = builder.values[base_vals + 3usize]
        let ni_pat = builder.values[base_vals + 4usize]
        let ni_plen = builder.values[base_vals + 5usize]
        let ni_j = builder.values[base_vals + 6usize]
        builder.emit(Operation.Compare(Comparison.Less, Scalar.Usize, ni_j.slot, ni_plen.slot), Scalar.Bool, span)
        let ni_more = try builder.pop_value(span)
        let ni_byte = builder.continuation(none, span)
        let ni_hit = builder.continuation(none, span)
        let gni_b = builder.edge(ni_byte)
        let gni_h = builder.edge(ni_hit)
        builder.close(Terminator.Branch(ni_more.slot, take gni_b, take gni_h))
        builder.enter(ni_byte)
        builder.emit(Operation.Arithmetic(Arithmetic.Add, Scalar.Usize, ni_pos.slot, ni_j.slot), Scalar.Usize, span)
        let nh_idx = try builder.pop_value(span)
        builder.emit_value(Operation.SliceIndex(ni_hay.slot, nh_idx.slot, Scalar.Usize, DataType.Scalar(Scalar.U8), false), DataType.Scalar(Scalar.U8), span)
        let nhb = try builder.pop_value(span)
        builder.emit_value(Operation.SliceIndex(ni_pat.slot, ni_j.slot, Scalar.Usize, DataType.Scalar(Scalar.U8), false), DataType.Scalar(Scalar.U8), span)
        let npb = try builder.pop_value(span)
        builder.emit(Operation.Compare(Comparison.Equal, Scalar.U8, nhb.slot, npb.slot), Scalar.Bool, span)
        let nb_eq = try builder.pop_value(span)
        let ni_adv_j = builder.continuation(none, span)
        let ni_adv_p = builder.continuation(none, span)
        let gn_j = builder.edge(ni_adv_j)
        let gn_p = builder.edge(ni_adv_p)
        builder.close(Terminator.Branch(nb_eq.slot, take gn_j, take gn_p))
        builder.enter(ni_adv_j)
        builder.emit(Operation.Integer(Scalar.Usize, 1u128), Scalar.Usize, span)
        let o_nj = try builder.pop_value(span)
        builder.emit(Operation.Arithmetic(Arithmetic.Add, Scalar.Usize, ni_j.slot, o_nj.slot), Scalar.Usize, span)
        builder.values[base_vals + 6usize] = try builder.pop_value(span)
        let g_back_j = builder.edge(ns_inner)
        builder.close(Terminator.Jump(take g_back_j))
        builder.enter(ni_adv_p)
        builder.emit(Operation.Integer(Scalar.Usize, 1u128), Scalar.Usize, span)
        let o_np = try builder.pop_value(span)
        builder.emit(Operation.Arithmetic(Arithmetic.Add, Scalar.Usize, ni_pos.slot, o_np.slot), Scalar.Usize, span)
        builder.values[base_vals] = try builder.pop_value(span)
        builder.values.truncate(base_vals + 6usize)
        let g_back_p = builder.edge(np_search)
        builder.close(Terminator.Jump(take g_back_p))
        builder.enter(ni_hit)
        builder.emit(Operation.Arithmetic(Arithmetic.Add, Scalar.Usize, ni_pos.slot, ni_plen.slot), Scalar.Usize, span)
        builder.values[base_vals] = try builder.pop_value(span)
        builder.values.truncate(base_vals + 6usize)
        let g_back_cnt = builder.edge(np_cnt_hdr)
        builder.close(Terminator.Jump(take g_back_cnt))
    }

    // alloc_blk receives [pos, count, hlen, hay]
    builder.enter(alloc_blk)
    let total_cnt = builder.values[base_vals + 1usize]
    let al_hlen = builder.values[base_vals + 2usize]
    let al_hay = builder.values[base_vals + 3usize]
    builder.emit(Operation.Integer(Scalar.Usize, 0u128), Scalar.Usize, span)
    let z_chk = try builder.pop_value(span)
    builder.emit(Operation.Compare(Comparison.Equal, Scalar.Usize, total_cnt.slot, z_chk.slot), Scalar.Bool, span)
    let is_empty_res = try builder.pop_value(span)
    let fill_blk = builder.continuation(none, span)
    builder.values.truncate(base_vals)
    let go_empty = builder.edge(empty_blk)
    builder.values.push(total_cnt)
    builder.values.push(al_hlen)
    builder.values.push(al_hay)
    let go_fill = builder.edge(fill_blk)
    builder.values.truncate(base_vals)
    builder.close(Terminator.Branch(is_empty_res.slot, take go_empty, take go_fill))

    builder.enter(empty_blk)
    let text_ptr_thin = mettle_types.ThinPointer(PointerAccess.Read, Pointee.Scalar(Scalar.U8))
    builder.emit_value(Operation.NullPointer(text_ptr_thin), DataType.Pointer(text_ptr_thin), span)
    let np_e = try builder.pop_value(span)
    builder.emit(Operation.Integer(Scalar.Usize, 0u128), Scalar.Usize, span)
    let z_e = try builder.pop_value(span)
    builder.emit_value(Operation.Ext(ExtOp.make(8u8, slice_ty, np_e.slot, z_e.slot)), slice_ty, span)
    let j_empty = builder.edge(done)
    builder.close(Terminator.Jump(take j_empty))

    // fill_blk receives [total_cnt, hlen, hay]
    builder.enter(fill_blk)
    let f_cnt = builder.values[base_vals]
    let f_hlen = builder.values[base_vals + 1usize]
    let f_hay = builder.values[base_vals + 2usize]
    builder.values.truncate(base_vals)
    builder.emit(Operation.Integer(Scalar.Usize, 16u128), Scalar.Usize, span)
    let elem_sz = try builder.pop_value(span)
    builder.emit(Operation.Arithmetic(Arithmetic.Multiply, Scalar.Usize, f_cnt.slot, elem_sz.slot), Scalar.Usize, span)
    let alloc_bytes = try builder.pop_value(span)
    let alloc_sig = read checked[alloc_fn.module_index].functions[alloc_fn.index]
    let raw_buf = if alloc_sig.parameters.len() == 2usize {
        builder.emit(Operation.Integer(Scalar.Usize, 8u128), Scalar.Usize, span)
        let align_v = try builder.pop_value(span)
        builder.emit_value(Operation.Call(alloc_fn, alloc.vec.from_array([alloc_bytes.slot, align_v.slot])), alloc_sig.result, span)
        try builder.pop_value(span)
    } else {
        builder.emit_value(Operation.Call(alloc_fn, alloc.vec.from_array([alloc_bytes.slot])), alloc_sig.result, span)
        try builder.pop_value(span)
    }
    let mut_ptr_ty = DataType.Pointer(mettle_types.ThinPointer(PointerAccess.Mut, Pointee.Scalar(Scalar.U8)))
    let arr_ptr = if raw_buf.value_type.is(mut_ptr_ty) { raw_buf } else {
        builder.emit_value(Operation.Ext(ExtOp.make(3u8, mut_ptr_ty, raw_buf.slot)), mut_ptr_ty, span)
        try builder.pop_value(span)
    }
    let finish_fill = builder.continuation(none, span)
    builder.emit(Operation.Integer(Scalar.Usize, 0u128), Scalar.Usize, span)
    let z_f = try builder.pop_value(span)
    if kind == 1u8 {
        let zf0 = z_f
        let zf1 = z_f
        builder.values.push(zf0)
        builder.values.push(zf1)
        builder.values.push(f_hlen)
        builder.values.push(f_hay)
        builder.values.push(arr_ptr)
        builder.values.push(f_cnt)
        let p2_hdr = builder.continuation(none, span)
        let go_p2 = builder.edge(p2_hdr)
        builder.values.truncate(base_vals)
        builder.close(Terminator.Jump(take go_p2))
        builder.enter(p2_hdr)
        let s2_i = builder.values[base_vals]
        let s2_idx = builder.values[base_vals + 1usize]
        let s2_len = builder.values[base_vals + 2usize]
        let s2_hay = builder.values[base_vals + 3usize]
        let s2_buf = builder.values[base_vals + 4usize]
        let s2_cnt = builder.values[base_vals + 5usize]
        builder.emit(Operation.Compare(Comparison.Less, Scalar.Usize, s2_i.slot, s2_len.slot), Scalar.Bool, span)
        let in2 = try builder.pop_value(span)
        let ws2_chk = builder.continuation(none, span)
        let p2_word = builder.continuation(none, span)
        let go_ws2 = builder.edge(ws2_chk)
        let s2_buf2 = s2_buf
        let s2_cnt2 = s2_cnt
        builder.values.truncate(base_vals)
        builder.values.push(s2_buf)
        builder.values.push(s2_cnt)
        let go_fin2 = builder.edge(finish_fill)
        builder.values.truncate(base_vals)
        builder.values.push(s2_i)
        builder.values.push(s2_idx)
        builder.values.push(s2_len)
        builder.values.push(s2_hay)
        builder.values.push(s2_buf2)
        builder.values.push(s2_cnt2)
        builder.close(Terminator.Branch(in2.slot, take go_ws2, take go_fin2))
        builder.enter(ws2_chk)
        let w2_i = builder.values[base_vals]
        let w2_hay = builder.values[base_vals + 3usize]
        builder.emit_value(Operation.SliceIndex(w2_hay.slot, w2_i.slot, Scalar.Usize, DataType.Scalar(Scalar.U8), false), DataType.Scalar(Scalar.U8), span)
        let wb2 = try builder.pop_value(span)
        let is_ws2 = try emit_is_ascii_ws(mut builder, wb2, span)
        let ws2_adv = builder.continuation(none, span)
        let go_wsa2 = builder.edge(ws2_adv)
        let go_word2 = builder.edge(p2_word)
        builder.close(Terminator.Branch(is_ws2.slot, take go_wsa2, take go_word2))
        builder.enter(ws2_adv)
        let a2_i = builder.values[base_vals]
        builder.emit(Operation.Integer(Scalar.Usize, 1u128), Scalar.Usize, span)
        let one2 = try builder.pop_value(span)
        builder.emit(Operation.Arithmetic(Arithmetic.Add, Scalar.Usize, a2_i.slot, one2.slot), Scalar.Usize, span)
        builder.values[base_vals] = try builder.pop_value(span)
        let b_p2 = builder.edge(p2_hdr)
        builder.close(Terminator.Jump(take b_p2))
        builder.enter(p2_word)
        let word_start = builder.values[base_vals]
        builder.values.push(word_start)
        let word2_hdr = builder.continuation(none, span)
        let gw2 = builder.edge(word2_hdr)
        builder.close(Terminator.Jump(take gw2))
        builder.enter(word2_hdr)
        let wh2_i = builder.values[base_vals]
        let wh2_len = builder.values[base_vals + 2usize]
        builder.emit(Operation.Compare(Comparison.Less, Scalar.Usize, wh2_i.slot, wh2_len.slot), Scalar.Bool, span)
        let win2 = try builder.pop_value(span)
        let word2_chk = builder.continuation(none, span)
        let word2_emit = builder.continuation(none, span)
        let gw2c = builder.edge(word2_chk)
        let gw2e = builder.edge(word2_emit)
        builder.close(Terminator.Branch(win2.slot, take gw2c, take gw2e))
        builder.enter(word2_chk)
        let wc2_i = builder.values[base_vals]
        let wc2_hay = builder.values[base_vals + 3usize]
        builder.emit_value(Operation.SliceIndex(wc2_hay.slot, wc2_i.slot, Scalar.Usize, DataType.Scalar(Scalar.U8), false), DataType.Scalar(Scalar.U8), span)
        let wcb2 = try builder.pop_value(span)
        let is_wsc2 = try emit_is_ascii_ws(mut builder, wcb2, span)
        let word2_adv = builder.continuation(none, span)
        let gw2e_2 = builder.edge(word2_emit)
        let gwa2 = builder.edge(word2_adv)
        builder.close(Terminator.Branch(is_wsc2.slot, take gw2e_2, take gwa2))
        builder.enter(word2_adv)
        let wa2_i = builder.values[base_vals]
        builder.emit(Operation.Integer(Scalar.Usize, 1u128), Scalar.Usize, span)
        let one2w = try builder.pop_value(span)
        builder.emit(Operation.Arithmetic(Arithmetic.Add, Scalar.Usize, wa2_i.slot, one2w.slot), Scalar.Usize, span)
        builder.values[base_vals] = try builder.pop_value(span)
        let bw2 = builder.edge(word2_hdr)
        builder.close(Terminator.Jump(take bw2))
        builder.enter(word2_emit)
        let we_end = builder.values[base_vals]
        let we_idx = builder.values[base_vals + 1usize]
        let we_hay = builder.values[base_vals + 3usize]
        let we_buf = builder.values[base_vals + 4usize]
        let we_start = builder.values[base_vals + 6usize]
        try store_text_slice_part(mut builder, we_buf, we_idx, we_hay, we_start, we_end, span)
        builder.emit(Operation.Integer(Scalar.Usize, 1u128), Scalar.Usize, span)
        let one2i = try builder.pop_value(span)
        builder.emit(Operation.Arithmetic(Arithmetic.Add, Scalar.Usize, we_idx.slot, one2i.slot), Scalar.Usize, span)
        builder.values[base_vals + 1usize] = try builder.pop_value(span)
        builder.values.truncate(base_vals + 6usize)
        let b_next2 = builder.edge(p2_hdr)
        builder.close(Terminator.Jump(take b_next2))
    } else if kind == 2u8 {
        let zf0 = z_f
        let zf1 = z_f
        builder.values.push(zf0)
        builder.values.push(zf1)
        builder.values.push(f_hlen)
        builder.values.push(f_hay)
        builder.values.push(arr_ptr)
        builder.values.push(f_cnt)
        let p2_hdr = builder.continuation(none, span)
        let go_p2 = builder.edge(p2_hdr)
        builder.values.truncate(base_vals)
        builder.close(Terminator.Jump(take go_p2))
        builder.enter(p2_hdr)
        let l2_i = builder.values[base_vals]
        let l2_idx = builder.values[base_vals + 1usize]
        let l2_len = builder.values[base_vals + 2usize]
        let l2_hay = builder.values[base_vals + 3usize]
        let l2_buf = builder.values[base_vals + 4usize]
        let l2_cnt = builder.values[base_vals + 5usize]
        builder.emit(Operation.Compare(Comparison.Less, Scalar.Usize, l2_i.slot, l2_len.slot), Scalar.Bool, span)
        let in_l2 = try builder.pop_value(span)
        let scan_l2 = builder.continuation(none, span)
        let go_sl2 = builder.edge(scan_l2)
        let l2_buf2 = l2_buf
        let l2_cnt2 = l2_cnt
        builder.values.truncate(base_vals)
        builder.values.push(l2_buf)
        builder.values.push(l2_cnt)
        let go_fl2 = builder.edge(finish_fill)
        builder.values.truncate(base_vals)
        builder.values.push(l2_i)
        builder.values.push(l2_idx)
        builder.values.push(l2_len)
        builder.values.push(l2_hay)
        builder.values.push(l2_buf2)
        builder.values.push(l2_cnt2)
        builder.close(Terminator.Branch(in_l2.slot, take go_sl2, take go_fl2))
        builder.enter(scan_l2)
        let line_start = builder.values[base_vals]
        builder.values.push(line_start)
        let nl2_hdr = builder.continuation(none, span)
        let gnl2 = builder.edge(nl2_hdr)
        builder.close(Terminator.Jump(take gnl2))
        builder.enter(nl2_hdr)
        let n2_i = builder.values[base_vals]
        let n2_len = builder.values[base_vals + 2usize]
        builder.emit(Operation.Compare(Comparison.Less, Scalar.Usize, n2_i.slot, n2_len.slot), Scalar.Bool, span)
        let nin2 = try builder.pop_value(span)
        let nl2_chk = builder.continuation(none, span)
        let nl2_eof = builder.continuation(none, span)
        let gnc2 = builder.edge(nl2_chk)
        let gne2 = builder.edge(nl2_eof)
        builder.close(Terminator.Branch(nin2.slot, take gnc2, take gne2))
        builder.enter(nl2_chk)
        let nc2_i = builder.values[base_vals]
        let nc2_idx = builder.values[base_vals + 1usize]
        let nc2_hay = builder.values[base_vals + 3usize]
        let nc2_buf = builder.values[base_vals + 4usize]
        let nc2_start = builder.values[base_vals + 6usize]
        builder.emit_value(Operation.SliceIndex(nc2_hay.slot, nc2_i.slot, Scalar.Usize, DataType.Scalar(Scalar.U8), false), DataType.Scalar(Scalar.U8), span)
        let nb2 = try builder.pop_value(span)
        builder.emit(Operation.Integer(Scalar.U8, 0x0au128), Scalar.U8, span)
        let nl_b2 = try builder.pop_value(span)
        builder.emit(Operation.Compare(Comparison.Equal, Scalar.U8, nb2.slot, nl_b2.slot), Scalar.Bool, span)
        let is_nl2 = try builder.pop_value(span)
        let nl2_hit = builder.continuation(none, span)
        let nl2_adv = builder.continuation(none, span)
        let g_hit2 = builder.edge(nl2_hit)
        let g_adv2 = builder.edge(nl2_adv)
        builder.close(Terminator.Branch(is_nl2.slot, take g_hit2, take g_adv2))
        builder.enter(nl2_adv)
        builder.emit(Operation.Integer(Scalar.Usize, 1u128), Scalar.Usize, span)
        let one_n2a = try builder.pop_value(span)
        builder.emit(Operation.Arithmetic(Arithmetic.Add, Scalar.Usize, nc2_i.slot, one_n2a.slot), Scalar.Usize, span)
        builder.values[base_vals] = try builder.pop_value(span)
        let g_back_nl2 = builder.edge(nl2_hdr)
        builder.close(Terminator.Jump(take g_back_nl2))
        builder.enter(nl2_hit)
        let nc2_i_slot = nc2_i.slot
        let nc2_i2 = nc2_i
        let nc2_i3 = nc2_i
        builder.emit(Operation.Compare(Comparison.Greater, Scalar.Usize, nc2_i_slot, nc2_start.slot), Scalar.Bool, span)
        let has_prev = try builder.pop_value(span)
        let chk_cr = builder.continuation(none, span)
        let emit_nl_l = builder.continuation(none, span)
        let g_cr = builder.edge(chk_cr)
        builder.values.push(nc2_i)
        let g_enl = builder.edge(emit_nl_l)
        builder.values.truncate(base_vals + 7usize)
        builder.close(Terminator.Branch(has_prev.slot, take g_cr, take g_enl))
        builder.enter(chk_cr)
        builder.emit(Operation.Integer(Scalar.Usize, 1u128), Scalar.Usize, span)
        let one_cr = try builder.pop_value(span)
        builder.emit(Operation.Arithmetic(Arithmetic.Subtract, Scalar.Usize, nc2_i_slot, one_cr.slot), Scalar.Usize, span)
        let prev_i = try builder.pop_value(span)
        builder.emit_value(Operation.SliceIndex(nc2_hay.slot, prev_i.slot, Scalar.Usize, DataType.Scalar(Scalar.U8), false), DataType.Scalar(Scalar.U8), span)
        let pb = try builder.pop_value(span)
        builder.emit(Operation.Integer(Scalar.U8, 0x0du128), Scalar.U8, span)
        let cr_b = try builder.pop_value(span)
        builder.emit(Operation.Compare(Comparison.Equal, Scalar.U8, pb.slot, cr_b.slot), Scalar.Bool, span)
        let is_cr = try builder.pop_value(span)
        let cr_yes = builder.continuation(none, span)
        builder.values.push(prev_i)
        let g_cry = builder.edge(cr_yes)
        builder.values.truncate(base_vals + 7usize)
        builder.values.push(nc2_i2)
        let g_crn = builder.edge(emit_nl_l)
        builder.values.truncate(base_vals + 7usize)
        builder.close(Terminator.Branch(is_cr.slot, take g_cry, take g_crn))
        builder.enter(cr_yes)
        let g_cry2 = builder.edge(emit_nl_l)
        builder.close(Terminator.Jump(take g_cry2))
        builder.enter(emit_nl_l)
        let line_end_nl = builder.values[base_vals + 7usize]
        try store_text_slice_part(mut builder, nc2_buf, nc2_idx, nc2_hay, nc2_start, line_end_nl, span)
        builder.emit(Operation.Integer(Scalar.Usize, 1u128), Scalar.Usize, span)
        let one_nl_i = try builder.pop_value(span)
        builder.emit(Operation.Arithmetic(Arithmetic.Add, Scalar.Usize, nc2_i_slot, one_nl_i.slot), Scalar.Usize, span)
        builder.values[base_vals] = try builder.pop_value(span)
        builder.emit(Operation.Arithmetic(Arithmetic.Add, Scalar.Usize, nc2_idx.slot, one_nl_i.slot), Scalar.Usize, span)
        builder.values[base_vals + 1usize] = try builder.pop_value(span)
        builder.values.truncate(base_vals + 6usize)
        let g_next_l2 = builder.edge(p2_hdr)
        builder.close(Terminator.Jump(take g_next_l2))
        builder.enter(nl2_eof)
        let eof_end = builder.values[base_vals]
        let eof_idx = builder.values[base_vals + 1usize]
        let eof_hay = builder.values[base_vals + 3usize]
        let eof_buf = builder.values[base_vals + 4usize]
        let eof_start = builder.values[base_vals + 6usize]
        try store_text_slice_part(mut builder, eof_buf, eof_idx, eof_hay, eof_start, eof_end, span)
        builder.emit(Operation.Integer(Scalar.Usize, 1u128), Scalar.Usize, span)
        let one_eof = try builder.pop_value(span)
        builder.emit(Operation.Arithmetic(Arithmetic.Add, Scalar.Usize, eof_idx.slot, one_eof.slot), Scalar.Usize, span)
        builder.values[base_vals + 1usize] = try builder.pop_value(span)
        builder.values.truncate(base_vals + 6usize)
        let g_eof_l2 = builder.edge(p2_hdr)
        builder.close(Terminator.Jump(take g_eof_l2))
    } else {
        // split(pat): pass 2 fill
        builder.emit(Operation.Integer(Scalar.Usize, 0u128), Scalar.Usize, span)
        let z_sp2 = try builder.pop_value(span)
        builder.emit(Operation.Compare(Comparison.Equal, Scalar.Usize, plen_slot, z_sp2.slot), Scalar.Bool, span)
        let empty_pat2 = try builder.pop_value(span)
        let ep_f_hdr = builder.continuation(none, span)
        let np_f_hdr = builder.continuation(none, span)
        let arr_p0 = arr_ptr
        let zf_0 = z_f
        let zf_1 = z_f
        let zf_2 = z_f
        let f_hay0 = f_hay
        try store_text_slice_part(mut builder, arr_p0, zf_0, f_hay0, zf_1, zf_2, span)
        builder.emit(Operation.Integer(Scalar.Usize, 1u128), Scalar.Usize, span)
        let one_ep2 = try builder.pop_value(span)
        let zf_3 = z_f
        let zf_4 = z_f
        let zf_5 = z_f
        let f_hlen2 = f_hlen
        let f_hay2 = f_hay
        let arr_ptr2 = arr_ptr
        let f_cnt2 = f_cnt
        builder.values.push(zf_3)
        builder.values.push(one_ep2)
        builder.values.push(f_hlen)
        builder.values.push(f_hay)
        builder.values.push(arr_ptr)
        builder.values.push(f_cnt)
        let go_ep2 = builder.edge(ep_f_hdr)
        builder.values.truncate(base_vals)
        builder.values.push(zf_4)
        builder.values.push(zf_5)
        builder.values.push(f_hlen2)
        builder.values.push(f_hay2)
        builder.values.push(arr_ptr2)
        builder.values.push(f_cnt2)
        builder.values.push(pat_b2)
        builder.values.push(plen2)
        let go_np2 = builder.edge(np_f_hdr)
        builder.values.truncate(base_vals)
        builder.close(Terminator.Branch(empty_pat2.slot, take go_ep2, take go_np2))

        builder.enter(ep_f_hdr)
        let ef_i = builder.values[base_vals]
        let ef_idx = builder.values[base_vals + 1usize]
        let ef_len = builder.values[base_vals + 2usize]
        let ef_hay = builder.values[base_vals + 3usize]
        let ef_buf = builder.values[base_vals + 4usize]
        let ef_cnt = builder.values[base_vals + 5usize]
        builder.emit(Operation.Compare(Comparison.Less, Scalar.Usize, ef_i.slot, ef_len.slot), Scalar.Bool, span)
        let ef_in = try builder.pop_value(span)
        let ef_step = builder.continuation(none, span)
        let ef_tail = builder.continuation(none, span)
        let gef_s = builder.edge(ef_step)
        let gef_t = builder.edge(ef_tail)
        builder.close(Terminator.Branch(ef_in.slot, take gef_s, take gef_t))
        builder.enter(ef_step)
        builder.emit(Operation.Integer(Scalar.Usize, 1u128), Scalar.Usize, span)
        let one_ef = try builder.pop_value(span)
        builder.emit(Operation.Arithmetic(Arithmetic.Add, Scalar.Usize, ef_i.slot, one_ef.slot), Scalar.Usize, span)
        let ef_next0 = try builder.pop_value(span)
        builder.values.push(ef_next0)
        let ef_char_hdr = builder.continuation(none, span)
        let g_ech = builder.edge(ef_char_hdr)
        builder.close(Terminator.Jump(take g_ech))
        builder.enter(ef_char_hdr)
        let ec_end = builder.values[base_vals + 6usize]
        builder.emit(Operation.Compare(Comparison.Less, Scalar.Usize, ec_end.slot, ef_len.slot), Scalar.Bool, span)
        let ec_in = try builder.pop_value(span)
        let ec_chk = builder.continuation(none, span)
        let ec_emit = builder.continuation(none, span)
        let g_ec_c = builder.edge(ec_chk)
        let g_ec_e = builder.edge(ec_emit)
        builder.close(Terminator.Branch(ec_in.slot, take g_ec_c, take g_ec_e))
        builder.enter(ec_chk)
        builder.emit_value(Operation.SliceIndex(ef_hay.slot, ec_end.slot, Scalar.Usize, DataType.Scalar(Scalar.U8), false), DataType.Scalar(Scalar.U8), span)
        let ecb = try builder.pop_value(span)
        builder.emit(Operation.Integer(Scalar.U8, 0xc0u128), Scalar.U8, span)
        let mc0 = try builder.pop_value(span)
        builder.emit(Operation.Integer(Scalar.U8, 0x80u128), Scalar.U8, span)
        let m80 = try builder.pop_value(span)
        builder.emit(Operation.Bitwise(Bitwise.And, Scalar.U8, ecb.slot, mc0.slot), Scalar.U8, span)
        let emask = try builder.pop_value(span)
        builder.emit(Operation.Compare(Comparison.Equal, Scalar.U8, emask.slot, m80.slot), Scalar.Bool, span)
        let is_cont = try builder.pop_value(span)
        let ec_adv = builder.continuation(none, span)
        let g_ec_e2 = builder.edge(ec_emit)
        let g_eca = builder.edge(ec_adv)
        builder.close(Terminator.Branch(is_cont.slot, take g_eca, take g_ec_e2))
        builder.enter(ec_adv)
        builder.emit(Operation.Integer(Scalar.Usize, 1u128), Scalar.Usize, span)
        let one_eca = try builder.pop_value(span)
        builder.emit(Operation.Arithmetic(Arithmetic.Add, Scalar.Usize, ec_end.slot, one_eca.slot), Scalar.Usize, span)
        builder.values[base_vals + 6usize] = try builder.pop_value(span)
        let g_ec_back = builder.edge(ef_char_hdr)
        builder.close(Terminator.Jump(take g_ec_back))
        builder.enter(ec_emit)
        try store_text_slice_part(mut builder, ef_buf, ef_idx, ef_hay, ef_i, ec_end, span)
        builder.values[base_vals] = ec_end
        builder.emit(Operation.Integer(Scalar.Usize, 1u128), Scalar.Usize, span)
        let one_eci = try builder.pop_value(span)
        builder.emit(Operation.Arithmetic(Arithmetic.Add, Scalar.Usize, ef_idx.slot, one_eci.slot), Scalar.Usize, span)
        builder.values[base_vals + 1usize] = try builder.pop_value(span)
        builder.values.truncate(base_vals + 6usize)
        let g_ep_back = builder.edge(ep_f_hdr)
        builder.close(Terminator.Jump(take g_ep_back))
        builder.enter(ef_tail)
        builder.emit(Operation.Integer(Scalar.Usize, 0u128), Scalar.Usize, span)
        let z_eft = try builder.pop_value(span)
        try store_text_slice_part(mut builder, ef_buf, ef_idx, ef_hay, z_eft, z_eft, span)
        builder.values.truncate(base_vals)
        builder.values.push(ef_buf)
        builder.values.push(ef_cnt)
        let g_ef_fin = builder.edge(finish_fill)
        builder.close(Terminator.Jump(take g_ef_fin))

        // non-empty pattern fill: [start, idx, hlen, hay, buf, cnt, pat, plen]
        builder.enter(np_f_hdr)
        let nf_start = builder.values[base_vals]
        builder.values.push(nf_start)
        let nf_search = builder.continuation(none, span)
        let g_nfs = builder.edge(nf_search)
        builder.close(Terminator.Jump(take g_nfs))
        builder.enter(nf_search)
        let n2_start = builder.values[base_vals]
        let n2_idx = builder.values[base_vals + 1usize]
        let n2_hlen = builder.values[base_vals + 2usize]
        let n2_hay = builder.values[base_vals + 3usize]
        let n2_buf = builder.values[base_vals + 4usize]
        let n2_cnt = builder.values[base_vals + 5usize]
        let n2_plen = builder.values[base_vals + 7usize]
        let n2_pos = builder.values[base_vals + 8usize]
        builder.emit(Operation.Arithmetic(Arithmetic.Add, Scalar.Usize, n2_pos.slot, n2_plen.slot), Scalar.Usize, span)
        let n2_end = try builder.pop_value(span)
        builder.emit(Operation.Compare(Comparison.LessEqual, Scalar.Usize, n2_end.slot, n2_hlen.slot), Scalar.Bool, span)
        let n2_fits = try builder.pop_value(span)
        let n2_cmp = builder.continuation(none, span)
        let n2_eof = builder.continuation(none, span)
        let gn2_c = builder.edge(n2_cmp)
        let gn2_e = builder.edge(n2_eof)
        builder.close(Terminator.Branch(n2_fits.slot, take gn2_c, take gn2_e))
        builder.enter(n2_cmp)
        builder.emit(Operation.Integer(Scalar.Usize, 0u128), Scalar.Usize, span)
        let z_n2 = try builder.pop_value(span)
        builder.values.push(z_n2)
        let n2_inner = builder.continuation(none, span)
        let gn2_i = builder.edge(n2_inner)
        builder.close(Terminator.Jump(take gn2_i))
        builder.enter(n2_inner)
        let n2i_start = builder.values[base_vals]
        let n2i_idx = builder.values[base_vals + 1usize]
        let n2i_hay = builder.values[base_vals + 3usize]
        let n2i_buf = builder.values[base_vals + 4usize]
        let n2i_pat = builder.values[base_vals + 6usize]
        let n2i_plen = builder.values[base_vals + 7usize]
        let n2i_pos = builder.values[base_vals + 8usize]
        let n2i_j = builder.values[base_vals + 9usize]
        builder.emit(Operation.Compare(Comparison.Less, Scalar.Usize, n2i_j.slot, n2i_plen.slot), Scalar.Bool, span)
        let n2i_more = try builder.pop_value(span)
        let n2i_byte = builder.continuation(none, span)
        let n2i_hit = builder.continuation(none, span)
        let gn2i_b = builder.edge(n2i_byte)
        let gn2i_h = builder.edge(n2i_hit)
        builder.close(Terminator.Branch(n2i_more.slot, take gn2i_b, take gn2i_h))
        builder.enter(n2i_byte)
        builder.emit(Operation.Arithmetic(Arithmetic.Add, Scalar.Usize, n2i_pos.slot, n2i_j.slot), Scalar.Usize, span)
        let n2h_idx = try builder.pop_value(span)
        builder.emit_value(Operation.SliceIndex(n2i_hay.slot, n2h_idx.slot, Scalar.Usize, DataType.Scalar(Scalar.U8), false), DataType.Scalar(Scalar.U8), span)
        let n2hb = try builder.pop_value(span)
        builder.emit_value(Operation.SliceIndex(n2i_pat.slot, n2i_j.slot, Scalar.Usize, DataType.Scalar(Scalar.U8), false), DataType.Scalar(Scalar.U8), span)
        let n2pb = try builder.pop_value(span)
        builder.emit(Operation.Compare(Comparison.Equal, Scalar.U8, n2hb.slot, n2pb.slot), Scalar.Bool, span)
        let n2b_eq = try builder.pop_value(span)
        let n2i_adv_j = builder.continuation(none, span)
        let n2i_adv_p = builder.continuation(none, span)
        let gn2_j = builder.edge(n2i_adv_j)
        let gn2_p = builder.edge(n2i_adv_p)
        builder.close(Terminator.Branch(n2b_eq.slot, take gn2_j, take gn2_p))
        builder.enter(n2i_adv_j)
        builder.emit(Operation.Integer(Scalar.Usize, 1u128), Scalar.Usize, span)
        let o_n2j = try builder.pop_value(span)
        builder.emit(Operation.Arithmetic(Arithmetic.Add, Scalar.Usize, n2i_j.slot, o_n2j.slot), Scalar.Usize, span)
        builder.values[base_vals + 9usize] = try builder.pop_value(span)
        let gn2_back_j = builder.edge(n2_inner)
        builder.close(Terminator.Jump(take gn2_back_j))
        builder.enter(n2i_adv_p)
        builder.emit(Operation.Integer(Scalar.Usize, 1u128), Scalar.Usize, span)
        let o_n2p = try builder.pop_value(span)
        builder.emit(Operation.Arithmetic(Arithmetic.Add, Scalar.Usize, n2i_pos.slot, o_n2p.slot), Scalar.Usize, span)
        builder.values[base_vals + 8usize] = try builder.pop_value(span)
        builder.values.truncate(base_vals + 9usize)
        let gn2_back_p = builder.edge(nf_search)
        builder.close(Terminator.Jump(take gn2_back_p))
        builder.enter(n2i_hit)
        try store_text_slice_part(mut builder, n2i_buf, n2i_idx, n2i_hay, n2i_start, n2i_pos, span)
        builder.emit(Operation.Arithmetic(Arithmetic.Add, Scalar.Usize, n2i_pos.slot, n2i_plen.slot), Scalar.Usize, span)
        builder.values[base_vals] = try builder.pop_value(span)
        builder.emit(Operation.Integer(Scalar.Usize, 1u128), Scalar.Usize, span)
        let o_n2i = try builder.pop_value(span)
        builder.emit(Operation.Arithmetic(Arithmetic.Add, Scalar.Usize, n2i_idx.slot, o_n2i.slot), Scalar.Usize, span)
        builder.values[base_vals + 1usize] = try builder.pop_value(span)
        builder.values.truncate(base_vals + 8usize)
        let gn2_next = builder.edge(np_f_hdr)
        builder.close(Terminator.Jump(take gn2_next))
        builder.enter(n2_eof)
        try store_text_slice_part(mut builder, n2_buf, n2_idx, n2_hay, n2_start, n2_hlen, span)
        builder.values.truncate(base_vals)
        builder.values.push(n2_buf)
        builder.values.push(n2_cnt)
        let g_np2_fin = builder.edge(finish_fill)
        builder.close(Terminator.Jump(take g_np2_fin))
    }

    builder.enter(finish_fill)
    let fin_cnt = try builder.pop_value(span)
    let fin_buf = try builder.pop_value(span)
    builder.emit_value(Operation.Ext(ExtOp.make(8u8, slice_ty, fin_buf.slot, fin_cnt.slot)), slice_ty, span)
    let j_done = builder.edge(done)
    builder.close(Terminator.Jump(take j_done))
    builder.enter(done)
}

fn lower_text_iter_next(mut builder: Builder, read source: SourceFile, read parsed: Parsed, read checked: List<CheckedModule>,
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
        if lv.value_type.stored_type().is_present() {
            place_opt = present(lv)
            cur_val = present(try builder.load(lv, span))
        } else {
            cur_val = present(lv)
        }
    } else if let present(p_idx) = param_opt {
        let pv = try parameter_value(mut builder, expressions, signature, p_idx, span)
        if pv.value_type.stored_type().is_present() || (if let DataType.Pointer(_) = pv.value_type { true } else { false }) {
            place_opt = present(pv)
            let val_ty = pv.value_type.stored_type().or(pv.value_type)
            builder.emit_value(Operation.Ext(ExtOp.make(5u8, val_ty, pv.slot)), val_ty, span)
            cur_val = present(try builder.pop_value(span))
        } else {
            throw LoweringError.Inconsistent(span)
        }
    } else if rn.kind.is(NodeKind.Field) || rn.kind.is(NodeKind.Index) {
        let pl = try storage_place(mut builder, source, parsed, checked, expressions, signature, target_r, true)
        place_opt = present(pl)
        let val_ty = pl.value_type.stored_type().or(pl.value_type)
        builder.emit_value(Operation.Ext(ExtOp.make(5u8, val_ty, pl.slot)), val_ty, span)
        cur_val = present(try builder.pop_value(span))
    } else {
        cur_val = present(try builder.pop_value(span))
    }
    let present(cur) = cur_val else { throw LoweringError.Inconsistent(span) }
    if let DataType.TrackedSlice(SliceElement.Text, _) = cur.value_type {
        let opt_ty = DataType.Optional(CopyPayload.Text)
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
        builder.emit_value(Operation.SliceIndex(ne_cur.slot, z0.slot, Scalar.Usize, DataType.BorrowedText, false), DataType.BorrowedText, span)
        let first = try builder.pop_value(span)
        builder.emit(Operation.Integer(Scalar.Usize, 1u128), Scalar.Usize, span)
        let one = try builder.pop_value(span)
        builder.emit_value(Operation.SliceRange(ne_cur.slot, one.slot, none, false, DataType.BorrowedText), cur_ty, span)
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
    if let DataType.Product(iter_prod) | DataType.RegionProduct(iter_prod, _) = cur.value_type {
        if iter_prod.module_index >= checked.len() || iter_prod.index >= checked[iter_prod.module_index].products.len() { throw LoweringError.Unsupported(span) }
        let iprod = read checked[iter_prod.module_index].products[iter_prod.index]
        let pname = iprod.name.as_slice()
        let opt_ty = DataType.Optional(CopyPayload.Text)
        if pname == b"SplitWhitespace" && iprod.fields.len() == 2usize {
            let f0_ty = try field_type_at(iprod.fields, 0usize, span)
            builder.emit_value(Operation.Project(iter_prod, 0usize, cur.slot), f0_ty, span)
            let rest_t = try builder.pop_value(span)
            builder.emit_value(Operation.Project(iter_prod, 1usize, cur.slot), DataType.Scalar(Scalar.Bool), span)
            let asc_v = try builder.pop_value(span)
            builder.emit_value(Operation.TextBytes(rest_t.slot), DataType.BorrowedBytes, span)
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
            builder.emit_value(Operation.SliceIndex(wc_hay.slot, wc_i.slot, Scalar.Usize, DataType.Scalar(Scalar.U8), false), DataType.Scalar(Scalar.U8), span)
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
            builder.emit_value(Operation.SliceRange(ae_hay.slot, ae_len.slot, none, false, DataType.Scalar(Scalar.U8)), DataType.BorrowedBytes, span)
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
            builder.emit_value(Operation.SliceIndex(wc_hay2.slot, wc_i2.slot, Scalar.Usize, DataType.Scalar(Scalar.U8), false), DataType.Scalar(Scalar.U8), span)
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
            builder.emit_value(Operation.SliceRange(we_hay.slot, we_start.slot, present(we_end.slot), false, DataType.Scalar(Scalar.U8)), DataType.BorrowedBytes, span)
            let item_b = try builder.pop_value(span)
            builder.emit_value(Operation.Ext(ExtOp.make(3u8, DataType.BorrowedText, item_b.slot)), DataType.BorrowedText, span)
            let item_t = try builder.pop_value(span)
            builder.emit_value(Operation.SliceRange(we_hay.slot, we_end.slot, none, false, DataType.Scalar(Scalar.U8)), DataType.BorrowedBytes, span)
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
            let f0_ty = try field_type_at(iprod.fields, 0usize, span)
            let f3_ty = try field_type_at(iprod.fields, 3usize, span)
            builder.emit_value(Operation.Project(iter_prod, 0usize, cur.slot), f0_ty, span)
            let text_v = try builder.pop_value(span)
            builder.emit_value(Operation.Project(iter_prod, 1usize, cur.slot), DataType.Scalar(Scalar.Usize), span)
            let front_v = try builder.pop_value(span)
            builder.emit_value(Operation.Project(iter_prod, 2usize, cur.slot), DataType.Scalar(Scalar.Usize), span)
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
            builder.emit_value(Operation.TextBytes(s_txt.slot), DataType.BorrowedBytes, span)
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
            builder.emit_value(Operation.SliceIndex(k_hay.slot, k_pos.slot, Scalar.Usize, DataType.Scalar(Scalar.U8), false), DataType.Scalar(Scalar.U8), span)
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
            builder.emit_value(Operation.SliceIndex(h_hay.slot, prev_p.slot, Scalar.Usize, DataType.Scalar(Scalar.U8), false), DataType.Scalar(Scalar.U8), span)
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
            builder.emit_value(Operation.SliceRange(h_hay.slot, h_start.slot, present(line_end.slot), false, DataType.Scalar(Scalar.U8)), DataType.BorrowedBytes, span)
            let line_b = try builder.pop_value(span)
            builder.emit_value(Operation.Ext(ExtOp.make(3u8, DataType.BorrowedText, line_b.slot)), DataType.BorrowedText, span)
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
            builder.emit_value(Operation.SliceRange(e_hay.slot, e_start.slot, present(e_back.slot), false, DataType.Scalar(Scalar.U8)), DataType.BorrowedBytes, span)
            let eline_b = try builder.pop_value(span)
            builder.emit_value(Operation.Ext(ExtOp.make(3u8, DataType.BorrowedText, eline_b.slot)), DataType.BorrowedText, span)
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

pub parent fn lower_ptr_intrinsic(mut builder: Builder, read source: SourceFile, read parsed: Parsed, read checked: List<CheckedModule>, read expressions: BodyFacts, read signature: frontend.Function, id: NodeId): Unit throws LoweringError {
    let span = parsed.nodes[id.index as usize].span
    let present(fact) = expressions.expression(id) else { throw LoweringError.Inconsistent(span) }
    let present(b_val) = fact.binding else { throw LoweringError.Inconsistent(span) }
    match b_val {
        Binding.SizeOfVal(_, _) => {
            let val = try builder.pop_value(span)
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
        Binding.ScalarMethod(op, _, _, _) => {
            if op > 50u8 { throw LoweringError.Inconsistent(span) }
            let arg1 = if op == 50u8 { present(try builder.pop_value(span)) } else { none }
            let arg0 = if op >= 22u8 { present(try builder.pop_value(span)) } else { none }
            let recv = try builder.pop_value(span)
            try lower_scalar_method(mut builder, op, recv, arg0, arg1, span)
            return
        },
        Binding.TextSplit(kind, _, _) => {
            let arg = if kind == 0u8 || kind == 3u8 { present(try builder.pop_value(span)) } else { none }
            let recv = try builder.pop_value(span)
            try lower_text_split(mut builder, checked, kind, recv, arg, value_type(fact), span)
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
            let present(DataType.Optional(CopyPayload.Product(payload) | CopyPayload.ReadProduct(payload))) = value_type(fact) else {
                throw LoweringError.Inconsistent(span)
            }
            let base_place = try storage_place(mut builder, source, parsed, checked, expressions, signature, a)
            let present(DataType.Product(owner_prod)) = base_place.value_type.stored_type() else {
                throw LoweringError.Inconsistent(span)
            }
            builder.emit_value(Operation.ProjectOptionalField(payload, owner_prod, member, base_place.slot), DataType.RawOptionalCell(payload), span)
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
                else if bv.value_type.stored_type().is_none() && bv.value_type.as_place().is_present() {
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
                    if p1.stored_type().is_present() {
                        let borrowed = try builder.read_value(key_v, span, !p1.is_read_place())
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
                    } else if p1.stored_type().is_present() && key_v.value_type.stored_type().is_none() && key_v.value_type.as_place().is_present() {
                        try builder.address(key_v, span)
                        key_v = try builder.pop_value(span)
                    } else if p1.stored_type().is_none(), let present(st) = key_v.value_type.stored_type(), !owns_value(checked, st) {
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
                builder.emit(Operation.Ext(ExtOp.make(24u8, DataType.Scalar(Scalar.Unit), mv.slot)), Scalar.Unit, span)
                let _ = try builder.pop_value(span)
            }
            let DataType.Optional(payload) = opt_v.value_type else { throw LoweringError.Inconsistent(span) }
            let matched = builder.continuation(present(payload.value_type()), span)
            let missed = builder.continuation(none, span)
            let taken = builder.edge(matched)
            let skipped = builder.edge(missed)
            builder.close(Terminator.SwitchOptional(payload, opt_v.slot, take taken, take skipped))
            builder.enter(missed)
            builder.close(Terminator.Abort)
            builder.enter(matched)
            var elem = try builder.pop_value(span)
            if let present(rt) = value_type(fact), !elem.value_type.is(rt) {
                if let DataType.Pointer(_) = elem.value_type {
                    if rt.stored_type().is_present() {
                        builder.emit_value(Operation.Ext(ExtOp.make(3u8, rt, elem.slot)), rt, span)
                        elem = try builder.pop_value(span)
                    } else if !owns_value(checked, rt) {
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
        builder.emit_value(Operation.Ext(ExtOp.make(0u8, DataType.Pointer(pointer), operand.slot)), DataType.Pointer(pointer), span)
        return
    }
    if k == 1u8 {
        let operand = try builder.pop_value(span)
        builder.emit(Operation.Ext(ExtOp.make(1u8, DataType.Scalar(Scalar.Usize), operand.slot)), Scalar.Usize, span)
        return
    }
    if k == 2u8 {
        let operand = try builder.pop_value(span)
        builder.emit(Operation.Ext(ExtOp.make(2u8, DataType.Scalar(Scalar.Bool), operand.slot)), Scalar.Bool, span)
        return
    }
    if k == 3u8 {
        let operand = try builder.pop_value(span)
        if let present(pointer) = fact.pointer {
            builder.emit_value(Operation.Ext(ExtOp.make(3u8, DataType.Pointer(pointer), operand.slot)), DataType.Pointer(pointer), span)
        } else if let present(DataType.ByteSlicePointer(access)) = value_type(fact),
            let present(id) = match operand.value_type {
                DataType.Product(p) | DataType.ProductPlace(p) | DataType.ReadProductPlace(p) => present(p),
                _ => none
            } {
            if id.module_index >= checked.len() || id.index >= checked[id.module_index].products.len() { throw LoweringError.Unsupported(span) }
            let fields = read checked[id.module_index].products[id.index].fields
            let is_ptr_len = if let DataType.Product(_) = operand.value_type, fields.len() == 2usize {
                if let FieldType.ThinPointer(source_access, Pointee.Scalar(Scalar.U8)) = fields[0usize].field_type,
                    let FieldType.Scalar(Scalar.Usize) = fields[1usize].field_type {
                    present(source_access)
                } else { none }
            } else { none }
            let target = DataType.ByteSlicePointer(access)
            if let present(source_access) = is_ptr_len {
                let (address, count) = if let present(root) = operand.root {
                    if checked[id.module_index].products[id.index].destructor.is_present() { throw LoweringError.Unsupported(span) }
                    let parts = try split_owned_product(mut builder, checked, id, root, span)
                    (parts[0usize], parts[1usize])
                } else {
                    let data = DataType.Pointer(mettle_types.ThinPointer(source_access, Pointee.Scalar(Scalar.U8)))
                    builder.emit_value(Operation.Project(id, 0usize, operand.slot), data, span)
                    let address = try builder.pop_value(span)
                    let length = DataType.Scalar(Scalar.Usize)
                    builder.emit_value(Operation.Project(id, 1usize, operand.slot), length, span)
                    (address, try builder.pop_value(span))
                }
                builder.emit_value(Operation.Ext(ExtOp.make(8u8, target, address.slot, count.slot, flags: 1u8)), target, span)
            } else {
                let present(lay) = checked[id.module_index].products[id.index].layout else {
                    throw LoweringError.Unsupported(span)
                }
                if lay.size != 16u64 { throw LoweringError.Unsupported(span) }
                if operand.value_type.stored_type().is_present() {
                    builder.emit_value(Operation.Ext(ExtOp.make(5u8, target, operand.slot)), target, span)
                } else if let present(root) = operand.root {
                    if checked[id.module_index].products[id.index].destructor.is_present() {
                        throw LoweringError.Unsupported(span)
                    }
                    builder.emit_value(Operation.BorrowOwned(root, false), DataType.ReadProductPlace(id), span)
                    let place = try builder.pop_value(span)
                    builder.emit_value(Operation.Ext(ExtOp.make(5u8, target, place.slot)), target, span)
                    let res = try builder.pop_value(span)
                    builder.emit_value(Operation.MoveOwned(root), operand.value_type, span)
                    let mv = try builder.pop_value(span)
                    builder.emit(Operation.Ext(ExtOp.make(24u8, DataType.Scalar(Scalar.Unit), mv.slot)), Scalar.Unit, span)
                    let _ = try builder.pop_value(span)
                    builder.values.push(res)
                } else {
                    builder.emit_value(Operation.LocalStorage(DataType.Product(id), operand.slot), DataType.ProductPlace(id), span)
                    let place = try builder.pop_value(span)
                    builder.emit_value(Operation.Ext(ExtOp.make(5u8, target, place.slot)), target, span)
                }
            }
        } else if let present(DataType.Scalar(dst)) = value_type(fact), let DataType.Scalar(src) = operand.value_type, !src.is(dst) {
            let src_sz = scalar_byte_size(src)
            let dst_sz = scalar_byte_size(dst)
            if src_sz != 0usize && src_sz == dst_sz {
                builder.emit(Operation.Ext(ExtOp.make(22u8, DataType.Scalar(dst), operand.slot)), dst, span)
            } else if src.casts_to(dst) {
                builder.emit(Operation.Cast(src, dst, operand.slot), dst, span)
            } else {
                builder.emit(Operation.Ext(ExtOp.make(3u8, DataType.Scalar(dst), operand.slot)), dst, span)
            }
        } else {
            builder.values.push(operand)
        }
        return
    }
    if k == 4u8 {
        let offset = try builder.pop_value(span)
        let base = try builder.pop_value(span)
        let present(pointer) = fact.pointer else { throw LoweringError.Inconsistent(span) }
        let elem_ty = pointer.pointee.value_type()
        builder.emit_value(Operation.Ext(ExtOp.make(4u8, elem_ty, base.slot, offset.slot, 0usize, flags)), DataType.Pointer(pointer), span)
        return
    }
    if k == 5u8 {
        let ptr_val = try builder.pop_value(span)
        let present(res_ty) = value_type(fact) else { throw LoweringError.Inconsistent(span) }
        builder.emit_value(Operation.Ext(ExtOp.make(5u8, res_ty, ptr_val.slot, 0usize, 0usize, flags)), res_ty, span)
        return
    }
    if k == 6u8 {
        let val_op = try builder.pop_value(span)
        let ptr_op = try builder.pop_value(span)
        let raw_val = try builder.take_value(val_op, span)
        builder.emit(Operation.Ext(ExtOp.make(6u8, raw_val.value_type, ptr_op.slot, raw_val.slot)), Scalar.Unit, span)
        return
    }
    if k == 7u8 {
        let count = try builder.pop_value(span)
        let dst = try builder.pop_value(span)
        let src = try builder.pop_value(span)
        let elem_ty = if let DataType.Pointer(pt) = src.value_type {
            pt.pointee.value_type()
        } else { DataType.Scalar(Scalar.U8) }
        builder.emit(Operation.Ext(ExtOp.make(7u8, elem_ty, src.slot, dst.slot, count.slot, flags)), Scalar.Unit, span)
        return
    }
    if k == 8u8 {
        let len_op = try builder.pop_value(span)
        let ptr_op = try builder.pop_value(span)
        let present(res_ty) = value_type(fact) else { throw LoweringError.Inconsistent(span) }
        builder.emit_value(Operation.Ext(ExtOp.make(8u8, res_ty, ptr_op.slot, len_op.slot)), res_ty, span)
        return
    }
    if k >= 9u8 && k <= 11u8 {
        let right = try builder.pop_value(span)
        let left = try builder.pop_value(span)
        let sc = try left.scalar(span)
        builder.emit_value(Operation.Ext(ExtOp.make(k, DataType.Scalar(sc), left.slot, right.slot)),
            DataType.Optional(CopyPayload.Scalar(sc)), span)
        return
    }
    if k >= 12u8 && k <= 14u8 {
        let right = try builder.pop_value(span)
        let left = try builder.pop_value(span)
        let sc = try left.scalar(span)
        builder.emit(Operation.Ext(ExtOp.make(k, DataType.Scalar(sc), left.slot, right.slot)), sc, span)
        return
    }
    if k == 15u8 {
        if flags == 6u8 {
            let present(val_ty) = value_type(fact) else { throw LoweringError.Inconsistent(span) }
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
                    } else if cur.value_type.stored_type().is_present() {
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
                    if pv.value_type.stored_type().is_present() || (if let DataType.Pointer(_) = pv.value_type { true } else { false }) {
                        builder.emit_value(Operation.Ext(ExtOp.make(5u8, val_ty, pv.slot)), val_ty, span)
                        if owns_value(checked, val_ty) { try builder.protect(val_ty, span) }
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
                if owns_value(checked, val_ty), let DataType.Optional(CopyPayload.Product(payload)) = val_ty {
                    builder.emit_value(Operation.ProjectStorage(owner, member, base.slot), DataType.RawOptionalCell(payload), span)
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
                    if owns_value(checked, val_ty) { try builder.protect(val_ty, span) }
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
                if owns_value(checked, val_ty) { try builder.protect(val_ty, span) }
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
                if owns_value(checked, val_ty) { try builder.protect(val_ty, span) }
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
            let DataType.Optional(CopyPayload.Enumeration(eid)) = operand.value_type else { throw LoweringError.Inconsistent(span) }
            builder.emit_value(Operation.BorrowOwned(root, false), operand.value_type, span)
            let bv = try builder.pop_value(span)
            let opt_ty = DataType.Optional(CopyPayload.ReadEnumeration(eid))
            builder.emit_value(Operation.Ext(ExtOp(26u8, 1u8, 1u8, Scalar.Unit, eid.module_index, eid.index, bv.slot, eid.module_index, eid.index)), opt_ty, span)
            return
        }
        if flags == 5u8 {
            try builder.borrow_owned_optional(operand, span)
            return
        }
        if flags == 4u8 {
            builder.values.push(operand)
            return
        }
        let sc = try operand.scalar(span)
        let res_sc = if flags == 0u8 || flags == 1u8 { Scalar.U32 } else { sc }
        builder.emit(Operation.Ext(ExtOp.make(15u8, DataType.Scalar(sc), operand.slot, 0usize, 0usize, flags)), res_sc, span)
        return
    }
    if k == 16u8 {
        let amount = try builder.pop_value(span)
        let operand = try builder.pop_value(span)
        let sc = try operand.scalar(span)
        builder.emit(Operation.Ext(ExtOp.make(16u8, DataType.Scalar(sc), operand.slot, amount.slot)), sc, span)
        return
    }
    if k == 18u8 {
        if fact.pointer.is_none(), let present(DataType.ByteSlicePointer(acc)) = value_type(fact) {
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
            builder.emit_value(Operation.ByteSliceToRaw(acc, operand.slot), DataType.ByteSlicePointer(acc), span)
            return
        }
        let present(pointer) = fact.pointer else { throw LoweringError.Inconsistent(span) }
        if flags == 2u8 {
            let slice_val = try builder.pop_value(span)
            builder.emit_value(Operation.Ext(ExtOp.make(25u8, DataType.Pointer(pointer), slice_val.slot)), DataType.Pointer(pointer), span)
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
            let owner_place = DataType.ProductPlace(owner_p)
            builder.emit_value(Operation.Ext(ExtOp.make(3u8, owner_place, ptr_val.slot)), owner_place, span)
            let base_p = try builder.pop_value(span)
            let field_ty = try field_data_type(checked[owner_p.module_index].products[owner_p.index].fields[member].field_type, span)
            let present(f_place) = field_ty.as_place() else {
                let payload_p = match field_ty {
                    DataType.Optional(CopyPayload.Product(pp) | CopyPayload.ReadProduct(pp)) => pp,
                    _ => owner_p
                }
                builder.emit_value(Operation.ProjectOptionalField(payload_p, owner_p, member, base_p.slot), DataType.RawOptionalCell(payload_p), span)
                let fp = try builder.pop_value(span)
                builder.emit_value(Operation.Ext(ExtOp.make(3u8, DataType.Pointer(pointer), fp.slot)), DataType.Pointer(pointer), span)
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
                        if addr_v.root.is_none() && addr_v.value_type.stored_type().is_none() && addr_v.value_type.as_place().is_present() {
                            try builder.address(addr_v, span)
                            try builder.pop_value(span)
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
            try builder.address(operand, span)
            try builder.pop_value(span)
        }
        builder.emit_value(Operation.Ext(ExtOp.make(3u8, DataType.Pointer(pointer), addr.slot)), DataType.Pointer(pointer), span)
        return
    }
    if k == 19u8 {
        let ptr_val = try builder.pop_value(span)
        if let DataType.Pointer(pt) = ptr_val.value_type, owns_value(checked, pt.pointee.value_type()) {
            builder.emit(Operation.Ext(ExtOp.make(19u8, pt.pointee.value_type(), ptr_val.slot)), Scalar.Unit, span)
        } else {
            builder.emit(Operation.Unit, Scalar.Unit, span)
        }
        return
    }
    if k == 20u8 {
        // Flag 0 is the checker's no-op witness fallback: it produces Unit.
        if flags == 0u8 {
            builder.emit(Operation.Unit, Scalar.Unit, span)
            return
        }
        if flags != 1u8 && flags != 2u8 { throw LoweringError.Inconsistent(span) }
        let arg = try builder.pop_value(span)
        if flags == 2u8 {
            builder.drop_value(arg, span)
            builder.emit(Operation.Unit, Scalar.Unit, span)
            return
        }
        let taken = try builder.take_value(arg, span)
        builder.emit(Operation.Ext(ExtOp.make(24u8, DataType.Scalar(Scalar.Unit), taken.slot)), Scalar.Unit, span)
        return
    }
    if k == 23u8 {
        let right = try builder.pop_value(span)
        let left = try builder.pop_value(span)
        let sc = try left.scalar(span)
        let cmp = if flags == 0u8 { Comparison.Less } else { Comparison.Greater }
        builder.emit(Operation.Compare(cmp, sc, left.slot, right.slot), Scalar.Bool, span)
        let cond = try builder.pop_value(span)
        let done = builder.continuation(present(DataType.Scalar(sc)), span)
        let take_l = builder.continuation(present(DataType.Scalar(sc)), span)
        let take_r = builder.continuation(present(DataType.Scalar(sc)), span)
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
        let present(DataType.Optional(CopyPayload.Product(payload) | CopyPayload.ReadProduct(payload))) = value_type(fact) else {
            throw LoweringError.Inconsistent(span)
        }
        let base_place = try storage_place(mut builder, source, parsed, checked, expressions, signature, a)
        let present(DataType.Product(owner_prod)) = base_place.value_type.stored_type() else {
            throw LoweringError.Inconsistent(span)
        }
        builder.emit_value(Operation.ProjectOptionalField(payload, owner_prod, flags as usize, base_place.slot), DataType.RawOptionalCell(payload), span)
        return
    }
    if k == 26u8 {
        let ptr_val = try builder.pop_value(span)
        let present(res_ty) = value_type(fact) else { throw LoweringError.Inconsistent(span) }
        if flags == 1u8, let DataType.Product(p) = res_ty {
            let pp = DataType.ProductPlace(p)
            builder.emit_value(Operation.Ext(ExtOp.make(3u8, pp, ptr_val.slot)), pp, span)
        } else if let DataType.ReadProductPlace(_) | DataType.ProductPlace(_) = res_ty {
            builder.emit_value(Operation.Ext(ExtOp.make(3u8, res_ty, ptr_val.slot)), res_ty, span)
        } else if let DataType.Product(p) = res_ty, owns_value(checked, res_ty) {
            let rp = DataType.ReadProductPlace(p)
            builder.emit_value(Operation.Ext(ExtOp.make(3u8, rp, ptr_val.slot)), rp, span)
        } else if let DataType.Enumeration(e) = res_ty, owns_value(checked, res_ty) {
            let re = DataType.ReadEnumPlace(e)
            builder.emit_value(Operation.Ext(ExtOp.make(3u8, re, ptr_val.slot)), re, span)
        } else {
            builder.emit_value(Operation.Ext(ExtOp.make(5u8, res_ty, ptr_val.slot)), res_ty, span)
        }
        return
    }
    if k == 27u8 {
        let present(DataType.Optional(CopyPayload.Product(payload) | CopyPayload.ReadProduct(payload))) = value_type(fact) else {
            throw LoweringError.Inconsistent(span)
        }
        let elem_place = try storage_place(mut builder, source, parsed, checked, expressions, signature, a)
        builder.emit_value(Operation.Ext(ExtOp.make(3u8, DataType.RawOptionalCell(payload), elem_place.slot)), DataType.RawOptionalCell(payload), span)
        return
    }
    if k == 28u8 {
        let want_present = flags != 0u8
        let member = c.index as usize
        let base_place = try storage_place(mut builder, source, parsed, checked, expressions, signature, a)
        let present(DataType.Product(owner_prod)) = base_place.value_type.stored_type() else {
            throw LoweringError.Inconsistent(span)
        }
        let present(bf) = expressions.expression(b) else { throw LoweringError.Inconsistent(span) }
        let present(DataType.Optional(mettle_types.CopyPayload.Product(payload))) = value_type(bf) else {
            throw LoweringError.Inconsistent(span)
        }
        builder.emit_value(Operation.ProjectOptionalField(payload, owner_prod, member, base_place.slot), DataType.RawOptionalCell(payload), span)
        let cell = try builder.pop_value(span)
        let yes_blk = builder.continuation(none, span, false, alloc.vec.from_array([DataType.ReadProductPlace(payload)]))
        let no_blk = builder.continuation(none, span)
        let joined = builder.continuation(present(DataType.Scalar(Scalar.Bool)), span)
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
        builder.emit(Operation.Ext(ExtOp.make(22u8, DataType.Scalar(sc), operand.slot)), sc, span)
        return
    }
    if k == 30u8 {
        let new_val = try builder.pop_value(span)
        let present(res_ty) = value_type(fact) else { throw LoweringError.Inconsistent(span) }
        let val_ty = if let present(st) = res_ty.stored_type() { st } else { res_ty }
        if flags == 0u8 {
            let ptr_val = try builder.pop_value(span)
            builder.emit_value(Operation.Ext(ExtOp.make(5u8, val_ty, ptr_val.slot)), val_ty, span)
            if owns_value(checked, val_ty) { try builder.protect(val_ty, span) }
            let old_val = try builder.pop_value(span)
            let raw_new = try builder.take_value(new_val, span)
            builder.emit(Operation.Ext(ExtOp.make(6u8, val_ty, ptr_val.slot, raw_new.slot)), Scalar.Unit, span)
            let _ = try builder.pop_value(span)
            builder.values.push(old_val)
        } else {
            let dest_place = try storage_place(mut builder, source, parsed, checked, expressions, signature, a, true)
            builder.emit_value(Operation.Ext(ExtOp.make(5u8, val_ty, dest_place.slot)), val_ty, span)
            if owns_value(checked, val_ty) { try builder.protect(val_ty, span) }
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
        if let DataType.Scalar(sc) = idx_val.value_type, !sc.is(Scalar.Usize) {
            builder.emit(Operation.Cast(sc, Scalar.Usize, idx_val.slot), Scalar.Usize, span)
            idx_val = try builder.pop_value(span)
        }
        var iter_place = try storage_place(mut builder, source, parsed, checked, expressions, signature, a)
        let present(DataType.Product(first_prod)) = iter_place.value_type.stored_type() else { throw LoweringError.Inconsistent(span) }
        var iter_prod = first_prod
        while checked[iter_prod.module_index].products[iter_prod.index].fields.len() == 1usize {
            let FieldType.Product(next_prod) = checked[iter_prod.module_index].products[iter_prod.index].fields[0usize].field_type else {
                throw LoweringError.Inconsistent(span)
            }
            builder.emit_value(Operation.ProjectStorage(iter_prod, 0usize, iter_place.slot), DataType.ReadProductPlace(next_prod), span)
            iter_place = try builder.pop_value(span)
            iter_prod = next_prod
        }
        let ptr_ft = checked[iter_prod.module_index].products[iter_prod.index].fields[0usize].field_type
        let ptr_dt = try field_data_type(ptr_ft, span)
        builder.emit_value(Operation.LoadField(iter_prod, 0usize, iter_place.slot), ptr_dt, span)
        let ptr_val = try builder.pop_value(span)
        builder.emit_value(Operation.LoadField(iter_prod, 2usize, iter_place.slot), DataType.Scalar(Scalar.Usize), span)
        let head_val = try builder.pop_value(span)
        builder.emit(Operation.Arithmetic(Arithmetic.Add, Scalar.Usize, head_val.slot, idx_val.slot), Scalar.Usize, span)
        let real_idx = try builder.pop_value(span)
        let present(res_ty) = value_type(fact) else { throw LoweringError.Inconsistent(span) }
        let elem_ty = if let present(st) = res_ty.stored_type() { st } else { res_ty }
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
        let present(DataType.Product(tuple_id)) = value_type(fact) else { throw LoweringError.Inconsistent(span) }
        let is_text = slice.value_type.is_text()
        let elem_dt = if is_text {
            DataType.Scalar(Scalar.U8)
        } else if let present(el) = slice.value_type.slice_element() {
            el
        } else if let DataType.Array(arr) | DataType.ArrayPlace(arr) | DataType.ReadArrayPlace(arr) = slice.value_type {
            DataType.Scalar(arr.element)
        } else {
            DataType.Scalar(Scalar.U8)
        }
        let mid_slot = mid.slot
        let (range_base, range_mid) = if is_text {
            builder.emit_value(Operation.TextBytes(slice.slot), DataType.BorrowedBytes, span)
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
            builder.emit_value(Operation.SliceIndex(u_tb.slot, u_mid.slot, Scalar.Usize, DataType.Scalar(Scalar.U8), false), DataType.Scalar(Scalar.U8), span)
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
            builder.emit_value(Operation.StaticView(b"byte index is not a char boundary".to_vec(), true), DataType.StaticText, span)
            let msg = try builder.pop_value(span)
            builder.close(Terminator.Panic(msg.slot))
            builder.enter(ok_blk)
            let _ = try builder.pop_value(span)
            let ok_mid = try builder.pop_value(span)
            let ok_tb = try builder.pop_value(span)
            (ok_tb, ok_mid)
        } else if slice.value_type.is(DataType.BorrowedBytes) || slice.value_type.is(DataType.StaticBytes) ||
            slice.value_type.slice().is_present() ||
            (if let DataType.Array(_) | DataType.ArrayPlace(_) | DataType.ReadArrayPlace(_) | DataType.MutableBytes(_) | DataType.ByteSlicePointer(_) = slice.value_type { true } else { false }) {
            (slice, mid)
        } else {
            builder.emit_value(Operation.Ext(ExtOp.make(3u8, DataType.BorrowedBytes, slice.slot)), DataType.BorrowedBytes, span)
            (try builder.pop_value(span), mid)
        }
        builder.emit(Operation.Integer(Scalar.Usize, 0u128), Scalar.Usize, span)
        let zero = try builder.pop_value(span)
        let range_ty = if elem_dt.is_scalar(Scalar.U8) { DataType.BorrowedBytes } else { DataType.TrackedSlice(SliceElement.from_data(elem_dt).or(SliceElement.Byte), SliceBacking.Anonymous) }
        builder.emit_value(Operation.SliceRange(range_base.slot, zero.slot, present(range_mid.slot), false, elem_dt), range_ty, span)
        let left_raw = try builder.pop_value(span)
        builder.emit_value(Operation.SliceRange(range_base.slot, range_mid.slot, none, false, elem_dt), range_ty, span)
        let right_raw = try builder.pop_value(span)
        if tuple_id.module_index >= checked.len() || tuple_id.index >= checked[tuple_id.module_index].products.len() { throw LoweringError.Unsupported(span) }
        let tfields = read checked[tuple_id.module_index].products[tuple_id.index].fields
        let left_ty = try field_type_at(tfields, 0usize, span)
        let right_ty = try field_type_at(tfields, 1usize, span)
        let left = if left_raw.value_type.is(left_ty) { left_raw } else {
            builder.emit_value(Operation.Ext(ExtOp.make(3u8, left_ty, left_raw.slot)), left_ty, span)
            try builder.pop_value(span)
        }
        let right = if right_raw.value_type.is(right_ty) { right_raw } else {
            builder.emit_value(Operation.Ext(ExtOp.make(3u8, right_ty, right_raw.slot)), right_ty, span)
            try builder.pop_value(span)
        }
        builder.emit_value(Operation.Construct(tuple_id, alloc.vec.from_array([left.slot, right.slot])), DataType.Product(tuple_id), span)
        return
    }
    if k == 34u8 {
        let needle = try builder.pop_value(span)
        let haystack = try builder.pop_value(span)
        try lower_byte_view_op(mut builder, haystack, needle, flags, value_type(fact), span)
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
            else if bv.value_type.stored_type().is_none() && bv.value_type.as_place().is_present() {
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
                if p1.stored_type().is_present() {
                    let borrowed = try builder.read_value(key_v, span, !p1.is_read_place())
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
                } else if p1.stored_type().is_present() && key_v.value_type.stored_type().is_none() && key_v.value_type.as_place().is_present() {
                    try builder.address(key_v, span)
                    key_v = try builder.pop_value(span)
                } else if p1.stored_type().is_none(), let present(st) = key_v.value_type.stored_type(), !owns_value(checked, st) {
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
            builder.emit(Operation.Ext(ExtOp.make(24u8, DataType.Scalar(Scalar.Unit), mv.slot)), Scalar.Unit, span)
            let _ = try builder.pop_value(span)
        }
        let DataType.Optional(payload) = opt_v.value_type else { throw LoweringError.Inconsistent(span) }
        let matched = builder.continuation(present(payload.value_type()), span)
        let missed = builder.continuation(none, span)
        let taken = builder.edge(matched)
        let skipped = builder.edge(missed)
        builder.close(Terminator.SwitchOptional(payload, opt_v.slot, take taken, take skipped))
        builder.enter(missed)
        builder.close(Terminator.Abort)
        builder.enter(matched)
        var elem = try builder.pop_value(span)
        if let present(rt) = value_type(fact), !elem.value_type.is(rt) {
            if let DataType.Pointer(_) = elem.value_type {
                if rt.stored_type().is_present() {
                    builder.emit_value(Operation.Ext(ExtOp.make(3u8, rt, elem.slot)), rt, span)
                    elem = try builder.pop_value(span)
                } else if !owns_value(checked, rt) {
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
            else if raw_recv.value_type.stored_type().is_none() {
                try builder.address(raw_recv, span)
                try builder.pop_value(span)
            } else { raw_recv }
        let present(cell_prod) = match recv_v.value_type {
            DataType.ProductPlace(p) | DataType.ReadProductPlace(p) => present(p),
            _ => none
        } else { throw LoweringError.Inconsistent(span) }
        let cell_pl = if let DataType.ProductPlace(_) = recv_v.value_type { recv_v } else {
            let pp = DataType.ProductPlace(cell_prod)
            builder.emit_value(Operation.Ext(ExtOp.make(3u8, pp, recv_v.slot)), pp, span)
            try builder.pop_value(span)
        }
        let present(DataType.Outcome(out_ty)) = value_type(fact) else { throw LoweringError.Inconsistent(span) }
        let ok_ty = out_ty.ok.value_type()
        let err_ty = out_ty.err.value_type()
        let is_mut = if let DataType.Product(ep) = err_ty,
            checked[ep.module_index].products[ep.index].name.as_slice() == b"BorrowMutError" { true }
            else if let DataType.Product(gp) = ok_ty,
            checked[gp.module_index].products[gp.index].name.as_slice() == b"RefMut" { true }
            else { false }
        let res_ty = DataType.Outcome(out_ty)
        let res_owned = owns_value(checked, res_ty)
        builder.emit_value(Operation.ProjectStorage(cell_prod, 0usize, cell_pl.slot), DataType.ScalarPlace(Scalar.Isize), span)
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
        let ok_val = if let DataType.Product(gp) = ok_ty {
            if gp.module_index >= checked.len() || gp.index >= checked[gp.module_index].products.len() { throw LoweringError.Unsupported(span) }
            let gfields = read checked[gp.module_index].products[gp.index].fields
            if cell_prod.module_index >= checked.len() || cell_prod.index >= checked[cell_prod.module_index].products.len() { throw LoweringError.Unsupported(span) }
            let cell_fields = read checked[cell_prod.module_index].products[cell_prod.index].fields
            let val_f_dt = if cell_fields.len() >= 2usize {
                present(try field_data_type(cell_fields[1usize].field_type, span))
            } else { none }
            var gargs = with_capacity<usize>(gfields.len())
            for fi in 0usize..gfields.len() {
                let fdt = try field_data_type(gfields[fi].field_type, span)
                if fi == 0usize, let present(vdt) = val_f_dt {
                    if let DataType.Pointer(_) | DataType.ReadProductPlace(_) | DataType.ProductPlace(_) = fdt {
                        let p_ty = vdt.as_place().or(DataType.ProductPlace(cell_prod))
                        builder.emit_value(Operation.ProjectStorage(cell_prod, 1usize, ok_cell.slot), p_ty, span)
                        let vp = try builder.pop_value(span)
                        if vp.value_type.is(fdt) { gargs.push(vp.slot) }
                        else {
                            builder.emit_value(Operation.Ext(ExtOp.make(3u8, fdt, vp.slot)), fdt, span)
                            gargs.push((try builder.pop_value(span)).slot)
                        }
                    } else if vdt.is(fdt) && !owns_value(checked, vdt) {
                        builder.emit_value(Operation.LoadField(cell_prod, 1usize, ok_cell.slot), vdt, span)
                        gargs.push((try builder.pop_value(span)).slot)
                    } else {
                        let zv = try emit_zero_value(mut builder, checked, fdt, span)
                        gargs.push(zv.slot)
                    }
                } else if fi == 1usize {
                    let bp_s = ok_bptr_slot
                    let nb_s = next_borrow_slot
                    if let DataType.Pointer(_) | DataType.ReadScalarPlace(_) | DataType.ScalarPlace(_) = fdt {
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
        let present(DataType.Enumeration(ord_id)) = value_type(fact) else { throw LoweringError.Inconsistent(span) }
        let ord_enum = read checked[ord_id.module_index].enumerations[ord_id.index]
        let present(less_idx) = ord_enum.variant_indices.get(b"Less".to_vec()) else { throw LoweringError.Inconsistent(span) }
        let present(eq_idx) = ord_enum.variant_indices.get(b"Equal".to_vec()) else { throw LoweringError.Inconsistent(span) }
        let present(gt_idx) = ord_enum.variant_indices.get(b"Greater".to_vec()) else { throw LoweringError.Inconsistent(span) }
        let less_bits = ord_enum.variants[*less_idx].discriminant_bits
        let eq_bits = ord_enum.variants[*eq_idx].discriminant_bits
        let gt_bits = ord_enum.variants[*gt_idx].discriminant_bits
        let ord_ty = DataType.Enumeration(ord_id)
        if flags == 2u8 {
            try lower_value_cmp(mut builder, checked, left, right, ord_id, less_bits, eq_bits, gt_bits, span)
            return
        }
        if flags == 1u8 {
            let lhs_b = if left.value_type.is_text() {
                builder.emit_value(Operation.TextBytes(left.slot), DataType.BorrowedBytes, span)
                let tb = try builder.pop_value(span)
                builder.emit_value(Operation.Ext(ExtOp.make(3u8, DataType.BorrowedBytes, tb.slot)), DataType.BorrowedBytes, span)
                try builder.pop_value(span)
            } else if let DataType.ReadByteProduct(bp) = left.value_type {
                builder.emit_value(Operation.ProjectByteTail(bp, left.slot), DataType.BorrowedBytes, span)
                try builder.pop_value(span)
            } else {
                builder.emit_value(Operation.Ext(ExtOp.make(3u8, DataType.BorrowedBytes, left.slot)), DataType.BorrowedBytes, span)
                try builder.pop_value(span)
            }
            let rhs_b = if right.value_type.is_text() {
                builder.emit_value(Operation.TextBytes(right.slot), DataType.BorrowedBytes, span)
                let tb = try builder.pop_value(span)
                builder.emit_value(Operation.Ext(ExtOp.make(3u8, DataType.BorrowedBytes, tb.slot)), DataType.BorrowedBytes, span)
                try builder.pop_value(span)
            } else if let DataType.ReadByteProduct(bp) = right.value_type {
                builder.emit_value(Operation.ProjectByteTail(bp, right.slot), DataType.BorrowedBytes, span)
                try builder.pop_value(span)
            } else {
                builder.emit_value(Operation.Ext(ExtOp.make(3u8, DataType.BorrowedBytes, right.slot)), DataType.BorrowedBytes, span)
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
            builder.emit(Operation.Bitwise(mettle_ir.Bitwise.And, Scalar.Bool, i_lt_l.slot, i_lt_r.slot), Scalar.Bool, span)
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
            builder.emit_value(Operation.SliceIndex(cb_l.slot, cb_i.slot, Scalar.Usize, DataType.Scalar(Scalar.U8), false), DataType.Scalar(Scalar.U8), span)
            let lb = try builder.pop_value(span)
            builder.emit_value(Operation.SliceIndex(cb_r.slot, cb_i.slot, Scalar.Usize, DataType.Scalar(Scalar.U8), false), DataType.Scalar(Scalar.U8), span)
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
        builder.emit_value(Operation.TextBytes(recv_val.slot), DataType.BorrowedBytes, span)
        let raw_tb = try builder.pop_value(span)
        builder.emit_value(Operation.Ext(ExtOp.make(3u8, DataType.BorrowedBytes, raw_tb.slot)), DataType.BorrowedBytes, span)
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
        builder.emit_value(Operation.SliceIndex(fi_bytes.slot, fi_idx.slot, Scalar.Usize, DataType.Scalar(Scalar.U8), false), DataType.Scalar(Scalar.U8), span)
        let fc_b = try builder.pop_value(span)
        builder.emit_value(Operation.SliceIndex(fi_pat.slot, fi_j_slot, Scalar.Usize, DataType.Scalar(Scalar.U8), false), DataType.Scalar(Scalar.U8), span)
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
        builder.emit_value(Operation.SliceIndex(bi_bytes.slot, bi_idx.slot, Scalar.Usize, DataType.Scalar(Scalar.U8), false), DataType.Scalar(Scalar.U8), span)
        let bc_b = try builder.pop_value(span)
        builder.emit_value(Operation.SliceIndex(bi_pat.slot, bi_j_slot, Scalar.Usize, DataType.Scalar(Scalar.U8), false), DataType.Scalar(Scalar.U8), span)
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
        builder.emit_value(Operation.SliceRange(fin_bytes.slot, fin_lo.slot, present(fin_hi.slot), false, DataType.Scalar(Scalar.U8)), DataType.BorrowedBytes, span)
        let sub_s = try builder.pop_value(span)
        builder.emit_value(Operation.Ext(ExtOp.make(3u8, DataType.BorrowedText, sub_s.slot)), DataType.BorrowedText, span)
        return
    }
    if k == 39u8 {
        let present(res_ty) = value_type(fact) else { throw LoweringError.Inconsistent(span) }
        let place = try storage_place(mut builder, source, parsed, checked, expressions, signature, a, true)
        let present(DataType.Product(list_prod)) = place.value_type.stored_type() else { throw LoweringError.Inconsistent(span) }
        let ptr_dt = try field_data_type(checked[list_prod.module_index].products[list_prod.index].fields[0usize].field_type, span)
        builder.emit_value(Operation.LoadField(list_prod, 0usize, place.slot), ptr_dt, span)
        let data_v = try builder.pop_value(span)
        builder.emit_value(Operation.LoadField(list_prod, 1usize, place.slot), DataType.Scalar(Scalar.Usize), span)
        let len_v = try builder.pop_value(span)
        builder.emit_value(Operation.Ext(ExtOp.make(8u8, res_ty, data_v.slot, len_v.slot)), res_ty, span)
        return
    }
    if k == 40u8 {
        let pb = try builder.pop_value(span)
        let pa = try builder.pop_value(span)
        let DataType.Pointer(pt) = pa.value_type else { throw LoweringError.Inconsistent(span) }
        let elem_ty = pt.pointee.value_type()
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
    throw LoweringError.Inconsistent(span)
}

fn lower_bytes_cmp(mut builder: Builder, lhs_b: Value, rhs_b: Value, ord_id: EnumId,
    less_bits: u128, eq_bits: u128, gt_bits: u128, span: Span): Unit throws LoweringError {
    let ord_ty = DataType.Enumeration(ord_id)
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
    builder.emit_value(Operation.SliceIndex(s_l.slot, s_i.slot, Scalar.Usize, DataType.Scalar(Scalar.U8), false), DataType.Scalar(Scalar.U8), span)
    let lb = try builder.pop_value(span)
    builder.emit_value(Operation.SliceIndex(s_r.slot, s_i.slot, Scalar.Usize, DataType.Scalar(Scalar.U8), false), DataType.Scalar(Scalar.U8), span)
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

fn lower_value_cmp(mut builder: Builder, read checked: List<CheckedModule>, left: Value, right: Value,
    ord_id: EnumId, less_bits: u128, eq_bits: u128, gt_bits: u128, span: Span): Unit throws LoweringError {
    let ord_ty = DataType.Enumeration(ord_id)
    if let DataType.Scalar(sc) = left.value_type {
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
    if left.value_type.is_text() || left.value_type.is_byte_view() {
        let lb = if left.value_type.is_text() {
            builder.emit_value(Operation.TextBytes(left.slot), DataType.BorrowedBytes, span)
            try builder.pop_value(span)
        } else { left }
        let rb = if right.value_type.is_text() {
            builder.emit_value(Operation.TextBytes(right.slot), DataType.BorrowedBytes, span)
            try builder.pop_value(span)
        } else { right }
        try lower_bytes_cmp(mut builder, lb, rb, ord_id, less_bits, eq_bits, gt_bits, span)
        return
    }
    if let DataType.ReadByteProduct(bp) = left.value_type {
        builder.emit_value(Operation.ProjectByteTail(bp, left.slot), DataType.BorrowedBytes, span)
        let lb = try builder.pop_value(span)
        builder.emit_value(Operation.ProjectByteTail(bp, right.slot), DataType.BorrowedBytes, span)
        let rb = try builder.pop_value(span)
        try lower_bytes_cmp(mut builder, lb, rb, ord_id, less_bits, eq_bits, gt_bits, span)
        return
    }
    if let DataType.Product(prod) | DataType.ReadProductPlace(prod) | DataType.ProductPlace(prod) = left.value_type {
        var cur_l = if left.root.is_present() { try builder.read_value(left, span, false) } else { left }
        var cur_r = if right.root.is_present() { try builder.read_value(right, span, false) } else { right }
        let l_is_place = cur_l.value_type.stored_type().is_present()
        let r_is_place = cur_r.value_type.stored_type().is_present()
        if let present(chain) = take unwrap_byte_list_chain(checked, prod) {
            var l_place = cur_l
            if l_place.value_type.stored_type().is_none() {
                try builder.address(l_place, span)
                l_place = try builder.pop_value(span)
            }
            var r_place = cur_r
            if r_place.value_type.stored_type().is_none() {
                try builder.address(r_place, span)
                r_place = try builder.pop_value(span)
            }
            for ci in 1usize..chain.len() {
                let outer = chain[ci - 1usize]
                let inner = chain[ci]
                builder.emit_value(Operation.ProjectStorage(outer, 0usize, l_place.slot), DataType.ReadProductPlace(inner), span)
                l_place = try builder.pop_value(span)
                builder.emit_value(Operation.ProjectStorage(outer, 0usize, r_place.slot), DataType.ReadProductPlace(inner), span)
                r_place = try builder.pop_value(span)
            }
            let list_p = chain[chain.len() - 1usize]
            let ptr_dt = try field_data_type(checked[list_p.module_index].products[list_p.index].fields[0usize].field_type, span)
            builder.emit_value(Operation.LoadField(list_p, 0usize, l_place.slot), ptr_dt, span)
            let lb_ptr = try builder.pop_value(span)
            builder.emit(Operation.LoadField(list_p, 1usize, l_place.slot), Scalar.Usize, span)
            let lb_len = try builder.pop_value(span)
            builder.emit_value(Operation.Ext(ExtOp.make(8u8, DataType.BorrowedBytes, lb_ptr.slot, lb_len.slot)), DataType.BorrowedBytes, span)
            let lp = try builder.pop_value(span)
            builder.emit_value(Operation.LoadField(list_p, 0usize, r_place.slot), ptr_dt, span)
            let rb_ptr = try builder.pop_value(span)
            builder.emit(Operation.LoadField(list_p, 1usize, r_place.slot), Scalar.Usize, span)
            let rb_len = try builder.pop_value(span)
            builder.emit_value(Operation.Ext(ExtOp.make(8u8, DataType.BorrowedBytes, rb_ptr.slot, rb_len.slot)), DataType.BorrowedBytes, span)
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
            let fdt = try field_data_type(fields[fi].field_type, span)
            let l_slot = cur_l.slot
            let r_slot = cur_r.slot
            let l_save = cur_l
            let r_save = cur_r
            let lf = if l_is_place {
                if let DataType.Product(fp) = fdt, !checked[fp.module_index].products[fp.index].copyable {
                    builder.emit_value(Operation.ProjectStorage(prod, fi, l_slot), DataType.ReadProductPlace(fp), span)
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
                if let DataType.Product(fp) = fdt, !checked[fp.module_index].products[fp.index].copyable {
                    builder.emit_value(Operation.ProjectStorage(prod, fi, r_slot), DataType.ReadProductPlace(fp), span)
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
    if let DataType.Enumeration(eid) = left.value_type {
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
    throw LoweringError.Unsupported(span)
}
