import alloc.vec.{ List }
import nylon_frontend.{ Binding, BodyFacts, CheckedModule, SourceFile }
import nylon_ir.{ ExtOp, FunctionId, Instruction, Operation, Terminator }
import nylon_syntax.{ NodeId, NodeKind, Parsed }
import nylon_types.{ CopyPayload, DataType, PointerAccess, Scalar }
import nylon_frontend as frontend
import super.super.{ Builder, LoweringError, UnsupportedReason, owns_value, value_type }
import super.super.places.{ storage_place }
import super.super.coercions.{ coerce_call_arg, coerce_value_to }
import super.hashing.{ lower_hash_write }
import super.integer_math.{ lower_ascii_case_in_place, lower_carrying_mul_add }
import super.scalar_methods.{ lower_scalar_method }
import super.text_ops.{ lower_text_iter_next, lower_text_split }
import alloc.vec.{ with_capacity }
import nylon_ir.{ Arithmetic, Bitwise, Comparison, Shift }
import nylon_types.{ FieldType, Pointee, SliceBacking, SliceElement, TypeId }
import super.super.{ LocalEvent, Value, address_value, binary, child, emit_zero_value, operator, parameter_value }
import super.super.patterns.{ field_data_type, split_owned_product }
import super.byte_views.{ lower_byte_view_op }
import super.comparisons.{ is_bound_root, lower_value_cmp }
import super.text_ops.{ field_type_at }
import super.utf8_encoding.{ encode_char_utf8_bytes }
import nylon_frontend.{ MutArgument }
import super.super.places.{ cell_like, cell_payload_place, list_element_pointer }
import super.super.values.equality.{ lower_value_eq }
import super.{ scalar_byte_size }


internal fn lower_ptr_intrinsic<region r>(mut builder: Builder<region r>, read source: SourceFile, read parsed: Parsed, read checked: List<CheckedModule>, read expressions: BodyFacts, read signature: frontend.Function, id: NodeId): Unit throws LoweringError {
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
            if id.module_index >= checked.len() || id.index >= checked[id.module_index].products.len() { throw LoweringError.Unsupported(span, UnsupportedReason.ProductMissing) }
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
                    if checked[id.module_index].products[id.index].destructor.is_present() { throw LoweringError.Unsupported(span, UnsupportedReason.DestructorProduct) }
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
                    throw LoweringError.Unsupported(span, UnsupportedReason.LayoutUnavailable)
                }
                if lay.size != 16u64 { throw LoweringError.Unsupported(span, UnsupportedReason.ViewLayoutSize) }
                if builder.types.stored_type(operand.value_type).is_present() {
                    builder.emit_value(Operation.Ext(ExtOp.make(5u8, target, operand.slot)), target, span)
                } else if let present(root) = operand.root {
                    if checked[id.module_index].products[id.index].destructor.is_present() {
                        throw LoweringError.Unsupported(span, UnsupportedReason.DestructorProduct)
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
                throw LoweringError.Unsupported(span, UnsupportedReason.LayoutUnavailable)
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
        if tuple_id.module_index >= checked.len() || tuple_id.index >= checked[tuple_id.module_index].products.len() { throw LoweringError.Unsupported(span, UnsupportedReason.ProductMissing) }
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
            if gp.module_index >= checked.len() || gp.index >= checked[gp.module_index].products.len() { throw LoweringError.Unsupported(span, UnsupportedReason.ProductMissing) }
            let gfields = read checked[gp.module_index].products[gp.index].fields
            if cell_prod.module_index >= checked.len() || cell_prod.index >= checked[cell_prod.module_index].products.len() { throw LoweringError.Unsupported(span, UnsupportedReason.ProductMissing) }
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
