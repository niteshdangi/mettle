import nylon_foundation.{ Span }
import nylon_frontend.{ Binding, BodyFacts }
import nylon_ir.{ ExtOp, Operation }
import nylon_syntax.{ NodeId, NodeKind, Parsed }
import nylon_types.{ Scalar }
import super.{ Builder, LoweringError, Work, child, value_type }

internal module utf8_encoding;
internal module byte_views;
internal module integer_math;
internal module scalar_methods;
internal module hashing;
internal module text_ops;
internal module pointer_intrinsics;
internal module comparisons;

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
        present(Binding.AtomicPointerOp(flag, _)) => {
            let order = try builder.pop_value(span)
            let value = try builder.pop_value(span)
            let address = try builder.pop_value(span)
            let ty = if flag == 1u8 { nylon_types.DataType.from_scalar(Scalar.Unit) }
                else { let present(pointer) = fact.pointer else { throw LoweringError.Inconsistent(span) }; builder.types.thin_pointer(pointer) }
            builder.emit_value(Operation.Ext(ExtOp.make(91u8, ty, address.slot, value.slot, order.slot, flag)), ty, span)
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
