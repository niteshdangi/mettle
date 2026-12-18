import alloc.vec.{ List, with_capacity }
import nylon_foundation.{ Diagnostics, Span }
import nylon_frontend.{ Binding, BodyFacts, CheckedModule, IntegerMethod, SourceFile, SourceModule, source_file }
import nylon_frontend as frontend
import nylon_ir.{ Arithmetic, ArrayArgument, Bitwise, Comparison, Edge, ExtOp, FunctionId, Instruction, Operation, StaticId, Terminator }
import nylon_syntax.{ NodeId, NodeKind, Parsed, text_literal }
import nylon_types.{ CopyPayload, DataType, FieldType, Pointee, PointerAccess, ProductId, Scalar, ScalarArray, SliceBacking, SliceElement }
import super.{ Builder, LocalEvent, LoweringError, Value, Work, binary, callee_param_names, child, coerce_call_arg, emit_zero_value, lower_bytes_eq, operator, owns_value, spill_store_value, store_builtin_scalar, unwrap_byte_list_chain, value_type }
import super.places.{ lower_read_slice_element, storage_place }
import super.intrinsics.{ lower_mixed_sequence_eq, lower_structural_order }
import super.match_arms.optional_cell_pointer;
import super.patterns.{ field_data_type }
import super.unions.{ is_union, union_construct, union_field_type, union_load, union_store }

pub parent fn lower_value_work<region r>(mut builder: Builder<region r>, task: Work, read sources: List<SourceModule>,
    read source: SourceFile, read parsed: Parsed, read expressions: BodyFacts,
    read checked: List<CheckedModule>): Unit throws LoweringError {
    match task {
        Work.Binary(id) => { try lower_binary(mut builder, source, parsed, expressions, checked, id) },
        Work.UnaryOperator(target, span) => {
            let operand = try builder.pop_value(span)
            let parameters = read checked[target.module_index].functions[target.index].parameters
            let ret = checked[target.module_index].functions[target.index].result
            if parameters.len() != 1usize { throw LoweringError.Inconsistent(span) }
            let arg = try comparison_operand(mut builder, operand, parameters[0usize], span)
            builder.emit_value(Operation.Call(target, alloc.vec.from_array([arg.slot])), ret, span)
            if owns_value(checked, builder.types, ret) { try builder.protect(ret, span) }
            let result = try builder.pop_value(span)
            if operator_borrows(builder, parameters[0usize]) { drop_unbound_operand(mut builder, operand, span) }
            builder.values.push(result)
        },
        Work.CompoundOperator(target, span) => {
            let place = try builder.pop_value(span)
            let operand = try builder.pop_value(span)
            let parameters = read checked[target.module_index].functions[target.index].parameters
            let ret = checked[target.module_index].functions[target.index].result
            if parameters.len() != 2usize { throw LoweringError.Inconsistent(span) }
            var temp_forget_roots = List<usize>()
            let self_arg = if let present(coerced) = try coerce_call_arg(mut builder, checked, place, parameters[0usize], span.begin, span, mut temp_forget_roots) {
                coerced
            } else { place }
            let arg = try comparison_operand(mut builder, operand, parameters[1usize], span)
            builder.emit_value(Operation.Call(target, alloc.vec.from_array([self_arg.slot, arg.slot])), ret, span)
            let result = try builder.pop_value(span)
            if operator_borrows(builder, parameters[1usize]) { drop_unbound_operand(mut builder, operand, span) }
            builder.values.push(result)
        },
        Work.Negate(span) => {
            let operand = try builder.pop_value(span)
            let scalar = try operand.scalar(span)
            if scalar.is_float() {
                builder.emit(Operation.Negate(scalar, operand.slot), scalar, span)
            } else {
                if !scalar.is_signed() { throw LoweringError.Inconsistent(span) }
                builder.emit(Operation.Integer(scalar, 0u128), scalar, span)
                let zero = try builder.pop_value(span)
                builder.emit(Operation.Arithmetic(Arithmetic.Subtract, scalar, zero.slot, operand.slot), scalar, span)
            }
        },
        Work.Complement(span) => {
            let operand = try builder.pop_value(span)
            let scalar = try operand.scalar(span)
            if scalar.is(Scalar.Bool) {
                builder.emit(Operation.Boolean(false), scalar, span)
                let zero = try builder.pop_value(span)
                builder.emit(Operation.Compare(Comparison.Equal, scalar, operand.slot, zero.slot), scalar, span)
            } else {
                let width = scalar.integer_width()
                if width == 0u32 { throw LoweringError.Inconsistent(span) }
                builder.emit(Operation.Integer(scalar, scalar.integer_mask()), scalar, span)
                let mask = try builder.pop_value(span)
                builder.emit(Operation.Bitwise(Bitwise.Xor, scalar, operand.slot, mask.slot), scalar, span)
            }
        },
        Work.Cast(id) => {
            let span = parsed.nodes[id.index as usize].span
            let operand = try builder.pop_value(span)
            let present(fact) = expressions.expression(id) else { throw LoweringError.Inconsistent(span) }
            let present(target) = fact.scalar else { throw LoweringError.Inconsistent(span) }
            if let present(Binding.EnumCast(enum_id)) = fact.binding {
                let present(rep) = checked[enum_id.module_index].enumerations[enum_id.index].representation.tag() else {
                    throw LoweringError.Inconsistent(span)
                }
                builder.emit(Operation.Cast(rep, target, operand.slot), target, span)
            } else {
                builder.emit(Operation.Cast(try operand.scalar(span), target, operand.slot), target, span)
            }
        },
        Work.Call(id, count) => { try lower_call(mut builder, sources, source, parsed, expressions, checked, id, count) },
        Work.StackSlice(id, literal) => {
            let span = parsed.nodes[id.index as usize].span
            let present(fact) = expressions.expression(id) else { throw LoweringError.Inconsistent(span) }
            let present(vt) = fact.view else { throw LoweringError.Inconsistent(span) }
            let present((vt_se, vt_sb)) = builder.types.tracked_slice_of(vt) else { throw LoweringError.Inconsistent(span) }
            let SliceElement.Product(element) = vt_se else { throw LoweringError.Inconsistent(span) }
            let SliceBacking.Temporary(site) = vt_sb else { throw LoweringError.Inconsistent(span) }
            let array = parsed.nodes[literal.index as usize]
            let count = (array.children.end - array.children.begin) as usize
            var operands = with_capacity<usize>(count)
            for _ in 0usize..count { operands.push((try builder.pop_value(span)).slot) }
            operands.reverse()
            let slice_ty = builder.types.tracked_slice(SliceElement.Product(element), SliceBacking.Temporary(site))
            builder.emit_value(Operation.StackSlice(site, element, take operands), slice_ty, span)
        },
        Work.FormatRecipe(id) => { try lower_format_recipe(mut builder, source, parsed, expressions, checked, id) },
        Work.CallWithArrays(id, has_receiver) => {
            let item = parsed.nodes[id.index as usize]
            let at = item.span
            let present(fact) = expressions.expression(id) else { throw LoweringError.Inconsistent(at) }
            let present(Binding.Function(target) | Binding.ValueReceiverCall(target)) = fact.binding else {
                throw LoweringError.Inconsistent(at)
            }
            let present(result) = value_type(mut builder.types, fact) else { throw LoweringError.Inconsistent(at) }
            let arguments_node = parsed.nodes[child(parsed, item, 1usize).index as usize]
            let first = has_receiver as usize
            var arguments = List<usize>()
            var arrays = List<ArrayArgument>()
            var position = arguments_node.children.end
            while position > arguments_node.children.begin {
                position -= 1u32
                let arg = parsed.children[position as usize]
                if let present(arg_fact) = expressions.expression(arg),
                    let present(Binding.ArrayArgument(literal)) = arg_fact.binding {
                    let present(av) = arg_fact.view else { throw LoweringError.Inconsistent(at) }
                    let present((av_se, av_sb)) = builder.types.tracked_slice_of(av) else { throw LoweringError.Inconsistent(at) }
                    let SliceElement.Product(element) = av_se else { throw LoweringError.Inconsistent(at) }
                    let SliceBacking.Anonymous = av_sb else { throw LoweringError.Inconsistent(at) }
                    let array = parsed.nodes[literal.index as usize]
                    let count = (array.children.end - array.children.begin) as usize
                    var values = with_capacity<usize>(count)
                    for _ in 0usize..count { values.push((try builder.pop_value(at)).slot) }
                    values.reverse()
                    arrays.push(ArrayArgument((position - arguments_node.children.begin) as usize + first,
                        element, take values))
                } else { arguments.push((try builder.pop_value(at)).slot) }
            }
            if has_receiver { arguments.push((try builder.pop_value(at)).slot) }
            arguments.reverse()
            arrays.reverse()
            builder.emit_value(Operation.CallWithArrays(FunctionId(target.module_index, target.index),
                take arguments, take arrays), result, at)
        },
        Work.IntegerMethod(method, span) => {
            let right = if let IntegerMethod.TrailingZeros = method { none }
                else { present((try builder.pop_value(span)).slot) }
            let left = try builder.pop_value(span)
            let scalar = try left.scalar(span)
            let op = match method {
                IntegerMethod.TrailingZeros => Operation.TrailingZeros(scalar, left.slot),
                IntegerMethod.WrappingAdd => Operation.WrappingAdd(scalar, left.slot, right.or_panic()),
                IntegerMethod.WrappingSub => Operation.WrappingSub(scalar, left.slot, right.or_panic()),
                IntegerMethod.WrappingMul => Operation.WrappingMul(scalar, left.slot, right.or_panic()),
                IntegerMethod.RotateRight => Operation.RotateRight(scalar, left.slot, right.or_panic())
            }
            builder.emit(take op, method.result_type(scalar), span)
        },
        Work.IntegerBigEndianBytes(span) => {
            let value = try builder.pop_value(span)
            let scalar = try value.scalar(span)
            let array = ScalarArray(Scalar.U8, (scalar.integer_width() / 8u32) as usize)
            let arr_ty = builder.types.array_data(array)
            builder.emit_value(Operation.IntegerBigEndianBytes(scalar, value.slot), arr_ty, span)
        },
        _ => { throw LoweringError.Inconsistent(Span(0, 0, 0)) }
    }
}

pub parent fn lower_aggregate_work<region r>(mut builder: Builder<region r>, task: Work, read source: SourceFile,
    read parsed: Parsed, read expressions: BodyFacts, read checked: List<CheckedModule>): Unit throws LoweringError {
    match task {
        Work.ArrayLiteral(id) => {
            let item = parsed.nodes[id.index as usize]
            let present(fact) = expressions.expression(id) else { throw LoweringError.Inconsistent(item.span) }
            let arr_vt = value_type(mut builder.types, fact)
            if let present(vty) = arr_vt, let present(array) = builder.types.array_of(vty) {
                let op = if item.kind.is(NodeKind.Repeat) {
                    let element = try builder.pop_value(item.span)
                    Operation.RepeatArray(array, element.slot)
                } else {
                    var elements = with_capacity<usize>(array.count)
                    for _ in 0usize..array.count {
                        let element = try builder.pop_value(item.span)
                        elements.push(element.slot)
                    }
                    elements.reverse()
                    Operation.ConstructArray(array, take elements)
                }
                let arr_ty = builder.types.array_data(array)
                builder.emit_value(take op, arr_ty, item.span)
            } else if let present(vty) = arr_vt, let present((se, _)) = builder.types.slice_of(vty) {
                if item.kind.is(NodeKind.Repeat) {
                    let raw_elem = try builder.pop_value(item.span)
                    var elem_v = if raw_elem.root.is_present() { try builder.take_value(raw_elem, item.span) } else { raw_elem }
                    if let SliceElement.Optional(cp) = se {
                        if builder.types.optional_payload_of(elem_v.value_type).is_none() {
                            let opt_ty = builder.types.optional_data(cp)
                            builder.emit_value(Operation.ConstructOptional(cp, present(elem_v.slot)), opt_ty, item.span)
                            elem_v = try builder.pop_value(item.span)
                        }
                    }
                    if item.children.end - item.children.begin < 2u32 { throw LoweringError.Inconsistent(item.span) }
                    let cnt_id = child(parsed, item, 1usize)
                    let present(cf) = expressions.expression(cnt_id) else { throw LoweringError.Inconsistent(item.span) }
                    let present(bits) = cf.integer else { throw LoweringError.Inconsistent(item.span) }
                    let repeat_count = bits as usize
                    var elements = with_capacity<usize>(repeat_count)
                    let elem_slot = elem_v.slot
                    for _ in 0usize..repeat_count { let s = elem_slot; elements.push(s) }
                    let slice_ty = builder.types.backing_view(SliceBacking.Anonymous, se)
                    builder.emit_value(Operation.SliceLiteral(se, take elements), slice_ty, item.span)
                } else {
                    let count = (item.children.end - item.children.begin) as usize
                    var elements = with_capacity<usize>(count)
                    var owned_els = List<Value>()
                    for _ in 0usize..count {
                        let raw_el = try builder.pop_value(item.span)
                        let is_opt = builder.types.optional_payload_of(raw_el.value_type).is_present()
                        var el_slot = if raw_el.root.is_present() {
                            let b = try builder.read_value(raw_el, item.span, false)
                            owned_els.push(raw_el)
                            b.slot
                        } else { raw_el.slot }
                        if let SliceElement.Optional(cp) = se {
                            if !is_opt {
                                let opt_ty = builder.types.optional_data(cp)
                                builder.emit_value(Operation.ConstructOptional(cp, present(el_slot)), opt_ty, item.span)
                                let opt_v = try builder.pop_value(item.span)
                                el_slot = opt_v.slot
                            }
                        }
                        elements.push(el_slot)
                    }
                    elements.reverse()
                    owned_els.reverse()
                    for owned_el in owned_els.as_slice() {
                        builder.track_temporary(owned_el)
                    }
                    let slice_ty = builder.types.backing_view(SliceBacking.Anonymous, se)
                    builder.emit_value(Operation.SliceLiteral(se, take elements), slice_ty, item.span)
                }
            } else {
                throw LoweringError.Inconsistent(item.span)
            }
        },
        Work.ListEnd(is_last, at) => {
            let base = try builder.pop_value(at)
            let present(list_id) = builder.types.product_or_place(base.value_type) else { throw LoweringError.Inconsistent(at) }
            let fields = read checked[list_id.module_index].products[list_id.index].fields
            if fields.len() != 4usize { throw LoweringError.Inconsistent(at) }
            let present(fpt) = builder.types.field_pointer_of(fields[0usize].field_type) else { throw LoweringError.Inconsistent(at) }
            let elem_pt = fpt.pointee
            let cp = match elem_pt {
                Pointee.Scalar(scalar) => CopyPayload.Scalar(scalar),
                Pointee.Product(product) =>
                    if checked[product.module_index].products[product.index].copyable {
                        CopyPayload.Product(product)
                    } else {
                        CopyPayload.ReadProduct(product)
                    },
                Pointee.Enumeration(enumeration) =>
                    if checked[enumeration.module_index].enumerations[enumeration.index].copyable {
                        CopyPayload.Enumeration(enumeration)
                    } else {
                        CopyPayload.ReadEnumeration(enumeration)
                    },
                Pointee.Store(id) => CopyPayload.Store(id),
                _ => { throw LoweringError.Inconsistent(at) }
            }
            let elem_ty = builder.types.pointee_value_type(elem_pt)
            let opt_ty = builder.types.optional_data(cp)
            let place = if base.root.is_present() { try builder.read_value(base, at, false) } else { base }
            let ptr_dt = try field_data_type(mut builder.types, fields[0usize].field_type, at)
            builder.emit_value(Operation.LoadField(list_id, 0usize, place.slot), ptr_dt, at)
            let ptr_v = try builder.pop_value(at)
            builder.emit_value(Operation.LoadField(list_id, 1usize, place.slot), DataType.from_scalar(Scalar.Usize), at)
            let len_v = try builder.pop_value(at)
            builder.emit(Operation.Integer(Scalar.Usize, 0u128), Scalar.Usize, at)
            let zero_v = try builder.pop_value(at)
            builder.emit(Operation.Compare(Comparison.Equal, Scalar.Usize, len_v.slot, zero_v.slot), Scalar.Bool, at)
            let is_empty = try builder.pop_value(at)
            let done = builder.continuation(present(opt_ty), at)
            let base_vals = builder.values.len()
            let empty_blk = builder.continuation(none, at)
            let go_empty = builder.edge(empty_blk)
            builder.values.push(ptr_v)
            builder.values.push(len_v)
            let some_blk = builder.continuation(none, at)
            let go_some = builder.edge(some_blk)
            builder.values.truncate(base_vals)
            builder.close(Terminator.Branch(is_empty.slot, take go_empty, take go_some))
            builder.enter(empty_blk)
            builder.emit_value(Operation.ConstructOptional(cp, none), opt_ty, at)
            let empty_join = builder.edge(done)
            builder.close(Terminator.Jump(take empty_join))
            builder.enter(some_blk)
            let pointer = builder.values[base_vals]
            let length = builder.values[base_vals + 1usize]
            builder.values.truncate(base_vals)
            let index = if is_last {
                builder.emit(Operation.Integer(Scalar.Usize, 1u128), Scalar.Usize, at)
                let one = try builder.pop_value(at)
                builder.emit(Operation.Arithmetic(Arithmetic.Subtract, Scalar.Usize, length.slot, one.slot), Scalar.Usize, at)
                try builder.pop_value(at)
            } else {
                builder.emit(Operation.Integer(Scalar.Usize, 0u128), Scalar.Usize, at)
                try builder.pop_value(at)
            }
            builder.emit_value(Operation.Ext(ExtOp.make(4u8, elem_ty, pointer.slot, index.slot)), ptr_dt, at)
            let element_pointer = try builder.pop_value(at)
            let element = if let CopyPayload.ReadProduct(rp_id) = cp {
                let rp_ty = builder.types.place(Pointee.Product(rp_id), PointerAccess.Read)
                builder.emit_value(Operation.Ext(ExtOp.make(3u8, rp_ty, element_pointer.slot)), rp_ty, at)
                try builder.pop_value(at)
            } else if let CopyPayload.ReadEnumeration(re_id) = cp {
                let re_ty = builder.types.place(Pointee.Enumeration(re_id), PointerAccess.Read)
                builder.emit_value(Operation.Ext(ExtOp.make(3u8, re_ty, element_pointer.slot)), re_ty, at)
                try builder.pop_value(at)
            } else {
                builder.emit_value(Operation.Ext(ExtOp.make(5u8, elem_ty, element_pointer.slot)), elem_ty, at)
                try builder.pop_value(at)
            }
            builder.emit_value(Operation.ConstructOptional(cp, present(element.slot)), opt_ty, at)
            let some_join = builder.edge(done)
            builder.close(Terminator.Jump(take some_join))
            builder.enter(done)
        },
        _ => { throw LoweringError.Inconsistent(Span(0, 0, 0)) }
    }
}

pub parent fn lower_assignment<region r>(mut builder: Builder<region r>, read source: SourceFile, read parsed: Parsed, read expressions: BodyFacts, read signature: frontend.Function, read checked: List<CheckedModule>, id: NodeId): Unit throws LoweringError {
    let item = parsed.nodes[id.index as usize]
    let at = item.span
    let present(fact) = expressions.expression(id) else { throw LoweringError.Inconsistent(at) }
    let spelling = try operator(source, item)
    if let present(Binding.ListIndex(product)) = fact.binding {
        let idx_val = try builder.pop_value(at)
        let val = try builder.pop_value(at)
        // Copied out: the popped value is a view of the stack that the lowering below writes.
        let val_slot = val.slot
        let val_type = val.value_type
        let element_type = val.value_type
        let val_root = val.root
        var target = child(parsed, item, 0usize)
        while parsed.nodes[target.index as usize].kind.is(NodeKind.Group) {
            target = child(parsed, parsed.nodes[target.index as usize], 0usize)
        }
        let base_id = child(parsed, parsed.nodes[target.index as usize], 0usize)
        let base = try storage_place(mut builder, source, parsed, checked, expressions, signature, base_id)
        // Indexing ends the block, so the value is moved out only afterwards: a moved owned value
        // cannot stay live across blocks. It travels on the value stack meanwhile.
        let raw_val_ty = if let present(stored) = builder.types.stored_type(element_type) { stored } else { element_type }
        builder.values.push(Value(val_slot, val_type, val_root))
        let (elem_ptr, _) = try super.emit_collection_index(mut builder, checked, product, base, true, idx_val, raw_val_ty, at)
        let held = try builder.pop_value(at)
        var raw_val = try builder.take_value(held, at)
        if let present(rst) = builder.types.stored_type(raw_val.value_type) {
            builder.emit_value(Operation.Ext(ExtOp.make(5u8, rst, raw_val.slot)), rst, at)
            raw_val = try builder.pop_value(at)
        }
        if spelling != b"=" {
            builder.emit_value(Operation.Ext(ExtOp.make(5u8, raw_val.value_type, elem_ptr.slot)), raw_val.value_type, at)
            let cur_val = try builder.pop_value(at)
            let operation = try binary(builder.types, read spelling[0usize..spelling.len() - 1usize], cur_val, raw_val, at)
            builder.emit(take operation, try cur_val.scalar(at), at)
            raw_val = try builder.pop_value(at)
        }
        builder.emit(Operation.Ext(ExtOp.make(6u8, raw_val.value_type, elem_ptr.slot, raw_val.slot)), Scalar.Unit, at)
        return
    }
    let element = if let present(Binding.ArrayIndex(_) | Binding.MutableSliceIndex) = fact.binding {
        present(try builder.pop_value(at))
    } else { none }
    let right = try builder.pop_value(at)
    if let present(Binding.LoadField(owner, member)) = fact.binding {
        var target = child(parsed, item, 0usize)
        while parsed.nodes[target.index as usize].kind.is(NodeKind.Group) {
            target = child(parsed, parsed.nodes[target.index as usize], 0usize)
        }
        var parent_id = child(parsed, parsed.nodes[target.index as usize], 0usize)
        while parsed.nodes[parent_id.index as usize].kind.is(NodeKind.Group) {
            parent_id = child(parsed, parsed.nodes[parent_id.index as usize], 0usize)
        }
        if let present(parent_fact) = expressions.expression(parent_id) {
            let slot = match parent_fact.binding {
                present(Binding.Local(index)) => present(index),
                present(Binding.Parameter(index)) => present(signature.local_count + index),
                _ => none
            }
            if let present(root) = slot, let present(first) = builder.split_local(root) {
                let field = first + member
                let position = try builder.local_position(field, at)
                let present(dest) = builder.locals[position].value.root else { throw LoweringError.Inconsistent(at) }
                if right.root != present(dest) {
                    builder.blocks[builder.current].instructions.push(Instruction(Operation.DropOwned(dest), at))
                    let raw = try builder.take_value(right, at)
                    builder.blocks[builder.current].instructions.push(Instruction(Operation.InitOwned(dest, raw.slot), at))
                }
                builder.blocks[builder.current].locals.push(LocalEvent.Assign(field, at))
                builder.emit(Operation.Unit, Scalar.Unit, at)
                return
            }
        }
        let base = try storage_place(mut builder, source, parsed, checked, expressions, signature, child(parsed, parsed.nodes[target.index as usize], 0usize), true)
        if is_union(builder.types, owner) {
            if let present(parent_fact) = expressions.expression(parent_id), let present(Binding.Local(root)) = parent_fact.binding {
                if spelling != b"=" { builder.emit_field_event_read(root, member, parsed.nodes[target.index as usize].span) }
                builder.emit_field_event_assign(root, member, at)
            }
            if spelling != b"=" {
                let current = try union_load(mut builder, checked, owner, member, base, at)
                let operation = try binary(builder.types, read spelling[0usize..spelling.len() - 1usize], current, right, at)
                builder.emit(take operation, try current.scalar(at), at)
                let updated = try builder.pop_value(at)
                try union_store(mut builder, checked, owner, member, base, updated, at)
            } else { try union_store(mut builder, checked, owner, member, base, right, at) }
            builder.emit(Operation.Unit, Scalar.Unit, at)
            return
        }
        if let present(parent_fact) = expressions.expression(parent_id), let present(Binding.Local(root)) = parent_fact.binding {
            if spelling != b"=" { builder.emit_field_event_read(root, member, parsed.nodes[target.index as usize].span) }
            builder.emit_field_event_assign(root, member, at)
        }
        var raw_right = try builder.take_value(right, at)
        if spelling != b"=" {
            let fty = try field_data_type(mut builder.types, checked[owner.module_index].products[owner.index].fields[member].field_type, at)
            builder.emit_value(Operation.LoadField(owner, member, base.slot), fty, at)
            let cur_val = try builder.pop_value(at)
            let operation = try binary(builder.types, read spelling[0usize..spelling.len() - 1usize], cur_val, raw_right, at)
            builder.emit(take operation, try cur_val.scalar(at), at)
            raw_right = try builder.pop_value(at)
        }
        builder.emit(Operation.Ext(ExtOp(17u8, 0u8, 1u8, Scalar.Unit, owner.module_index, owner.index, base.slot, raw_right.slot, member)), Scalar.Unit, at)
        return
    }
    if let present(Binding.ReplaceOptionalCell(storage, payload)) = fact.binding {
        let present(root) = right.root else { throw LoweringError.Inconsistent(at) }
        let pointer = try optional_cell_pointer(mut builder, storage, payload, at)
        builder.emit(Operation.ReplaceOptionalCell(payload, pointer.slot, root), Scalar.Unit, at)
        return
    }
    if let present(Binding.InitializeResultField(product, member)) = fact.binding {
        if builder.types.is_read_place(right.value_type) { throw LoweringError.Unsupported(at) }
        var raw = try builder.take_value(right, at)
        if let present(rp) = builder.types.mut_product_place(raw.value_type) {
            let fty = try field_data_type(mut builder.types, checked[product.module_index].products[product.index].fields[member].field_type, at)
            if fty.is(builder.types.product_data(rp)) {
                builder.emit_value(Operation.Ext(ExtOp.make(5u8, fty, raw.slot)), fty, at)
                raw = try builder.pop_value(at)
            }
        }
        builder.emit(Operation.InitializeResultField(product, member, raw.slot), Scalar.Unit, at)
        return
    }
    if right.root.is_present(), let present(Binding.ProjectPlace(owner, member) | Binding.Project(owner, member)) = fact.binding {
        var target = child(parsed, item, 0usize)
        while parsed.nodes[target.index as usize].kind.is(NodeKind.Group) {
            target = child(parsed, parsed.nodes[target.index as usize], 0usize)
        }
        let base = try storage_place(mut builder, source, parsed, checked, expressions, signature, child(parsed, parsed.nodes[target.index as usize], 0usize), true)
        if is_union(builder.types, owner) {
            var p_id = child(parsed, parsed.nodes[target.index as usize], 0usize)
            while parsed.nodes[p_id.index as usize].kind.is(NodeKind.Group) {
                p_id = child(parsed, parsed.nodes[p_id.index as usize], 0usize)
            }
            if let present(pf) = expressions.expression(p_id), let present(Binding.Local(root)) = pf.binding {
                builder.emit_field_event_assign(root, member, at)
            }
            let raw = try builder.take_value(right, at)
            try union_store(mut builder, checked, owner, member, base, raw, at)
            builder.emit(Operation.Unit, Scalar.Unit, at)
            return
        }
        var p_id = child(parsed, parsed.nodes[target.index as usize], 0usize)
        while parsed.nodes[p_id.index as usize].kind.is(NodeKind.Group) {
            p_id = child(parsed, parsed.nodes[p_id.index as usize], 0usize)
        }
        if let present(pf) = expressions.expression(p_id), let present(Binding.Local(root)) = pf.binding {
            builder.emit_field_event_assign(root, member, at)
        }
        let raw_right = try builder.take_value(right, at)
        builder.emit(Operation.Ext(ExtOp(17u8, 0u8, 1u8, Scalar.Unit, owner.module_index, owner.index, base.slot, raw_right.slot, member)), Scalar.Unit, at)
        return
    }
    let position = if let present(Binding.Local(slot)) = fact.binding {
        present(try builder.local_position(slot, at))
    } else { none }
    let destination = if let present(place) = element { place }
        else if let present(index) = position { builder.locals[index].value }
        else if let present(Binding.Parameter(index)) = fact.binding {
            builder.emit_value(Operation.Parameter(index), signature.parameters[index], at)
            try builder.pop_value(at)
        } else if let present(Binding.StaticScalar(slot)) = fact.binding {
            let scalar = try right.scalar(at)
            builder.emit_value(Operation.StaticAddress(StaticId(slot)), builder.types.place(Pointee.Scalar(scalar), PointerAccess.Mut), at)
            try builder.pop_value(at)
        } else if let present(Binding.ProjectPlace(_, member) | Binding.Project(_, member)) = fact.binding {
            var target = child(parsed, item, 0usize)
            while parsed.nodes[target.index as usize].kind.is(NodeKind.Group) {
                target = child(parsed, parsed.nodes[target.index as usize], 0usize)
            }
            if parsed.nodes[target.index as usize].kind.is(NodeKind.Field) {
                var p_id = child(parsed, parsed.nodes[target.index as usize], 0usize)
                while parsed.nodes[p_id.index as usize].kind.is(NodeKind.Group) {
                    p_id = child(parsed, parsed.nodes[p_id.index as usize], 0usize)
                }
                if let present(pf) = expressions.expression(p_id), let present(Binding.Local(root)) = pf.binding {
                    if spelling != b"=" { builder.emit_field_event_read(root, member, parsed.nodes[target.index as usize].span) }
                    builder.emit_field_event_assign(root, member, at)
                }
            }
            try storage_place(mut builder, source, parsed, checked, expressions, signature, child(parsed, item, 0usize), true)
        } else if parsed.nodes[child(parsed, item, 0usize).index as usize].kind.is(NodeKind.Field) {
            let base_f = child(parsed, item, 0usize)
            let f_node = parsed.nodes[base_f.index as usize]
            let owner_place = try storage_place(mut builder, source, parsed, checked, expressions, signature, child(parsed, f_node, 0usize), true)
            if let present(ff) = expressions.expression(base_f),
                let present(Binding.Project(owner, member) | Binding.ProjectPlace(owner, member) | Binding.LoadField(owner, member)) = ff.binding {
                var p_id = child(parsed, f_node, 0usize)
                while parsed.nodes[p_id.index as usize].kind.is(NodeKind.Group) {
                    p_id = child(parsed, parsed.nodes[p_id.index as usize], 0usize)
                }
                if let present(pf) = expressions.expression(p_id), let present(Binding.Local(root)) = pf.binding {
                    if spelling != b"=" { builder.emit_field_event_read(root, member, f_node.span) }
                    builder.emit_field_event_assign(root, member, at)
                }
                var raw_right = try builder.take_value(right, at)
                if spelling != b"=" {
                    let fty = try field_data_type(mut builder.types, checked[owner.module_index].products[owner.index].fields[member].field_type, at)
                    builder.emit_value(Operation.LoadField(owner, member, owner_place.slot), fty, at)
                    let cur_val = try builder.pop_value(at)
                    let operation = try binary(builder.types, read spelling[0usize..spelling.len() - 1usize], cur_val, raw_right, at)
                    builder.emit(take operation, try cur_val.scalar(at), at)
                    raw_right = try builder.pop_value(at)
                }
                builder.emit(Operation.Ext(ExtOp(17u8, 0u8, 1u8, Scalar.Unit, owner.module_index, owner.index, owner_place.slot, raw_right.slot, member)), Scalar.Unit, at)
                return
            }
            throw LoweringError.Inconsistent(at)
        } else { throw LoweringError.Inconsistent(at) }
    if let present(Binding.Local(slot)) = fact.binding {
        let lhs = child(parsed, item, 0usize)
        let through_alias = if let present(left) = expressions.expression(lhs),
            let present(Binding.MutableAlias(_)) = left.binding { true } else { false }
        if spelling != b"=" || through_alias {
            let target = parsed.nodes[lhs.index as usize].span
            builder.blocks[builder.current].locals.push(LocalEvent.Read(slot, target))
            builder.emit_whole_read(slot, target)
        }
        builder.blocks[builder.current].locals.push(LocalEvent.Assign(slot, at))
        builder.emit_whole_assign(slot, at)
    }
    let value = if spelling == b"=" { right } else {
        // A destination the store below writes through a thin pointer (a tracked-slice element is
        // addressed by an untyped byte pointer, see `Work.ArrayIndex`) is read through it too, as
        // the element type, which the checker requires of the operand.
        let element_pointer = destination.root.is_none() && position.is_none() && builder.types.pointer_of(destination.value_type).is_present()
        let left = if element_pointer {
            let element_type = if let present(st) = builder.types.stored_type(right.value_type) { st } else { right.value_type }
            builder.emit_value(Operation.Ext(ExtOp.make(5u8, element_type, destination.slot)), element_type, at)
            try builder.pop_value(at)
        } else { try builder.load(destination, at) }
        let operation = try binary(builder.types, read spelling[0usize..spelling.len() - 1usize], left, right, at)
        builder.emit(take operation, try left.scalar(at), at)
        try builder.pop_value(at)
    }
    if let present(dest_root) = destination.root {
        if value.root != present(dest_root) {
            builder.blocks[builder.current].instructions.push(Instruction(Operation.DropOwned(dest_root), at))
            let raw = try builder.take_value(value, at)
            builder.blocks[builder.current].instructions.push(Instruction(Operation.InitOwned(dest_root, raw.slot), at))
        }
    } else if let present(_) = builder.types.pointer_of(destination.value_type), position.is_none() {
        let raw = try builder.take_value(value, at)
        builder.emit(Operation.Ext(ExtOp.make(6u8, raw.value_type, destination.slot, raw.slot)), Scalar.Unit, at)
        let _ = try builder.pop_value(at)
    } else if let present(st) = builder.types.stored_type(destination.value_type) {
        if owns_value(checked, builder.types, st) {
            var raw = try builder.take_value(value, at)
            if let present(rst) = builder.types.stored_type(raw.value_type) {
                builder.emit_value(Operation.Ext(ExtOp.make(5u8, rst, raw.slot)), rst, at)
                raw = try builder.pop_value(at)
            }
            builder.emit(Operation.Ext(ExtOp.make(6u8, raw.value_type, destination.slot, raw.slot)), Scalar.Unit, at)
            let _ = try builder.pop_value(at)
        } else { try builder.store(destination, value, at) }
    } else if let present(index) = position { builder.locals[index].value = value }
    else { throw LoweringError.Inconsistent(at) }
    builder.emit(Operation.Unit, Scalar.Unit, at)
}

fn comparison_bytes<region r>(mut builder: Builder<region r>, read checked: List<CheckedModule>, operand: Value,
    at: Span): Value? throws LoweringError {
    if builder.types.is_byte_view_data(operand.value_type) || builder.types.is_text_data(operand.value_type) { return present(operand) }
    if let present(rp) = builder.types.read_byte_product_of(operand.value_type) {
        let anon_bytes = builder.types.tracked_slice(SliceElement.Byte, SliceBacking.Anonymous)
        builder.emit_value(Operation.ProjectByteTail(rp, operand.slot), anon_bytes, at)
        return present(try builder.pop_value(at))
    }
    let present(id) = builder.types.product_or_place(operand.value_type) else { return none }
    let present(chain) = take unwrap_byte_list_chain(checked, builder.types, id) else { return none }
    var place = try builder.read_value(operand, at)
    if builder.types.stored_type(place.value_type).is_none() {
        try builder.address(place, at)
        place = try builder.pop_value(at)
    }
    for index in 1usize..chain.len() {
        let outer = chain[index - 1usize]
        let inner = chain[index]
        builder.emit_value(Operation.ProjectStorage(outer, 0usize, place.slot), builder.types.place(Pointee.Product(inner), PointerAccess.Read), at)
        place = try builder.pop_value(at)
    }
    let list = chain[chain.len() - 1usize]
    let pointer = try field_data_type(mut builder.types, checked[list.module_index].products[list.index].fields[0usize].field_type, at)
    builder.emit_value(Operation.LoadField(list, 0usize, place.slot), pointer, at)
    let bytes = try builder.pop_value(at)
    builder.emit(Operation.LoadField(list, 1usize, place.slot), Scalar.Usize, at)
    let length = try builder.pop_value(at)
    let anon_bytes = builder.types.tracked_slice(SliceElement.Byte, SliceBacking.Anonymous)
    builder.emit_value(Operation.Ext(ExtOp.make(8u8, anon_bytes, bytes.slot, length.slot)), anon_bytes, at)
    present(try builder.pop_value(at))
}

fn finish_byte_comparison<region r>(mut builder: Builder<region r>, left: Value, right: Value, at: Span): Unit throws LoweringError {
    let result = try builder.pop_value(at)
    for operand in [right, left] {
        if operand.root.is_none() { continue }
        var bound = false
        for binding in builder.locals.as_slice() {
            if binding.value.root == operand.root { bound = true; break }
        }
        if !bound { builder.drop_value(operand, at) }
    }
    builder.values.push(result)
}

pub parent fn lower_value_eq<region r>(mut builder: Builder<region r>, read checked: List<CheckedModule>, left_in: Value, right_in: Value,
    want_eq: bool, at: Span): Unit throws LoweringError {
    var left = left_in
    var right = right_in
    if let present(lbytes) = try comparison_bytes(mut builder, checked, left, at),
        let present(rbytes) = try comparison_bytes(mut builder, checked, right, at) {
        try lower_bytes_eq(mut builder, lbytes, rbytes, want_eq, at)
        try finish_byte_comparison(mut builder, left, right, at)
        return
    }
    if let present(st) = builder.types.stored_type(left.value_type), !owns_value(checked, builder.types, st) {
        left = try builder.load(left, at)
    }
    if let present(st) = builder.types.stored_type(right.value_type), !owns_value(checked, builder.types, st) {
        right = try builder.load(right, at)
    }
    if let present(sc) = left.value_type.scalar() {
        let cmp = if want_eq { Comparison.Equal } else { Comparison.NotEqual }
        builder.emit(Operation.Compare(cmp, sc, left.slot, right.slot), Scalar.Bool, at)
        return
    }
    if let present(_) = builder.types.pointer_of(left.value_type) {
        builder.emit(Operation.PointerEqual(want_eq, left.slot, right.slot), Scalar.Bool, at)
        return
    }
    if let present(owner) = builder.types.enumeration_or_read_place(left.value_type) {
        let enum_def = read checked[owner.module_index].enumerations[owner.index]
        if !enum_def.has_payloads {
            if let present(tag) = enum_def.representation.tag() {
                let cmp = if want_eq { Comparison.Equal } else { Comparison.NotEqual }
                let l_tag = try builder.read_value(left, at)
                let r_tag = try builder.read_value(right, at)
                builder.emit(Operation.Cast(tag, tag, l_tag.slot), tag, at)
                let lt = try builder.pop_value(at)
                builder.emit(Operation.Cast(tag, tag, r_tag.slot), tag, at)
                let rt = try builder.pop_value(at)
                builder.emit(Operation.Compare(cmp, tag, lt.slot, rt.slot), Scalar.Bool, at)
                try finish_byte_comparison(mut builder, left_in, right_in, at)
                return
            }
            builder.emit(Operation.Boolean(want_eq), Scalar.Bool, at)
            return
        }
        var l_ev = left
        if l_ev.root.is_present() { l_ev = try builder.read_value(l_ev, at, false) }
        var r_ev = right
        if r_ev.root.is_present() { r_ev = try builder.read_value(r_ev, at, false) }
        let l_is_read = if let present(_) = builder.types.read_enumeration_place(l_ev.value_type) { true } else { false }
        let r_is_read = if let present(_) = builder.types.read_enumeration_place(r_ev.value_type) { true } else { false }
        let done = builder.continuation(present(DataType.from_scalar(Scalar.Bool)), at)
        let mismatch = builder.continuation(none, at)
        let base_vals = builder.values.len()
        for ordinal in 0usize..enum_def.variants.len() {
            let vtypes = read enum_def.variants[ordinal].types
            let l_ev_slot = l_ev.slot
            let l_ev_c = l_ev
            let r_ev_c = r_ev
            builder.values.push(l_ev_c)
            builder.values.push(r_ev_c)
            let l_ok = if l_is_read {
                var l_fields_ty = with_capacity<DataType>(vtypes.len())
                for fty in vtypes.as_slice() { l_fields_ty.push(if owns_value(checked, builder.types, fty) { builder.types.borrowed_field(fty) } else { fty }) }
                builder.continuation(none, at, false, take l_fields_ty)
            } else {
                let blk = builder.continuation(none, at)
                for fty in vtypes.as_slice() { builder.blocks[blk].parameters.push(fty) }
                blk
            }
            let next_ord = builder.continuation(none, at)
            let yes_e = builder.edge(l_ok)
            let no_e = builder.edge(next_ord)
            builder.values.truncate(base_vals)
            if l_is_read {
                builder.close(Terminator.BranchReadVariant(owner, ordinal, l_ev_slot, take yes_e, take no_e))
            } else {
                builder.close(Terminator.BranchVariant(owner, ordinal, l_ev_slot, take yes_e, take no_e))
            }
            if l_is_read { builder.enter(l_ok, vtypes.len()) } else { builder.enter(l_ok) }
            var l_fields = with_capacity<Value>(vtypes.len())
            for _ in 0usize..vtypes.len() { l_fields.push(try builder.pop_value(at)) }
            l_fields.reverse()
            let r_cur = try builder.pop_value(at)
            let _ = try builder.pop_value(at)
            let r_cur_slot = r_cur.slot
            for lf in l_fields.as_slice() { builder.values.push(lf) }
            let r_ok = if r_is_read {
                var r_fields_ty = with_capacity<DataType>(vtypes.len())
                for fty in vtypes.as_slice() { r_fields_ty.push(if owns_value(checked, builder.types, fty) { builder.types.borrowed_field(fty) } else { fty }) }
                builder.continuation(none, at, false, take r_fields_ty)
            } else {
                let blk = builder.continuation(none, at)
                for fty in vtypes.as_slice() { builder.blocks[blk].parameters.push(fty) }
                blk
            }
            let r_yes = builder.edge(r_ok)
            builder.values.truncate(base_vals)
            let r_no = builder.edge(mismatch)
            if r_is_read {
                builder.close(Terminator.BranchReadVariant(owner, ordinal, r_cur_slot, take r_yes, take r_no))
            } else {
                builder.close(Terminator.BranchVariant(owner, ordinal, r_cur_slot, take r_yes, take r_no))
            }
            if r_is_read { builder.enter(r_ok, vtypes.len()) } else { builder.enter(r_ok) }
            var r_fields = with_capacity<Value>(vtypes.len())
            for _ in 0usize..vtypes.len() { r_fields.push(try builder.pop_value(at)) }
            r_fields.reverse()
            var l_cur_fields = with_capacity<Value>(vtypes.len())
            for _ in 0usize..vtypes.len() { l_cur_fields.push(try builder.pop_value(at)) }
            l_cur_fields.reverse()
            var acc: Value? = none
            for fi in 0usize..vtypes.len() {
                let lf = l_cur_fields[fi]
                let rf = r_fields[fi]
                let rem = vtypes.len() - fi - 1usize
                for k in (fi + 1usize)..vtypes.len() {
                    let lk = l_cur_fields[k]
                    let rk = r_fields[k]
                    builder.values.push(lk)
                    builder.values.push(rk)
                }
                let has_prev = acc.is_present()
                if let present(prev) = acc { builder.values.push(prev) }
                try lower_value_eq(mut builder, checked, lf, rf, true, at)
                let feq = try builder.pop_value(at)
                if has_prev {
                    let prev = try builder.pop_value(at)
                    builder.emit(Operation.Bitwise(Bitwise.And, Scalar.Bool, prev.slot, feq.slot), Scalar.Bool, at)
                    acc = present(try builder.pop_value(at))
                } else {
                    acc = present(feq)
                }
                var rev_idx = vtypes.len()
                for _ in 0usize..rem {
                    rev_idx -= 1usize
                    r_fields[rev_idx] = try builder.pop_value(at)
                    l_cur_fields[rev_idx] = try builder.pop_value(at)
                }
            }
            if let present(eq_v) = acc {
                if want_eq {
                    builder.values.push(eq_v)
                } else {
                    builder.emit(Operation.Boolean(false), Scalar.Bool, at)
                    let f_v = try builder.pop_value(at)
                    builder.emit(Operation.Compare(Comparison.Equal, Scalar.Bool, eq_v.slot, f_v.slot), Scalar.Bool, at)
                }
            } else {
                builder.emit(Operation.Boolean(want_eq), Scalar.Bool, at)
            }
            let j_done = builder.edge(done)
            builder.close(Terminator.Jump(take j_done))
            builder.enter(next_ord)
            r_ev = try builder.pop_value(at)
            l_ev = try builder.pop_value(at)
            if ordinal + 1usize == enum_def.variants.len() {
                builder.emit(Operation.Boolean(!want_eq), Scalar.Bool, at)
                let j_last = builder.edge(done)
                builder.close(Terminator.Jump(take j_last))
            }
        }
        builder.enter(mismatch)
        builder.values.truncate(base_vals)
        builder.emit(Operation.Boolean(!want_eq), Scalar.Bool, at)
        let j_mis = builder.edge(done)
        builder.close(Terminator.Jump(take j_mis))
        builder.enter(done)
        for operand in [right_in, left_in] {
            if operand.root.is_none() { continue }
            var bound = false
            for binding in builder.locals.as_slice() {
                if binding.value.root == operand.root { bound = true; break }
            }
            if !bound { builder.drop_value(operand, at) }
        }
        return
    }
    if (builder.types.optional_payload_of(left.value_type).is_present() || (if let present((_, acc)) = builder.types.optional_cell_of(left.value_type), let PointerAccess.Mut = acc { true } else { false })) {
        var l_opt = left
        if l_opt.root.is_present(), let present(lp) = builder.types.optional_payload_of(l_opt.value_type) {
            if let CopyPayload.Product(_) = lp {
                try builder.borrow_owned_optional(l_opt, at)
                l_opt = try builder.pop_value(at)
            } else if let CopyPayload.Enumeration(eid) = lp, !checked[eid.module_index].enumerations[eid.index].copyable,
                let present(lr) = l_opt.root {
                builder.emit_value(Operation.BorrowOwned(lr, false), l_opt.value_type, at)
                let bv = try builder.pop_value(at)
                let re_ty = builder.types.optional_data(CopyPayload.ReadEnumeration(eid))
                builder.emit_value(Operation.Ext(ExtOp(26u8, 1u8, 1u8, Scalar.Unit, eid.module_index, eid.index, bv.slot, eid.module_index, eid.index)), re_ty, at)
                l_opt = try builder.pop_value(at)
            } else if let present(lr) = l_opt.root {
                builder.emit_value(Operation.BorrowOwned(lr, false), l_opt.value_type, at)
                let bv = try builder.pop_value(at)
                builder.emit_value(Operation.Ext(ExtOp.make(5u8, l_opt.value_type, bv.slot)), l_opt.value_type, at)
                l_opt = try builder.pop_value(at)
            }
        }
        var r_opt = right
        if r_opt.root.is_present(), let present(rp) = builder.types.optional_payload_of(r_opt.value_type) {
            if let CopyPayload.Product(_) = rp {
                try builder.borrow_owned_optional(r_opt, at)
                r_opt = try builder.pop_value(at)
            } else if let CopyPayload.Enumeration(eid) = rp, !checked[eid.module_index].enumerations[eid.index].copyable,
                let present(rr) = r_opt.root {
                builder.emit_value(Operation.BorrowOwned(rr, false), r_opt.value_type, at)
                let bv = try builder.pop_value(at)
                let re_ty = builder.types.optional_data(CopyPayload.ReadEnumeration(eid))
                builder.emit_value(Operation.Ext(ExtOp(26u8, 1u8, 1u8, Scalar.Unit, eid.module_index, eid.index, bv.slot, eid.module_index, eid.index)), re_ty, at)
                r_opt = try builder.pop_value(at)
            } else if let present(rr) = r_opt.root {
                builder.emit_value(Operation.BorrowOwned(rr, false), r_opt.value_type, at)
                let bv = try builder.pop_value(at)
                builder.emit_value(Operation.Ext(ExtOp.make(5u8, r_opt.value_type, bv.slot)), r_opt.value_type, at)
                r_opt = try builder.pop_value(at)
            }
        }
        if let present((lp, acc)) = builder.types.optional_cell_of(l_opt.value_type), let PointerAccess.Mut = acc, let present(CopyPayload.ReadProduct(rp)) = builder.types.optional_payload_of(r_opt.value_type) {
            let opt_ty = builder.types.optional_data(CopyPayload.ReadProduct(lp))
            builder.emit_value(Operation.Ext(ExtOp(26u8, 0u8, 1u8, Scalar.Unit, lp.module_index, lp.index, l_opt.slot, lp.module_index, lp.index)), opt_ty, at)
            l_opt = try builder.pop_value(at)
        }
        if let present((rp, acc)) = builder.types.optional_cell_of(r_opt.value_type), let PointerAccess.Mut = acc, let present(CopyPayload.ReadProduct(lp)) = builder.types.optional_payload_of(l_opt.value_type) {
            let opt_ty = builder.types.optional_data(CopyPayload.ReadProduct(rp))
            builder.emit_value(Operation.Ext(ExtOp(26u8, 0u8, 1u8, Scalar.Unit, rp.module_index, rp.index, r_opt.slot, rp.module_index, rp.index)), opt_ty, at)
            r_opt = try builder.pop_value(at)
        }
        let done = builder.continuation(present(DataType.from_scalar(Scalar.Bool)), at)
        let base_vals = builder.values.len()
        builder.values.push(r_opt)
        let l_some = if let present((prod, acc)) = builder.types.optional_cell_of(l_opt.value_type), let PointerAccess.Mut = acc {
            builder.continuation(none, at, false, alloc.vec.from_array([builder.types.place(Pointee.Product(prod), PointerAccess.Read)]))
        } else if let present(lp) = builder.types.optional_payload_of(l_opt.value_type) {
            builder.continuation(present(builder.types.copy_value_type(lp)), at)
        } else { throw LoweringError.Inconsistent(at) }
        let l_none = builder.continuation(none, at)
        let l_some_e = builder.edge(l_some)
        let l_none_e = builder.edge(l_none)
        builder.values.truncate(base_vals)
        if let present((prod, acc)) = builder.types.optional_cell_of(l_opt.value_type), let PointerAccess.Mut = acc {
            builder.close(Terminator.BranchOptionalCell(prod, l_opt.slot, take l_some_e, take l_none_e))
        } else if let present(lp) = builder.types.optional_payload_of(l_opt.value_type) {
            builder.close(Terminator.SwitchOptional(lp, l_opt.slot, take l_some_e, take l_none_e))
        } else { throw LoweringError.Inconsistent(at) }
        builder.enter(l_none)
        let rn0 = builder.values[base_vals]
        builder.values.truncate(base_vals)
        let rn_some = if let present((prod, acc)) = builder.types.optional_cell_of(rn0.value_type), let PointerAccess.Mut = acc {
            builder.continuation(none, at, false, alloc.vec.from_array([builder.types.place(Pointee.Product(prod), PointerAccess.Read)]))
        } else if let present(rp) = builder.types.optional_payload_of(rn0.value_type) {
            builder.continuation(present(builder.types.copy_value_type(rp)), at)
        } else { throw LoweringError.Inconsistent(at) }
        let rn_none = builder.continuation(none, at)
        let e_rns = builder.edge(rn_some)
        let e_rnn = builder.edge(rn_none)
        if let present((prod, acc)) = builder.types.optional_cell_of(rn0.value_type), let PointerAccess.Mut = acc {
            builder.close(Terminator.BranchOptionalCell(prod, rn0.slot, take e_rns, take e_rnn))
        } else if let present(rp) = builder.types.optional_payload_of(rn0.value_type) {
            builder.close(Terminator.SwitchOptional(rp, rn0.slot, take e_rns, take e_rnn))
        } else { throw LoweringError.Inconsistent(at) }
        builder.enter(rn_some)
        let _ = try builder.pop_value(at)
        builder.emit(Operation.Boolean(!want_eq), Scalar.Bool, at)
        let j1 = builder.edge(done)
        builder.close(Terminator.Jump(take j1))
        builder.enter(rn_none)
        builder.emit(Operation.Boolean(want_eq), Scalar.Bool, at)
        let j2 = builder.edge(done)
        builder.close(Terminator.Jump(take j2))
        if let present((_, acc)) = builder.types.optional_cell_of(l_opt.value_type), let PointerAccess.Mut = acc { builder.enter(l_some, 1usize) } else { builder.enter(l_some) }
        let lv = try builder.pop_value(at)
        let rs0 = builder.values[base_vals]
        builder.values.truncate(base_vals)
        let rs_none = builder.continuation(none, at)
        builder.values.push(lv)
        let rs_some = if let present((prod, acc)) = builder.types.optional_cell_of(rs0.value_type), let PointerAccess.Mut = acc {
            builder.continuation(none, at, false, alloc.vec.from_array([builder.types.place(Pointee.Product(prod), PointerAccess.Read)]))
        } else if let present(rp) = builder.types.optional_payload_of(rs0.value_type) {
            builder.continuation(present(builder.types.copy_value_type(rp)), at)
        } else { throw LoweringError.Inconsistent(at) }
        let e_rss = builder.edge(rs_some)
        builder.values.truncate(base_vals)
        let e_rsn = builder.edge(rs_none)
        if let present((prod, acc)) = builder.types.optional_cell_of(rs0.value_type), let PointerAccess.Mut = acc {
            builder.close(Terminator.BranchOptionalCell(prod, rs0.slot, take e_rss, take e_rsn))
        } else if let present(rp) = builder.types.optional_payload_of(rs0.value_type) {
            builder.close(Terminator.SwitchOptional(rp, rs0.slot, take e_rss, take e_rsn))
        } else { throw LoweringError.Inconsistent(at) }
        builder.enter(rs_none)
        builder.emit(Operation.Boolean(!want_eq), Scalar.Bool, at)
        let j3 = builder.edge(done)
        builder.close(Terminator.Jump(take j3))
        if let present((_, acc)) = builder.types.optional_cell_of(rs0.value_type), let PointerAccess.Mut = acc { builder.enter(rs_some, 1usize) } else { builder.enter(rs_some) }
        let rv = try builder.pop_value(at)
        let lv2 = builder.values[base_vals]
        builder.values.truncate(base_vals)
        try lower_value_eq(mut builder, checked, lv2, rv, want_eq, at)
        let j4 = builder.edge(done)
        builder.close(Terminator.Jump(take j4))
        builder.enter(done)
        for operand in [right_in, left_in] {
            if operand.root.is_none() { continue }
            var bound = false
            for binding in builder.locals.as_slice() {
                if binding.value.root == operand.root { bound = true; break }
            }
            if !bound { builder.drop_value(operand, at) }
        }
        return
    }
    if let present(out_ty) = builder.types.outcome_of(left.value_type) {
        var l_out = left
        if let present(lr) = l_out.root {
            builder.emit_value(Operation.BorrowOwned(lr, false), l_out.value_type, at)
            let bv = try builder.pop_value(at)
            builder.emit_value(Operation.Ext(ExtOp.make(5u8, l_out.value_type, bv.slot)), l_out.value_type, at)
            l_out = try builder.pop_value(at)
        }
        var r_out = right
        if let present(rr) = r_out.root {
            builder.emit_value(Operation.BorrowOwned(rr, false), r_out.value_type, at)
            let bv = try builder.pop_value(at)
            builder.emit_value(Operation.Ext(ExtOp.make(5u8, r_out.value_type, bv.slot)), r_out.value_type, at)
            r_out = try builder.pop_value(at)
        }
        let ok_ty = builder.types.effect_value_type(out_ty.ok)
        let err_ty = builder.types.effect_value_type(out_ty.err)
        let done = builder.continuation(present(DataType.from_scalar(Scalar.Bool)), at)
        let base_vals = builder.values.len()
        builder.values.push(r_out)
        let l_ok = builder.continuation(present(ok_ty), at)
        let l_err = builder.continuation(present(err_ty), at)
        let e_lok = builder.edge(l_ok)
        let e_lerr = builder.edge(l_err)
        builder.values.truncate(base_vals)
        builder.close(Terminator.SwitchOutcome(out_ty, l_out.slot, take e_lok, take e_lerr))
        builder.enter(l_ok)
        let lok_v = try builder.pop_value(at)
        let ro_0 = builder.values[base_vals]
        builder.values.truncate(base_vals)
        builder.values.push(lok_v)
        let rok_blk = builder.continuation(present(ok_ty), at)
        let rerr_blk = builder.continuation(present(err_ty), at)
        let e_rok = builder.edge(rok_blk)
        builder.values.truncate(base_vals)
        let e_rerr = builder.edge(rerr_blk)
        builder.close(Terminator.SwitchOutcome(out_ty, ro_0.slot, take e_rok, take e_rerr))
        builder.enter(rerr_blk)
        let _ = try builder.pop_value(at)
        builder.emit(Operation.Boolean(!want_eq), Scalar.Bool, at)
        let j_o1 = builder.edge(done)
        builder.close(Terminator.Jump(take j_o1))
        builder.enter(rok_blk)
        let rok_v = try builder.pop_value(at)
        let lok_v2 = builder.values[base_vals]
        builder.values.truncate(base_vals)
        try lower_value_eq(mut builder, checked, lok_v2, rok_v, want_eq, at)
        let j_o2 = builder.edge(done)
        builder.close(Terminator.Jump(take j_o2))
        builder.enter(l_err)
        let lerr_v = try builder.pop_value(at)
        let ro_1 = builder.values[base_vals]
        builder.values.truncate(base_vals)
        builder.values.push(lerr_v)
        let rok_blk2 = builder.continuation(present(ok_ty), at)
        let rerr_blk2 = builder.continuation(present(err_ty), at)
        let e_rok2 = builder.edge(rok_blk2)
        builder.values.truncate(base_vals)
        let e_rerr2 = builder.edge(rerr_blk2)
        builder.close(Terminator.SwitchOutcome(out_ty, ro_1.slot, take e_rok2, take e_rerr2))
        builder.enter(rok_blk2)
        let _ = try builder.pop_value(at)
        builder.emit(Operation.Boolean(!want_eq), Scalar.Bool, at)
        let j_e1 = builder.edge(done)
        builder.close(Terminator.Jump(take j_e1))
        builder.enter(rerr_blk2)
        let rerr_v = try builder.pop_value(at)
        let lerr_v2 = builder.values[base_vals]
        builder.values.truncate(base_vals)
        try lower_value_eq(mut builder, checked, lerr_v2, rerr_v, want_eq, at)
        let j_e2 = builder.edge(done)
        builder.close(Terminator.Jump(take j_e2))
        builder.enter(done)
        for operand in [right_in, left_in] {
            if operand.root.is_none() { continue }
            var bound = false
            for binding in builder.locals.as_slice() {
                if binding.value.root == operand.root { bound = true; break }
            }
            if !bound { builder.drop_value(operand, at) }
        }
        return
    }
    if let present(arr) = builder.types.array_or_place(left.value_type) {
        if arr.count == 0usize {
            builder.emit(Operation.Boolean(want_eq), Scalar.Bool, at)
            return
        }
        builder.emit(Operation.Integer(Scalar.Usize, arr.count as u128), Scalar.Usize, at)
        let total = try builder.pop_value(at)
        builder.emit(Operation.Integer(Scalar.Usize, 0u128), Scalar.Usize, at)
        let zero = try builder.pop_value(at)
        let done = builder.continuation(present(DataType.from_scalar(Scalar.Bool)), at)
        let mismatch = builder.continuation(none, at)
        let base_vals = builder.values.len()
        builder.values.push(zero)
        builder.values.push(total)
        builder.values.push(left)
        builder.values.push(right)
        let header = builder.continuation(none, at)
        let go_hdr = builder.edge(header)
        builder.close(Terminator.Jump(take go_hdr))
        builder.enter(header)
        let cur_i = builder.values[base_vals]
        let cur_n = builder.values[base_vals + 1usize]
        builder.emit(Operation.Compare(Comparison.Less, Scalar.Usize, cur_i.slot, cur_n.slot), Scalar.Bool, at)
        let in_b = try builder.pop_value(at)
        let step_blk = builder.continuation(none, at)
        let go_step = builder.edge(step_blk)
        builder.values.truncate(base_vals)
        let eq_blk = builder.continuation(none, at)
        let go_eq = builder.edge(eq_blk)
        builder.close(Terminator.Branch(in_b.slot, take go_step, take go_eq))
        builder.enter(step_blk)
        let s_i = builder.values[base_vals]
        let s_n = builder.values[base_vals + 1usize]
        let s_lhs = builder.values[base_vals + 2usize]
        let s_rhs = builder.values[base_vals + 3usize]
        builder.emit_value(Operation.SliceIndex(s_lhs.slot, s_i.slot, Scalar.Usize, DataType.from_scalar(arr.element), false), DataType.from_scalar(arr.element), at)
        let lv = try builder.pop_value(at)
        builder.emit_value(Operation.SliceIndex(s_rhs.slot, s_i.slot, Scalar.Usize, DataType.from_scalar(arr.element), false), DataType.from_scalar(arr.element), at)
        let rv = try builder.pop_value(at)
        builder.emit(Operation.Compare(Comparison.Equal, arr.element, lv.slot, rv.slot), Scalar.Bool, at)
        let b_eq = try builder.pop_value(at)
        builder.emit(Operation.Integer(Scalar.Usize, 1u128), Scalar.Usize, at)
        let one = try builder.pop_value(at)
        builder.emit(Operation.Arithmetic(Arithmetic.Add, Scalar.Usize, s_i.slot, one.slot), Scalar.Usize, at)
        let next_i = try builder.pop_value(at)
        builder.values.truncate(base_vals)
        let go_bad = builder.edge(mismatch)
        builder.values.push(next_i)
        builder.values.push(s_n)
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
        return
    }
    if let present(acc) = builder.types.byte_slice_pointer_of(left.value_type) {
        let ptr_ty = nylon_types.ThinPointer(acc, Pointee.Scalar(Scalar.U8))
        let ptr_dt = builder.types.thin_pointer(ptr_ty)
        builder.emit_value(Operation.Ext(ExtOp.make(25u8, ptr_dt, left.slot)), ptr_dt, at)
        let lp = try builder.pop_value(at)
        builder.emit_value(Operation.Ext(ExtOp.make(25u8, ptr_dt, right.slot)), ptr_dt, at)
        let rp = try builder.pop_value(at)
        builder.emit_value(Operation.NullPointer(ptr_ty), ptr_dt, at)
        let np = try builder.pop_value(at)
        builder.emit(Operation.PointerEqual(true, lp.slot, np.slot), Scalar.Bool, at)
        let l_null = try builder.pop_value(at)
        builder.emit(Operation.PointerEqual(true, rp.slot, np.slot), Scalar.Bool, at)
        let r_null = try builder.pop_value(at)
        let done = builder.continuation(present(DataType.from_scalar(Scalar.Bool)), at)
        let base_vals = builder.values.len()
        builder.values.push(r_null)
        builder.values.push(left)
        builder.values.push(right)
        let l_null_blk = builder.continuation(none, at)
        let l_nonnull_blk = builder.continuation(none, at)
        let go_ln = builder.edge(l_null_blk)
        let go_lnn = builder.edge(l_nonnull_blk)
        builder.values.truncate(base_vals)
        builder.close(Terminator.Branch(l_null.slot, take go_ln, take go_lnn))
        builder.enter(l_null_blk)
        let rn1 = builder.values[base_vals]
        builder.values.truncate(base_vals)
        let both_null = builder.continuation(none, at)
        let one_null = builder.continuation(none, at)
        let go_bn = builder.edge(both_null)
        let go_on = builder.edge(one_null)
        builder.close(Terminator.Branch(rn1.slot, take go_bn, take go_on))
        builder.enter(both_null)
        builder.emit(Operation.Boolean(want_eq), Scalar.Bool, at)
        let e_bn = builder.edge(done)
        builder.close(Terminator.Jump(take e_bn))
        builder.enter(l_nonnull_blk)
        let rn2 = builder.values[base_vals]
        let l2 = builder.values[base_vals + 1usize]
        let r2 = builder.values[base_vals + 2usize]
        builder.values.truncate(base_vals)
        builder.values.push(l2)
        builder.values.push(r2)
        let both_nonnull = builder.continuation(none, at)
        let go_bnn = builder.edge(both_nonnull)
        builder.values.truncate(base_vals)
        let go_on2 = builder.edge(one_null)
        builder.close(Terminator.Branch(rn2.slot, take go_on2, take go_bnn))
        builder.enter(one_null)
        builder.emit(Operation.Boolean(!want_eq), Scalar.Bool, at)
        let e_on = builder.edge(done)
        builder.close(Terminator.Jump(take e_on))
        builder.enter(both_nonnull)
        let lb_raw = try builder.pop_value(at)
        let rb_raw = try builder.pop_value(at)
        let anon_bytes = builder.types.tracked_slice(SliceElement.Byte, SliceBacking.Anonymous)
        builder.emit_value(Operation.RawToByteSlice(lb_raw.slot), anon_bytes, at)
        let lb_s = try builder.pop_value(at)
        builder.emit_value(Operation.RawToByteSlice(rb_raw.slot), anon_bytes, at)
        let rb_s = try builder.pop_value(at)
        try lower_bytes_eq(mut builder, lb_s, rb_s, want_eq, at)
        let e_bnn = builder.edge(done)
        builder.close(Terminator.Jump(take e_bnn))
        builder.enter(done)
        return
    }
    if let present(elem_ty) = builder.types.slice_element_of(left.value_type) {
        builder.emit(Operation.SliceLength(left.slot), Scalar.Usize, at)
        let llen = try builder.pop_value(at)
        builder.emit(Operation.SliceLength(right.slot), Scalar.Usize, at)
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
        builder.values.push(left)
        builder.values.push(right)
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
        let (li, ri) = if let present(ep) = builder.types.product_of(elem_ty) {
            builder.emit_value(Operation.Ext(ExtOp(21u8, 0u8, 1u8, Scalar.Unit, ep.module_index, ep.index, s_lhs.slot, s_i.slot, 0usize)), builder.types.place(Pointee.Product(ep), PointerAccess.Read), at)
            let lv = try builder.pop_value(at)
            builder.emit_value(Operation.Ext(ExtOp(21u8, 0u8, 1u8, Scalar.Unit, ep.module_index, ep.index, s_rhs.slot, s_i.slot, 0usize)), builder.types.place(Pointee.Product(ep), PointerAccess.Read), at)
            (lv, try builder.pop_value(at))
        } else if owns_value(checked, builder.types, elem_ty),
            builder.types.enumeration_of(elem_ty).is_none(),
            (if let present(CopyPayload.Store(_)) = builder.types.optional_payload_of(elem_ty) { true }
             else if builder.types.array_of(elem_ty).is_none() && builder.types.optional_payload_of(elem_ty).is_none() && builder.types.outcome_of(elem_ty).is_none() &&
                 builder.types.text_backing_of(elem_ty).is_none() && builder.types.mutable_bytes_of(elem_ty).is_none() &&
                 builder.types.tracked_slice_of(elem_ty).is_none() && builder.types.region_product_of(elem_ty).is_none() &&
                 builder.types.exclusive_byte_descriptor_of(elem_ty).is_none(), let DataType.Store(_) = elem_ty { true }
             else { false }) {
            try lower_read_slice_element(mut builder, checked, s_lhs, s_i, elem_ty, at)
            let lv = try builder.pop_value(at)
            try lower_read_slice_element(mut builder, checked, s_rhs, s_i, elem_ty, at)
            (lv, try builder.pop_value(at))
        } else {
            let read_ty = if owns_value(checked, builder.types, elem_ty) { builder.types.borrowed_field(elem_ty) } else { elem_ty }
            builder.emit_value(Operation.SliceIndex(s_lhs.slot, s_i.slot, Scalar.Usize, read_ty, false), read_ty, at)
            let lv = try builder.pop_value(at)
            builder.emit_value(Operation.SliceIndex(s_rhs.slot, s_i.slot, Scalar.Usize, read_ty, false), read_ty, at)
            (lv, try builder.pop_value(at))
        }
        try lower_value_eq(mut builder, checked, li, ri, true, at)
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
        return
    }
    if let present(p) = builder.types.product_or_place(left.value_type) {
        let fields = read checked[p.module_index].products[p.index].fields
        if checked[p.module_index].products[p.index].name.as_slice() == b"List" && fields.len() == 4usize &&
            fields[0usize].name.as_slice() == b"ptr" && fields[1usize].name.as_slice() == b"len" &&
            fields[2usize].name.as_slice() == b"cap" && fields[3usize].name.as_slice() == b"a",
            let present(fpt) = builder.types.field_pointer_of(fields[0usize].field_type),
            let FieldType.Store(ft1) = fields[1usize].field_type, DataType.Store(ft1).is_scalar(Scalar.Usize),
            let FieldType.Store(ft2) = fields[2usize].field_type, DataType.Store(ft2).is_scalar(Scalar.Usize) {
            let elem_pt = fpt.pointee
            var l_pl = try builder.read_value(left, at)
            if builder.types.stored_type(l_pl.value_type).is_none() {
                try builder.address(l_pl, at)
                l_pl = try builder.pop_value(at)
            }
            var r_pl = try builder.read_value(right, at)
            if builder.types.stored_type(r_pl.value_type).is_none() {
                try builder.address(r_pl, at)
                r_pl = try builder.pop_value(at)
            }
            let ptr_dt = try field_data_type(mut builder.types, fields[0usize].field_type, at)
            builder.emit_value(Operation.LoadField(p, 0usize, l_pl.slot), ptr_dt, at)
            let l_ptr = try builder.pop_value(at)
            builder.emit_value(Operation.LoadField(p, 1usize, l_pl.slot), DataType.from_scalar(Scalar.Usize), at)
            let l_len = try builder.pop_value(at)
            builder.emit_value(Operation.LoadField(p, 0usize, r_pl.slot), ptr_dt, at)
            let r_ptr = try builder.pop_value(at)
            builder.emit_value(Operation.LoadField(p, 1usize, r_pl.slot), DataType.from_scalar(Scalar.Usize), at)
            let r_len = try builder.pop_value(at)
            builder.emit(Operation.Compare(Comparison.Equal, Scalar.Usize, l_len.slot, r_len.slot), Scalar.Bool, at)
            let same_len = try builder.pop_value(at)
            let done = builder.continuation(present(DataType.from_scalar(Scalar.Bool)), at)
            let mismatch = builder.continuation(none, at)
            builder.emit(Operation.Integer(Scalar.Usize, 0u128), Scalar.Usize, at)
            let zero = try builder.pop_value(at)
            let base_vals = builder.values.len()
            let no_len = builder.edge(mismatch)
            builder.values.push(zero)
            builder.values.push(l_len)
            builder.values.push(l_ptr)
            builder.values.push(r_ptr)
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
            let s_lp = builder.values[base_vals + 2usize]
            let s_rp = builder.values[base_vals + 3usize]
            let elem_ty = builder.types.pointee_value_type(elem_pt)
            builder.emit_value(Operation.Ext(ExtOp.make(4u8, elem_ty, s_lp.slot, s_i.slot)), ptr_dt, at)
            let lep = try builder.pop_value(at)
            builder.emit_value(Operation.Ext(ExtOp.make(4u8, elem_ty, s_rp.slot, s_i.slot)), ptr_dt, at)
            let rep = try builder.pop_value(at)
            let (li, ri) = if let present(ep) = builder.types.product_of(elem_ty) {
                let rp_ty = builder.types.place(Pointee.Product(ep), PointerAccess.Read)
                builder.emit_value(Operation.Ext(ExtOp.make(3u8, rp_ty, lep.slot)), rp_ty, at)
                let lv = try builder.pop_value(at)
                builder.emit_value(Operation.Ext(ExtOp.make(3u8, rp_ty, rep.slot)), rp_ty, at)
                (lv, try builder.pop_value(at))
            } else if let present(ee) = builder.types.enumeration_of(elem_ty), owns_value(checked, builder.types, elem_ty) {
                let re_ty = builder.types.place(Pointee.Enumeration(ee), PointerAccess.Read)
                builder.emit_value(Operation.Ext(ExtOp.make(3u8, re_ty, lep.slot)), re_ty, at)
                let lv = try builder.pop_value(at)
                builder.emit_value(Operation.Ext(ExtOp.make(3u8, re_ty, rep.slot)), re_ty, at)
                (lv, try builder.pop_value(at))
            } else {
                builder.emit_value(Operation.Ext(ExtOp.make(5u8, elem_ty, lep.slot)), elem_ty, at)
                let lv = try builder.pop_value(at)
                builder.emit_value(Operation.Ext(ExtOp.make(5u8, elem_ty, rep.slot)), elem_ty, at)
                (lv, try builder.pop_value(at))
            }
            try lower_value_eq(mut builder, checked, li, ri, true, at)
            let b_eq = try builder.pop_value(at)
            builder.emit(Operation.Integer(Scalar.Usize, 1u128), Scalar.Usize, at)
            let one = try builder.pop_value(at)
            builder.emit(Operation.Arithmetic(Arithmetic.Add, Scalar.Usize, s_i.slot, one.slot), Scalar.Usize, at)
            let next_i = try builder.pop_value(at)
            builder.values.truncate(base_vals)
            let go_bad = builder.edge(mismatch)
            builder.values.push(next_i)
            builder.values.push(s_len)
            builder.values.push(s_lp)
            builder.values.push(s_rp)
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
            return
        }
        if fields.is_empty() {
            builder.emit(Operation.Boolean(want_eq), Scalar.Bool, at)
            return
        }
        var l_base = try builder.read_value(left, at)
        if builder.types.stored_type(l_base.value_type).is_none() && !checked[p.module_index].products[p.index].copyable {
            try builder.address(l_base, at)
            l_base = try builder.pop_value(at)
        }
        let l_is_place = builder.types.stored_type(l_base.value_type).is_present()
        var r_base = try builder.read_value(right, at)
        if builder.types.stored_type(r_base.value_type).is_none() && !checked[p.module_index].products[p.index].copyable {
            try builder.address(r_base, at)
            r_base = try builder.pop_value(at)
        }
        let r_is_place = builder.types.stored_type(r_base.value_type).is_present()
        var acc: Value? = none
        for fi in 0usize..fields.len() {
            let fdt = try field_data_type(mut builder.types, fields[fi].field_type, at)
            let lf = if l_is_place {
                if let present(fp) = builder.types.product_of(fdt), !checked[fp.module_index].products[fp.index].copyable {
                    builder.emit_value(Operation.ProjectStorage(p, fi, l_base.slot), builder.types.place(Pointee.Product(fp), PointerAccess.Read), at)
                    try builder.pop_value(at)
                } else if let present(fe) = builder.types.enumeration_of(fdt), !checked[fe.module_index].enumerations[fe.index].copyable {
                    builder.emit_value(Operation.ProjectStorage(p, fi, l_base.slot), builder.types.place(Pointee.Enumeration(fe), PointerAccess.Read), at)
                    try builder.pop_value(at)
                } else if let present(arr) = builder.types.array_of(fdt) {
                    builder.emit_value(Operation.ProjectStorage(p, fi, l_base.slot), builder.types.place(Pointee.Array(arr), PointerAccess.Read), at)
                    try builder.pop_value(at)
                } else if let present(CopyPayload.Product(op)) = builder.types.optional_payload_of(fdt), !checked[op.module_index].products[op.index].copyable {
                    builder.emit_value(Operation.ProjectOptionalField(op, p, fi, l_base.slot), builder.types.optional_cell(op, PointerAccess.Mut), at)
                    try builder.pop_value(at)
                } else {
                    builder.emit_value(Operation.LoadField(p, fi, l_base.slot), fdt, at)
                    try builder.pop_value(at)
                }
            } else {
                builder.emit_value(Operation.Project(p, fi, l_base.slot), fdt, at)
                try builder.pop_value(at)
            }
            let rf = if r_is_place {
                if let present(fp) = builder.types.product_of(fdt), !checked[fp.module_index].products[fp.index].copyable {
                    builder.emit_value(Operation.ProjectStorage(p, fi, r_base.slot), builder.types.place(Pointee.Product(fp), PointerAccess.Read), at)
                    try builder.pop_value(at)
                } else if let present(fe) = builder.types.enumeration_of(fdt), !checked[fe.module_index].enumerations[fe.index].copyable {
                    builder.emit_value(Operation.ProjectStorage(p, fi, r_base.slot), builder.types.place(Pointee.Enumeration(fe), PointerAccess.Read), at)
                    try builder.pop_value(at)
                } else if let present(arr) = builder.types.array_of(fdt) {
                    builder.emit_value(Operation.ProjectStorage(p, fi, r_base.slot), builder.types.place(Pointee.Array(arr), PointerAccess.Read), at)
                    try builder.pop_value(at)
                } else if let present(CopyPayload.Product(op)) = builder.types.optional_payload_of(fdt), !checked[op.module_index].products[op.index].copyable {
                    builder.emit_value(Operation.ProjectOptionalField(op, p, fi, r_base.slot), builder.types.optional_cell(op, PointerAccess.Mut), at)
                    try builder.pop_value(at)
                } else {
                    builder.emit_value(Operation.LoadField(p, fi, r_base.slot), fdt, at)
                    try builder.pop_value(at)
                }
            } else {
                builder.emit_value(Operation.Project(p, fi, r_base.slot), fdt, at)
                try builder.pop_value(at)
            }
            let base_vals = builder.values.len()
            if let present(prev) = acc { builder.values.push(prev) }
            builder.values.push(l_base)
            builder.values.push(r_base)
            try lower_value_eq(mut builder, checked, lf, rf, true, at)
            let feq = try builder.pop_value(at)
            r_base = try builder.pop_value(at)
            l_base = try builder.pop_value(at)
            let prev_opt = if builder.values.len() > base_vals { present(try builder.pop_value(at)) } else { none }
            acc = if let present(prev) = prev_opt {
                builder.emit(Operation.Bitwise(Bitwise.And, Scalar.Bool, prev.slot, feq.slot), Scalar.Bool, at)
                present(try builder.pop_value(at))
            } else { present(feq) }
        }
        let eq_val = acc.or_panic()
        if want_eq {
            builder.values.push(eq_val)
        } else {
            builder.emit(Operation.Boolean(false), Scalar.Bool, at)
            let f_v = try builder.pop_value(at)
            builder.emit(Operation.Compare(Comparison.Equal, Scalar.Bool, eq_val.slot, f_v.slot), Scalar.Bool, at)
        }
        for operand in [right, left] {
            if operand.root.is_none() { continue }
            var bound = false
            for binding in builder.locals.as_slice() {
                if binding.value.root == operand.root { bound = true; break }
            }
            if !bound { builder.drop_value(operand, at) }
        }
        return
    }
    if builder.types.product_of(left.value_type).is_none() && builder.types.enumeration_of(left.value_type).is_none() &&
        builder.types.read_atomic_of(left.value_type).is_none() && !builder.types.is_ordering(left.value_type) &&
        builder.types.callable_of(left.value_type).is_none() && builder.types.erased_of(left.value_type).is_none() &&
        builder.types.read_byte_product_of(left.value_type).is_none() && builder.types.optional_cell_of(left.value_type).is_none() &&
        !builder.types.is_raw_byte_pointer(left.value_type) &&
        builder.types.array_of(left.value_type).is_none() && builder.types.optional_payload_of(left.value_type).is_none() &&
        builder.types.outcome_of(left.value_type).is_none() &&
        builder.types.text_backing_of(left.value_type).is_none() && builder.types.mutable_bytes_of(left.value_type).is_none() &&
        builder.types.tracked_slice_of(left.value_type).is_none() && builder.types.region_product_of(left.value_type).is_none() &&
        builder.types.exclusive_byte_descriptor_of(left.value_type).is_none(),
        let DataType.Store(id) = left.value_type {
        if checked.is_empty() || !builder.types.contains(id) { throw LoweringError.Inconsistent(at) }
        if let present(sc) = store_builtin_scalar(id) {
            if sc.is(Scalar.Unit) || sc.is(Scalar.Never) {
                builder.emit(Operation.Boolean(want_eq), Scalar.Bool, at)
                return
            }
            let st = DataType.from_scalar(sc)
            builder.emit_value(Operation.Ext(ExtOp.make(3u8, st, left.slot)), st, at)
            let ls = try builder.pop_value(at)
            builder.emit_value(Operation.Ext(ExtOp.make(3u8, st, right.slot)), st, at)
            let rs = try builder.pop_value(at)
            let cmp = if want_eq { Comparison.Equal } else { Comparison.NotEqual }
            builder.emit(Operation.Compare(cmp, sc, ls.slot, rs.slot), Scalar.Bool, at)
            return
        }
        if builder.types.is_pointer(id) {
            let pty = builder.types.thin_pointer(nylon_types.ThinPointer(nylon_types.PointerAccess.Read, Pointee.Scalar(Scalar.U8)))
            builder.emit_value(Operation.Ext(ExtOp.make(3u8, pty, left.slot)), pty, at)
            let lp = try builder.pop_value(at)
            builder.emit_value(Operation.Ext(ExtOp.make(3u8, pty, right.slot)), pty, at)
            let rp = try builder.pop_value(at)
            builder.emit(Operation.PointerEqual(want_eq, lp.slot, rp.slot), Scalar.Bool, at)
            return
        }
        if builder.types.is_slice(id), let present(elem_id) = builder.types.slice_element(id) {
            let sty = builder.types.tracked_slice(SliceElement.Store(elem_id), SliceBacking.Anonymous)
            builder.emit_value(Operation.Ext(ExtOp.make(3u8, sty, left.slot)), sty, at)
            let ls = try builder.pop_value(at)
            builder.emit_value(Operation.Ext(ExtOp.make(3u8, sty, right.slot)), sty, at)
            let rs = try builder.pop_value(at)
            try lower_value_eq(mut builder, checked, ls, rs, want_eq, at)
            return
        }
        let present(lay) = nylon_types.store.layout.object_layout(builder.types, id) else { throw LoweringError.Unsupported(at) }
        if lay.size == 0u64 {
            builder.emit(Operation.Boolean(want_eq), Scalar.Bool, at)
            return
        }
        let (l_place, sz) = try spill_store_value(mut builder, checked, left, at)
        let (r_place, _) = try spill_store_value(mut builder, checked, right, at)
        if builder.types.is_array(id), let present((elem_id, count)) = builder.types.array_parts(id) {
            let eptr_ty = builder.types.ensure_thin_pointer(nylon_types.ThinPointer(nylon_types.PointerAccess.Read, Pointee.Store(elem_id)))
            let sty = builder.types.tracked_slice(SliceElement.Store(elem_id), SliceBacking.Anonymous)
            builder.emit_value(Operation.Ext(ExtOp.make(3u8, eptr_ty, l_place.slot)), eptr_ty, at)
            let lp = try builder.pop_value(at)
            builder.emit_value(Operation.Ext(ExtOp.make(3u8, eptr_ty, r_place.slot)), eptr_ty, at)
            let rp = try builder.pop_value(at)
            builder.emit(Operation.Integer(Scalar.Usize, count as u128), Scalar.Usize, at)
            let len_v = try builder.pop_value(at)
            builder.emit_value(Operation.Ext(ExtOp.make(8u8, sty, lp.slot, len_v.slot)), sty, at)
            let ls = try builder.pop_value(at)
            builder.emit_value(Operation.Ext(ExtOp.make(8u8, sty, rp.slot, len_v.slot)), sty, at)
            let rs = try builder.pop_value(at)
            try lower_value_eq(mut builder, checked, ls, rs, want_eq, at)
            return
        }
        let u8_ptr = builder.types.thin_pointer(nylon_types.ThinPointer(nylon_types.PointerAccess.Read, Pointee.Scalar(Scalar.U8)))
        builder.emit_value(Operation.Ext(ExtOp.make(3u8, u8_ptr, l_place.slot)), u8_ptr, at)
        var l_bytes_ptr = try builder.pop_value(at)
        builder.emit_value(Operation.Ext(ExtOp.make(3u8, u8_ptr, r_place.slot)), u8_ptr, at)
        var r_bytes_ptr = try builder.pop_value(at)
        if builder.types.is_product(id) && !builder.types.is_sum(id) {
            var field_tys = List<nylon_types.TypeId>()
            for f in builder.types.product(id).fields.as_slice() { let copied = f.ty; field_tys.push(copied) }
            if !field_tys.is_empty() && lay.fields.len() == field_tys.len() {
                builder.emit(Operation.Boolean(true), Scalar.Bool, at)
                var eq_val = try builder.pop_value(at)
                for fi in 0usize..field_tys.len() {
                    let fty = DataType.Store(field_tys[fi])
                    builder.emit(Operation.Integer(Scalar.Usize, lay.fields[fi] as u128), Scalar.Usize, at)
                    let off_v = try builder.pop_value(at)
                    builder.emit_value(Operation.Ext(ExtOp.make(4u8, DataType.from_scalar(Scalar.U8), l_bytes_ptr.slot, off_v.slot)), u8_ptr, at)
                    let lfp = try builder.pop_value(at)
                    builder.emit_value(Operation.Ext(ExtOp.make(5u8, fty, lfp.slot)), fty, at)
                    let lfv = try builder.pop_value(at)
                    builder.emit_value(Operation.Ext(ExtOp.make(4u8, DataType.from_scalar(Scalar.U8), r_bytes_ptr.slot, off_v.slot)), u8_ptr, at)
                    let rfp = try builder.pop_value(at)
                    builder.emit_value(Operation.Ext(ExtOp.make(5u8, fty, rfp.slot)), fty, at)
                    let rfv = try builder.pop_value(at)
                    builder.values.push(l_bytes_ptr)
                    builder.values.push(r_bytes_ptr)
                    builder.values.push(eq_val)
                    try lower_value_eq(mut builder, checked, lfv, rfv, true, at)
                    let feq = try builder.pop_value(at)
                    let prev_eq = try builder.pop_value(at)
                    r_bytes_ptr = try builder.pop_value(at)
                    l_bytes_ptr = try builder.pop_value(at)
                    builder.emit(Operation.Bitwise(Bitwise.And, Scalar.Bool, prev_eq.slot, feq.slot), Scalar.Bool, at)
                    eq_val = try builder.pop_value(at)
                }
                if want_eq {
                    builder.values.push(eq_val)
                } else {
                    builder.emit(Operation.Boolean(false), Scalar.Bool, at)
                    let f_v = try builder.pop_value(at)
                    builder.emit(Operation.Compare(Comparison.Equal, Scalar.Bool, eq_val.slot, f_v.slot), Scalar.Bool, at)
                }
                return
            }
        }
        builder.emit(Operation.Integer(Scalar.Usize, sz as u128), Scalar.Usize, at)
        let sz_v = try builder.pop_value(at)
        let anon_bytes = builder.types.tracked_slice(SliceElement.Byte, SliceBacking.Anonymous)
        builder.emit_value(Operation.Ext(ExtOp.make(8u8, anon_bytes, l_bytes_ptr.slot, sz_v.slot)), anon_bytes, at)
        let l_bs = try builder.pop_value(at)
        builder.emit_value(Operation.Ext(ExtOp.make(8u8, anon_bytes, r_bytes_ptr.slot, sz_v.slot)), anon_bytes, at)
        let r_bs = try builder.pop_value(at)
        try lower_bytes_eq(mut builder, l_bs, r_bs, want_eq, at)
        return
    }
    throw LoweringError.Unsupported(at)
}

// A read place parameter (an enumeration's, or a product's PartialOrd method) borrows the operand;
// a value parameter takes it loaded.
fn comparison_operand<region r>(mut builder: Builder<region r>, operand: Value, parameter: DataType, at: Span): Value throws LoweringError {
    if builder.types.read_enumeration_place(parameter).is_none() && builder.types.place_of(parameter).is_none() {
        return try builder.load(operand, at)
    }
    let value = try builder.read_value(operand, at)
    if builder.types.place_of(value.value_type).is_present() { return value }
    try builder.address(value, at)
    try builder.pop_value(at)
}

// An operator method borrows an operand through a read place parameter; a value parameter took it.
fn operator_borrows<region r>(read builder: Builder<region r>, parameter: DataType): bool {
    builder.types.read_enumeration_place(parameter).is_present() || builder.types.place_of(parameter).is_present()
}

// Drops an operator's temporary operand that no local binds.
fn drop_unbound_operand<region r>(mut builder: Builder<region r>, operand: Value, at: Span): Unit {
    if operand.root.is_none() { return }
    for binding in builder.locals.as_slice() {
        if binding.value.root == operand.root { return }
    }
    builder.drop_value(operand, at)
}

pub parent fn lower_binary<region r>(mut builder: Builder<region r>, read source: SourceFile, read parsed: Parsed, read expressions: BodyFacts, read checked: List<CheckedModule>, id: NodeId): Unit throws LoweringError {
    let item = parsed.nodes[id.index as usize]
    let at = item.span
    let right = try builder.pop_value(at)
    let left = try builder.pop_value(at)
    let present(fact) = expressions.expression(id) else { throw LoweringError.Inconsistent(at) }
    let op = try operator(source, item)
    if let present(Binding.EnumComparison(target)) = fact.binding {
        let parameters = read checked[target.module_index].functions[target.index].parameters
        let ret = checked[target.module_index].functions[target.index].result
        let l = try comparison_operand(mut builder, left, parameters[0usize], at)
        let r = try comparison_operand(mut builder, right, parameters[1usize], at)
        if ret.is_scalar(Scalar.Bool) {
            builder.emit(Operation.Call(FunctionId(target.module_index, target.index), alloc.vec.from_array([l.slot, r.slot])), Scalar.Bool, at)
            try finish_byte_comparison(mut builder, left, right, at)
            return
        }
        if op != b"==" && op != b"!=" && op != b"<" && op != b"<=" && op != b">" && op != b">=" {
            // An arithmetic or bitwise operator on a product calls its overload; the result is the method's Output.
            builder.emit_value(Operation.Call(FunctionId(target.module_index, target.index), alloc.vec.from_array([l.slot, r.slot])), ret, at)
            if owns_value(checked, builder.types, ret) { try builder.protect(ret, at) }
            let result = try builder.pop_value(at)
            if operator_borrows(builder, parameters[1usize]) { drop_unbound_operand(mut builder, right, at) }
            if operator_borrows(builder, parameters[0usize]) { drop_unbound_operand(mut builder, left, at) }
            builder.values.push(result)
            return
        }
        let present(payload) = builder.types.optional_payload_of(ret) else { throw LoweringError.Inconsistent(at) }
        builder.emit_value(Operation.Call(FunctionId(target.module_index, target.index), alloc.vec.from_array([l.slot, r.slot])), ret, at)
        let opt = try builder.pop_value(at)
        let ord_dt = builder.types.copy_value_type(payload)
        let tag_sc = if let present(e) = builder.types.enumeration_of(ord_dt) {
            checked[e.module_index].enumerations[e.index].representation.tag().or(Scalar.I8)
        } else { Scalar.I8 }
        let joined = builder.continuation(present(DataType.from_scalar(Scalar.Bool)), at)
        let matched = builder.continuation(present(ord_dt), at)
        let missed = builder.continuation(none, at)
        let taken = builder.edge(matched)
        let skipped = builder.edge(missed)
        builder.close(Terminator.SwitchOptional(payload, opt.slot, take taken, take skipped))
        builder.enter(matched)
        let ord = try builder.pop_value(at)
        builder.emit(Operation.Cast(tag_sc, tag_sc, ord.slot), tag_sc, at)
        let ord_tag = try builder.pop_value(at)
        builder.emit(Operation.Integer(tag_sc, 0u128), tag_sc, at)
        let zero = try builder.pop_value(at)
        let cmp = if op == b"<" { Comparison.Less } else if op == b"<=" { Comparison.LessEqual }
            else if op == b">" { Comparison.Greater } else { Comparison.GreaterEqual }
        builder.emit(Operation.Compare(cmp, tag_sc, ord_tag.slot, zero.slot), Scalar.Bool, at)
        let yes_edge = builder.edge(joined)
        builder.close(Terminator.Jump(take yes_edge))
        builder.enter(missed)
        builder.emit(Operation.Boolean(false), Scalar.Bool, at)
        let no_edge = builder.edge(joined)
        builder.close(Terminator.Jump(take no_edge))
        builder.enter(joined)
        try finish_byte_comparison(mut builder, left, right, at)
        return
    }
    // An overloaded operator above may yield a product, which has no scalar fact; every other binary does.
    let present(scalar) = fact.scalar else { throw LoweringError.Inconsistent(at) }
    if (op == b"==" || op == b"!=") &&
        (builder.types.is_byte_view_data(left.value_type) || builder.types.is_text_data(left.value_type) || builder.types.is_byte_view_data(right.value_type) || builder.types.is_text_data(right.value_type)) {
        let present(lhs) = try comparison_bytes(mut builder, checked, left, at) else { throw LoweringError.Unsupported(at) }
        let present(rhs) = try comparison_bytes(mut builder, checked, right, at) else { throw LoweringError.Unsupported(at) }
        try lower_bytes_eq(mut builder, lhs, rhs, op == b"==", at)
        try finish_byte_comparison(mut builder, left, right, at)
        return
    }
    if (op == b"<" || op == b"<=" || op == b">" || op == b">=") && (builder.types.is_byte_view_data(left.value_type) || builder.types.is_text_data(left.value_type)) {
        let lhs = if builder.types.is_text_data(left.value_type) {
            let anon_bytes = builder.types.tracked_slice(SliceElement.Byte, SliceBacking.Anonymous)
            builder.emit_value(Operation.TextBytes(left.slot), anon_bytes, at)
            try builder.pop_value(at)
        } else { left }
        let rhs = if builder.types.is_text_data(right.value_type) {
            let anon_bytes = builder.types.tracked_slice(SliceElement.Byte, SliceBacking.Anonymous)
            builder.emit_value(Operation.TextBytes(right.slot), anon_bytes, at)
            try builder.pop_value(at)
        } else { right }
        let cmp_op = if op == b"<" { Comparison.Less } else if op == b"<=" { Comparison.LessEqual } else if op == b">" { Comparison.Greater } else { Comparison.GreaterEqual }
        let strict_cmp = if op == b"<" || op == b"<=" { Comparison.Less } else { Comparison.Greater }
        builder.emit(Operation.SliceLength(lhs.slot), Scalar.Usize, at)
        let llen = try builder.pop_value(at)
        builder.emit(Operation.SliceLength(rhs.slot), Scalar.Usize, at)
        let rlen = try builder.pop_value(at)
        builder.emit(Operation.Integer(Scalar.Usize, 0u128), Scalar.Usize, at)
        let zero = try builder.pop_value(at)
        let base_vals = builder.values.len()
        let done = builder.continuation(present(DataType.from_scalar(Scalar.Bool)), at)
        builder.values.push(zero)
        builder.values.push(llen)
        builder.values.push(rlen)
        builder.values.push(lhs)
        builder.values.push(rhs)
        let header = builder.continuation(none, at)
        let enter_e = builder.edge(header)
        builder.close(Terminator.Jump(take enter_e))
        builder.enter(header)
        let cur_i = builder.values[base_vals]
        let cur_ll = builder.values[base_vals + 1usize]
        let cur_rl = builder.values[base_vals + 2usize]
        builder.emit(Operation.Compare(Comparison.Less, Scalar.Usize, cur_i.slot, cur_ll.slot), Scalar.Bool, at)
        let l_ok = try builder.pop_value(at)
        builder.emit(Operation.Compare(Comparison.Less, Scalar.Usize, cur_i.slot, cur_rl.slot), Scalar.Bool, at)
        let r_ok = try builder.pop_value(at)
        builder.emit(Operation.Bitwise(Bitwise.And, Scalar.Bool, l_ok.slot, r_ok.slot), Scalar.Bool, at)
        let both_ok = try builder.pop_value(at)
        let step_blk = builder.continuation(none, at)
        let go_step = builder.edge(step_blk)
        let end_blk = builder.continuation(none, at)
        let go_end = builder.edge(end_blk)
        builder.close(Terminator.Branch(both_ok.slot, take go_step, take go_end))
        builder.enter(step_blk)
        let s_i = builder.values[base_vals]
        let s_ll = builder.values[base_vals + 1usize]
        let s_rl = builder.values[base_vals + 2usize]
        let s_lhs = builder.values[base_vals + 3usize]
        let s_rhs = builder.values[base_vals + 4usize]
        builder.emit_value(Operation.SliceIndex(s_lhs.slot, s_i.slot, Scalar.Usize, DataType.from_scalar(Scalar.U8), false), DataType.from_scalar(Scalar.U8), at)
        let lb = try builder.pop_value(at)
        builder.emit_value(Operation.SliceIndex(s_rhs.slot, s_i.slot, Scalar.Usize, DataType.from_scalar(Scalar.U8), false), DataType.from_scalar(Scalar.U8), at)
        let rb = try builder.pop_value(at)
        builder.emit(Operation.Compare(Comparison.Equal, Scalar.U8, lb.slot, rb.slot), Scalar.Bool, at)
        let b_eq = try builder.pop_value(at)
        builder.emit(Operation.Compare(strict_cmp, Scalar.U8, lb.slot, rb.slot), Scalar.Bool, at)
        let b_res = try builder.pop_value(at)
        builder.emit(Operation.Integer(Scalar.Usize, 1u128), Scalar.Usize, at)
        let one = try builder.pop_value(at)
        builder.emit(Operation.Arithmetic(Arithmetic.Add, Scalar.Usize, s_i.slot, one.slot), Scalar.Usize, at)
        let next_i = try builder.pop_value(at)
        builder.values.truncate(base_vals)
        builder.values.push(next_i)
        builder.values.push(s_ll)
        builder.values.push(s_rl)
        builder.values.push(s_lhs)
        builder.values.push(s_rhs)
        let go_next = builder.edge(header)
        builder.values.truncate(base_vals)
        builder.values.push(b_res)
        let go_diff = builder.edge(done)
        builder.close(Terminator.Branch(b_eq.slot, take go_next, take go_diff))
        builder.enter(end_blk)
        let e_ll = builder.values[base_vals + 1usize]
        let e_rl = builder.values[base_vals + 2usize]
        builder.values.truncate(base_vals)
        builder.emit(Operation.Compare(cmp_op, Scalar.Usize, e_ll.slot, e_rl.slot), Scalar.Bool, at)
        let go_done = builder.edge(done)
        builder.close(Terminator.Jump(take go_done))
        builder.enter(done)
        return
    }
    if (op == b"==" || op == b"!="), let present(lp) = builder.types.read_byte_product_of(left.value_type),
        let present(rp) = builder.types.read_byte_product_of(right.value_type) {
        let anon_bytes = builder.types.tracked_slice(SliceElement.Byte, SliceBacking.Anonymous)
        builder.emit_value(Operation.ProjectByteTail(lp, left.slot), anon_bytes, at)
        let lb = try builder.pop_value(at)
        builder.emit_value(Operation.ProjectByteTail(rp, right.slot), anon_bytes, at)
        let rb = try builder.pop_value(at)
        try lower_bytes_eq(mut builder, lb, rb, op == b"==", at)
        return
    }
    if (op == b"==" || op == b"!="), let present(elem_dt) = builder.types.slice_element_of(left.value_type), let present(sc) = elem_dt.scalar() {
        let want_eq = op == b"=="
        builder.emit(Operation.SliceLength(left.slot), Scalar.Usize, at)
        let llen = try builder.pop_value(at)
        builder.emit(Operation.SliceLength(right.slot), Scalar.Usize, at)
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
        builder.values.push(left)
        builder.values.push(right)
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
        builder.emit_value(Operation.SliceIndex(s_lhs.slot, s_i.slot, Scalar.Usize, DataType.from_scalar(sc), false), DataType.from_scalar(sc), at)
        let lb = try builder.pop_value(at)
        builder.emit_value(Operation.SliceIndex(s_rhs.slot, s_i.slot, Scalar.Usize, DataType.from_scalar(sc), false), DataType.from_scalar(sc), at)
        let rb = try builder.pop_value(at)
        builder.emit(Operation.Compare(Comparison.Equal, sc, lb.slot, rb.slot), Scalar.Bool, at)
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
        return
    }
    if (op == b"==" || op == b"!="), let present(elem_dt) = builder.types.slice_element_of(left.value_type), let present(elem_p) = builder.types.product_of(elem_dt) {
        let want_eq = op == b"=="
        builder.emit(Operation.SliceLength(left.slot), Scalar.Usize, at)
        let llen = try builder.pop_value(at)
        builder.emit(Operation.SliceLength(right.slot), Scalar.Usize, at)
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
        builder.values.push(left)
        builder.values.push(right)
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
        builder.emit_value(Operation.Ext(ExtOp(21u8, 0u8, 1u8, Scalar.Unit, elem_p.module_index, elem_p.index, s_lhs.slot, s_i.slot, 0usize)), builder.types.place(Pointee.Product(elem_p), PointerAccess.Read), at)
        var lp = try builder.pop_value(at)
        builder.emit_value(Operation.Ext(ExtOp(21u8, 0u8, 1u8, Scalar.Unit, elem_p.module_index, elem_p.index, s_rhs.slot, s_i.slot, 0usize)), builder.types.place(Pointee.Product(elem_p), PointerAccess.Read), at)
        var rp = try builder.pop_value(at)
        var cur_p = elem_p
        var found_list: ProductId? = none
        var depth = 0usize
        while depth < 4usize {
            let cf = read checked[cur_p.module_index].products[cur_p.index].fields
            if cf.len() == 4usize, let present(fpt) = builder.types.field_pointer_of(cf[0usize].field_type),
                let Pointee.Scalar(Scalar.U8) = fpt.pointee {
                found_list = present(cur_p)
                break
            }
            if cf.len() == 1usize, let FieldType.Store(ft0) = cf[0usize].field_type,
                let present(inner) = builder.types.product_of(DataType.Store(ft0)) {
                cur_p = inner
                depth += 1usize
            } else { break }
        }
        let b_eq = if let present(list_p) = found_list {
            var walk_p = elem_p
            while !walk_p.is(list_p) {
                let wft = checked[walk_p.module_index].products[walk_p.index].fields[0usize].field_type.id()
                let present(inner) = builder.types.product_of(DataType.Store(wft)) else { break }
                builder.emit_value(Operation.ProjectStorage(walk_p, 0usize, lp.slot), builder.types.place(Pointee.Product(inner), PointerAccess.Read), at)
                lp = try builder.pop_value(at)
                builder.emit_value(Operation.ProjectStorage(walk_p, 0usize, rp.slot), builder.types.place(Pointee.Product(inner), PointerAccess.Read), at)
                rp = try builder.pop_value(at)
                walk_p = inner
            }
            let ptr_dt = try field_data_type(mut builder.types, checked[list_p.module_index].products[list_p.index].fields[0usize].field_type, at)
            let anon_bytes = builder.types.tracked_slice(SliceElement.Byte, SliceBacking.Anonymous)
            builder.emit_value(Operation.LoadField(list_p, 0usize, lp.slot), ptr_dt, at)
            let lptr = try builder.pop_value(at)
            builder.emit_value(Operation.LoadField(list_p, 1usize, lp.slot), DataType.from_scalar(Scalar.Usize), at)
            let l_len = try builder.pop_value(at)
            builder.emit_value(Operation.Ext(ExtOp.make(8u8, anon_bytes, lptr.slot, l_len.slot)), anon_bytes, at)
            let lbytes = try builder.pop_value(at)
            builder.emit_value(Operation.LoadField(list_p, 0usize, rp.slot), ptr_dt, at)
            let rptr = try builder.pop_value(at)
            builder.emit_value(Operation.LoadField(list_p, 1usize, rp.slot), DataType.from_scalar(Scalar.Usize), at)
            let r_len = try builder.pop_value(at)
            builder.emit_value(Operation.Ext(ExtOp.make(8u8, anon_bytes, rptr.slot, r_len.slot)), anon_bytes, at)
            let rbytes = try builder.pop_value(at)
            try lower_bytes_eq(mut builder, lbytes, rbytes, true, at)
            try builder.pop_value(at)
        } else {
            try lower_value_eq(mut builder, checked, lp, rp, true, at)
            try builder.pop_value(at)
        }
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
        return
    }
    if (op == b"==" || op == b"!="),
        try lower_mixed_sequence_eq(mut builder, checked, left, right, op == b"==", at) {
        return
    }
    if (op == b"<" || op == b"<=" || op == b">" || op == b">="),
        !builder.types.is_text_data(left.value_type) && !builder.types.is_byte_view_data(left.value_type) &&
        left.value_type.scalar().is_none() &&
        (builder.types.optional_payload_of(left.value_type).is_present() || builder.types.array_of(left.value_type).is_present() ||
         builder.types.array_place(left.value_type).is_present() || builder.types.slice_element_of(left.value_type).is_present()) {
        try lower_structural_order(mut builder, checked, op, left, right, at)
        return
    }
    if (op == b"==" || op == b"!="), let present(p) = builder.types.product_or_place(left.value_type) {
        let want_eq = op == b"=="
        let fields = read checked[p.module_index].products[p.index].fields
        if let present(lbytes) = try comparison_bytes(mut builder, checked, left, at) {
            let present(rbytes) = try comparison_bytes(mut builder, checked, right, at) else { throw LoweringError.Unsupported(at) }
            try lower_bytes_eq(mut builder, lbytes, rbytes, want_eq, at)
            try finish_byte_comparison(mut builder, left, right, at)
            return
        }
        var all_scalar = !fields.is_empty() && left.root.is_none() && right.root.is_none()
        for f in fields.as_slice() {
            let ftid = f.field_type.id()
            if DataType.Store(ftid).scalar().is_present() {} else { all_scalar = false; break }
        }
        if all_scalar {
            let l_is_place = builder.types.stored_type(left.value_type).is_present()
            let r_is_place = builder.types.stored_type(right.value_type).is_present()
            var acc: Value? = none
            for fi in 0usize..fields.len() {
                let ftid = fields[fi].field_type.id()
                let present(sc) = DataType.Store(ftid).scalar() else { throw LoweringError.Inconsistent(at) }
                if l_is_place { builder.emit_value(Operation.LoadField(p, fi, left.slot), DataType.from_scalar(sc), at) }
                else { builder.emit_value(Operation.Project(p, fi, left.slot), DataType.from_scalar(sc), at) }
                let lf = try builder.pop_value(at)
                if r_is_place { builder.emit_value(Operation.LoadField(p, fi, right.slot), DataType.from_scalar(sc), at) }
                else { builder.emit_value(Operation.Project(p, fi, right.slot), DataType.from_scalar(sc), at) }
                let rf = try builder.pop_value(at)
                builder.emit(Operation.Compare(Comparison.Equal, sc, lf.slot, rf.slot), Scalar.Bool, at)
                let feq = try builder.pop_value(at)
                acc = if let present(prev) = acc {
                    builder.emit(Operation.Bitwise(Bitwise.And, Scalar.Bool, prev.slot, feq.slot), Scalar.Bool, at)
                    present(try builder.pop_value(at))
                } else { present(feq) }
            }
            let eq_val = acc.or_panic()
            if want_eq {
                builder.values.push(eq_val)
            } else {
                builder.emit(Operation.Boolean(false), Scalar.Bool, at)
                let f_v = try builder.pop_value(at)
                builder.emit(Operation.Compare(Comparison.Equal, Scalar.Bool, eq_val.slot, f_v.slot), Scalar.Bool, at)
            }
            return
        }
        try lower_value_eq(mut builder, checked, left, right, want_eq, at)
        return
    }
    if (op == b"==" || op == b"!="),
        (if let present(_) = builder.types.enumeration_or_read_place(left.value_type) { true } else { false }) {
        try lower_value_eq(mut builder, checked, left, right, op == b"==", at)
        return
    }
    if (op == b"==" || op == b"!="),
        (builder.types.array_place(left.value_type).is_present() || builder.types.byte_slice_pointer_of(left.value_type).is_present() ||
            (if let present((_, acc)) = builder.types.optional_cell_of(left.value_type), let PointerAccess.Mut = acc { true } else { false }) ||
            (!builder.types.is_ordering(left.value_type) && builder.types.read_atomic_of(left.value_type).is_none() &&
            builder.types.callable_of(left.value_type).is_none() && builder.types.erased_of(left.value_type).is_none() &&
            builder.types.read_byte_product_of(left.value_type).is_none() && builder.types.optional_cell_of(left.value_type).is_none() &&
            !builder.types.is_raw_byte_pointer(left.value_type) &&
            builder.types.text_backing_of(left.value_type).is_none() && builder.types.mutable_bytes_of(left.value_type).is_none() &&
            builder.types.tracked_slice_of(left.value_type).is_none() && builder.types.region_product_of(left.value_type).is_none() &&
            builder.types.exclusive_byte_descriptor_of(left.value_type).is_none() &&
            (builder.types.optional_payload_of(left.value_type).is_present() || builder.types.outcome_of(left.value_type).is_present() || builder.types.array_of(left.value_type).is_present() ||
             (if let DataType.Store(_) = left.value_type { true } else { false })))) {
        try lower_value_eq(mut builder, checked, left, right, op == b"==", at)
        return
    }
    let operation = try binary(builder.types, op, left, right, at)
    builder.emit(take operation, scalar, at)
}

fn returns_borrowed_view(read types: nylon_types.TypeStore, read checked: List<CheckedModule>, ty: DataType): bool {
    if types.is_receiver_borrow(ty) || types.is_text_data(ty) || types.slice_of(ty).is_present() || types.is_byte_view_data(ty) { return true }
    if let present(cp) = types.optional_payload_of(ty) {
        return match cp {
            CopyPayload.ReadProduct(_) | CopyPayload.ReadEnumeration(_) | CopyPayload.Text | CopyPayload.Erased(_) => true,
            CopyPayload.Store(sid) => !checked.is_empty() && checked[0usize].types.contains(sid) &&
                (checked[0usize].types.is_view(sid) || checked[0usize].types.is_pointer(sid) || checked[0usize].types.contains_views(sid, true)),
            _ => false
        }
    }
    if let present(o) = types.outcome_of(ty) {
        return returns_borrowed_view(types, checked, types.effect_value_type(o.ok)) || returns_borrowed_view(types, checked, types.effect_value_type(o.err))
    }
    let sid = ty.id()
    !checked.is_empty() && checked[0usize].types.contains(sid) &&
        (checked[0usize].types.is_view(sid) || checked[0usize].types.is_pointer(sid) || checked[0usize].types.contains_views(sid, true))
}

pub parent fn lower_call<region r>(mut builder: Builder<region r>, read sources: List<SourceModule>, read source: SourceFile, read parsed: Parsed, read expressions: BodyFacts, read checked: List<CheckedModule>, id: NodeId, count: usize): Unit throws LoweringError {
    let item = parsed.nodes[id.index as usize]
    let present(fact) = expressions.expression(id) else { throw LoweringError.Inconsistent(item.span) }
    let first_variadic = if let present(Binding.Function(target)) = fact.binding,
        let present(symbol) = checked[target.module_index].functions[target.index].c_symbol.as_view(),
        symbol.variadic { checked[target.module_index].functions[target.index].parameters.len() }
        else { count }
    if first_variadic > count { throw LoweringError.Inconsistent(item.span) }
    var variadic = with_capacity<DataType>(count - first_variadic)
    var arguments = with_capacity<usize>(count)
    arguments.resize(count, 0usize)
    var owned_arguments = List<(usize, Value)>()
    var temp_borrowed_roots = List<usize>()
    var temp_forget_roots = List<usize>()
    var index = count
    let call_target_opt = match fact.binding {
        present(Binding.Function(t) | Binding.ValueReceiverCall(t) | Binding.ClosureEnvCall(t) | Binding.ThrowingCall(t, _, _) | Binding.CaptureCall(t, _, _)) => present(t),
        _ => none
    }
    var param_map = with_capacity<usize>(count)
    for i in 0usize..count { param_map.push(i) }
    var any_named = false
    if item.kind.is(NodeKind.Call), let present(t) = call_target_opt {
        let args_node = parsed.nodes[child(parsed, item, 1usize).index as usize]
        let supplied_n = (args_node.children.end - args_node.children.begin) as usize
        let recv_off = if count > supplied_n { count - supplied_n } else { 0usize }
        for ai in 0usize..supplied_n {
            let raw_arg = parsed.children[args_node.children.begin as usize + ai]
            if parsed.nodes[raw_arg.index as usize].kind.is(NodeKind.NamedArgument) {
                any_named = true
                break
            }
        }
        if any_named {
            let pnames = callee_param_names(sources, checked, t.module_index, t.index)
            for ai in 0usize..supplied_n {
                let raw_arg = parsed.children[args_node.children.begin as usize + ai]
                if parsed.nodes[raw_arg.index as usize].kind.is(NodeKind.NamedArgument) {
                    let lbl_node = parsed.nodes[child(parsed, parsed.nodes[raw_arg.index as usize], 0usize).index as usize]
                    let lbl = read source.bytes.as_slice()[lbl_node.span.begin as usize..lbl_node.span.end as usize]
                    for pi in 0usize..pnames.len() {
                        if pnames[pi].as_slice() == lbl {
                            param_map[recv_off + ai] = pi
                            break
                        }
                    }
                }
            }
        }
    } else if item.kind.is(NodeKind.Call), let present(Binding.ConstructVariant(ordinal)) = fact.binding,
        let present(owner) = fact.enumeration {
        let args_node = parsed.nodes[child(parsed, item, 1usize).index as usize]
        let supplied_n = (args_node.children.end - args_node.children.begin) as usize
        for ai in 0usize..supplied_n {
            let raw_arg = parsed.children[args_node.children.begin as usize + ai]
            if parsed.nodes[raw_arg.index as usize].kind.is(NodeKind.NamedArgument) {
                any_named = true
                break
            }
        }
        if any_named {
            let esrc = source_file(sources, owner.module_index)
            let eparsed = read esrc.syntax
            let ebytes = esrc.bytes.as_slice()
            let variant = read checked[owner.module_index].enumerations[owner.index].variants[ordinal]
            var fbegins = List<usize>()
            var fends = List<usize>()
            for fpos in variant.fields.begin..variant.fields.end {
                let entry = eparsed.nodes[eparsed.children[fpos as usize].index as usize]
                if entry.kind.is(NodeKind.Members) {
                    for mpos in entry.children.begin..entry.children.end {
                        let member = eparsed.nodes[eparsed.children[mpos as usize].index as usize]
                        let fname_node = eparsed.nodes[child(eparsed, member, 0usize).index as usize]
                        fbegins.push(fname_node.span.begin as usize)
                        fends.push(fname_node.span.end as usize)
                    }
                }
            }
            for ai in 0usize..supplied_n {
                let raw_arg = parsed.children[args_node.children.begin as usize + ai]
                if parsed.nodes[raw_arg.index as usize].kind.is(NodeKind.NamedArgument) {
                    let lbl_node = parsed.nodes[child(parsed, parsed.nodes[raw_arg.index as usize], 0usize).index as usize]
                    let lbl = read source.bytes.as_slice()[lbl_node.span.begin as usize..lbl_node.span.end as usize]
                    for fi in 0usize..fbegins.len() {
                        if (read ebytes[fbegins[fi]..fends[fi]]) == lbl {
                            param_map[ai] = fi
                            break
                        }
                    }
                }
            }
        }
    } else if item.kind.is(NodeKind.Call), let present(Binding.Construct(prod)) = fact.binding {
        // A generated constructor names its fields; arguments run in source order.
        let args_node = parsed.nodes[child(parsed, item, 1usize).index as usize]
        let supplied_n = (args_node.children.end - args_node.children.begin) as usize
        let pfields = read checked[prod.module_index].products[prod.index].fields
        if supplied_n == count && (supplied_n == pfields.len() || is_union(builder.types, prod)) {
            for ai in 0usize..supplied_n {
                let raw_arg = parsed.children[args_node.children.begin as usize + ai]
                if parsed.nodes[raw_arg.index as usize].kind.is(NodeKind.NamedArgument) {
                    let lbl_node = parsed.nodes[child(parsed, parsed.nodes[raw_arg.index as usize], 0usize).index as usize]
                    let lbl = read source.bytes.as_slice()[lbl_node.span.begin as usize..lbl_node.span.end as usize]
                    for fi in 0usize..pfields.len() {
                        if pfields[fi].name.as_slice() == lbl {
                            param_map[ai] = fi
                            any_named = true
                            break
                        }
                    }
                }
            }
        }
    }
    while index > 0usize {
        index -= 1usize
        let target_idx = param_map[index]
        let value = try builder.pop_value(item.span)
        if index >= first_variadic {
            if value.root.is_present() { throw LoweringError.Inconsistent(item.span) }
            arguments[index] = value.slot
            variadic.push(value.value_type)
        } else if value.root.is_present() { owned_arguments.push((index, value)) }
        else if let present(t) = call_target_opt,
            target_idx < checked[t.module_index].functions[t.index].parameters.len(),
            let present(coerced) = try coerce_call_arg(mut builder, checked, value, checked[t.module_index].functions[t.index].parameters[target_idx], id.index, item.span, mut temp_forget_roots) {
            arguments[index] = coerced.slot
        } else if let present(t) = call_target_opt,
            target_idx < checked[t.module_index].functions[t.index].parameters.len(),
            builder.types.stored_type(checked[t.module_index].functions[t.index].parameters[target_idx]).is_present(),
            builder.types.stored_type(value.value_type).is_none(), builder.types.as_place(value.value_type).is_present() {
            let pty = checked[t.module_index].functions[t.index].parameters[target_idx]
            if owns_value(checked, builder.types, value.value_type) {
                let root_v = builder.new_root(value.value_type)
                let present(r_idx) = root_v.root else { throw LoweringError.Inconsistent(item.span) }
                builder.blocks[builder.current].instructions.push(Instruction(Operation.InitOwned(r_idx, value.slot), item.span))
                temp_borrowed_roots.push(r_idx)
                let borrowed = try builder.read_value(root_v, item.span, !builder.types.is_read_place(pty))
                arguments[index] = borrowed.slot
            } else {
                try builder.address(value, item.span)
                let addr = try builder.pop_value(item.span)
                arguments[index] = addr.slot
            }
        } else if let present(t) = call_target_opt,
            target_idx < checked[t.module_index].functions[t.index].parameters.len(),
            builder.types.stored_type(checked[t.module_index].functions[t.index].parameters[target_idx]).is_none(),
            let present(st) = builder.types.stored_type(value.value_type), !owns_value(checked, builder.types, st) {
            let loaded = try builder.load(value, item.span)
            arguments[index] = loaded.slot
        } else if let present(Binding.Construct(prod)) = fact.binding,
            target_idx < checked[prod.module_index].products[prod.index].fields.len() {
            let fdt = try field_data_type(mut builder.types, checked[prod.module_index].products[prod.index].fields[target_idx].field_type, item.span)
            if let present(coerced) = try coerce_call_arg(mut builder, checked, value, fdt, id.index, item.span, mut temp_forget_roots) {
                arguments[index] = coerced.slot
            } else if let present(st) = builder.types.stored_type(value.value_type), !owns_value(checked, builder.types, st), builder.types.stored_type(fdt).is_none() {
                let loaded = try builder.load(value, item.span)
                arguments[index] = loaded.slot
            } else { arguments[index] = value.slot }
        } else if let present(Binding.ConstructVariant(ordinal)) = fact.binding,
            let present(owner) = fact.enumeration,
            target_idx < checked[owner.module_index].enumerations[owner.index].variants[ordinal].types.len() {
            let vty = checked[owner.module_index].enumerations[owner.index].variants[ordinal].types[target_idx]
            if let present(coerced) = try coerce_call_arg(mut builder, checked, value, vty, id.index, item.span, mut temp_forget_roots) {
                arguments[index] = coerced.slot
            } else if let present(st) = builder.types.stored_type(value.value_type), !owns_value(checked, builder.types, st), builder.types.stored_type(vty).is_none() {
                let loaded = try builder.load(value, item.span)
                arguments[index] = loaded.slot
            } else { arguments[index] = value.slot }
        }
        else { arguments[index] = value.slot }
    }
    variadic.reverse()
    let counter = if let present(Binding.ConstructRefCell(_)) = fact.binding {
        if count != 1usize { throw LoweringError.Inconsistent(item.span) }
        builder.emit(Operation.Integer(Scalar.Isize, 0u128), Scalar.Isize, item.span)
        present((try builder.pop_value(item.span)).slot)
    } else { none }
    var move_arguments = List<(usize, Value)>()
    while let present((position, value)) = owned_arguments.pop() {
        let target_idx = param_map[position]
        let pty_opt = if let present(t) = call_target_opt,
            target_idx < checked[t.module_index].functions[t.index].parameters.len() {
            present(checked[t.module_index].functions[t.index].parameters[target_idx])
        } else if let present(Binding.Construct(prod)) = fact.binding,
            target_idx < checked[prod.module_index].products[prod.index].fields.len() {
            match capture field_data_type(mut builder.types, checked[prod.module_index].products[prod.index].fields[target_idx].field_type, item.span) {
                success(dt) => present(dt),
                failure(_) => none
            }
        } else if let present(Binding.ConstructVariant(ordinal)) = fact.binding,
            let present(owner) = fact.enumeration,
            target_idx < checked[owner.module_index].enumerations[owner.index].variants[ordinal].types.len() {
            present(checked[owner.module_index].enumerations[owner.index].variants[ordinal].types[target_idx])
        } else { none }
        let need_place = if let present(pty) = pty_opt, builder.types.stored_type(pty).is_present() {
            present(!builder.types.is_read_place(pty))
        } else { none }
        var did_borrow = false
        var moved = false
        var raw = value
        if let present(pty) = pty_opt, !value.value_type.is(pty), need_place.is_none(),
            let present(coerced) = try coerce_call_arg(mut builder, checked, value, pty, id.index, item.span, mut temp_forget_roots) {
            did_borrow = true
            raw = coerced
        } else if let present(writable) = need_place {
            did_borrow = true
            raw = try builder.read_value(value, item.span, writable)
            if let present(pty) = pty_opt, !raw.value_type.is(pty),
                builder.types.pointer_of(raw.value_type).is_present(),
                builder.types.stored_type(pty).is_present() {
                builder.emit_value(Operation.Ext(ExtOp.make(3u8, pty, raw.slot)), pty, item.span)
                raw = try builder.pop_value(item.span)
            }
        } else {
            moved = true
            let dst_pos = if any_named && call_target_opt.is_present() { target_idx } else { position }
            move_arguments.push((dst_pos, value))
        }
        if did_borrow, let present(r) = value.root {
            var owned_by_local = false
            for lb in builder.locals.as_slice() {
                if lb.value.root == present(r) { owned_by_local = true; break }
            }
            if !owned_by_local { temp_borrowed_roots.push(r) }
        }
        if !moved { arguments[position] = raw.slot }
    }
    let first_default = builder.owned.len()
    match fact.binding {
        present(Binding.Function(target)) | present(Binding.ValueReceiverCall(target)) | present(Binding.ClosureEnvCall(target)) | present(Binding.ThrowingCall(target, _, _)) | present(Binding.CaptureCall(target, _, _)) => {
            let callee = read checked[target.module_index].functions[target.index]
            if !any_named && callee.c_symbol.is_none() && callee.parameters.len() == 1usize && arguments.len() == 2usize {
                let _ = arguments.pop()
            }
            if any_named {
                var reordered = with_capacity<usize?>(callee.parameters.len())
                reordered.resize(callee.parameters.len(), none)
                for i in 0usize..count {
                    let dst = param_map[i]
                    let arg_slot = arguments[i]
                    if dst < reordered.len() { reordered[dst] = present(arg_slot) }
                }
                var final_args = with_capacity<usize>(callee.parameters.len())
                for position in 0usize..callee.parameters.len() {
                    if let present(slot) = reordered[position] {
                        final_args.push(slot)
                    } else if let present(plan) = callee.defaults, position >= plan.first_parameter {
                        let helper = FunctionId(target.module_index, plan.first_helper + (position - plan.first_parameter))
                        let helper_fn = read checked[helper.module_index].functions[helper.index]
                        let helper_params = helper_fn.parameters.len()
                        var helper_args = with_capacity<usize>(helper_params)
                        for hi in 0usize..helper_params {
                            if hi < final_args.len() {
                                var ha = final_args[hi]
                                for (mpos, mval) in move_arguments.as_slice() {
                                    if mpos == hi, let present(mr) = mval.root {
                                        let hpty = helper_fn.parameters[hi]
                                        if builder.types.stored_type(hpty).is_present() {
                                            ha = (try builder.read_value(mval, item.span, !builder.types.is_read_place(hpty))).slot
                                        } else {
                                            builder.emit_value(Operation.BorrowOwned(mr, false), mval.value_type, item.span)
                                            let bv = try builder.pop_value(item.span)
                                            builder.emit_value(Operation.Ext(ExtOp.make(5u8, hpty, bv.slot)), hpty, item.span)
                                            ha = (try builder.pop_value(item.span)).slot
                                        }
                                        break
                                    }
                                }
                                helper_args.push(ha)
                            }
                        }
                        let result = checked[helper.module_index].functions[helper.index].result
                        builder.emit_value(Operation.Call(helper, take helper_args), result, item.span)
                        if let present(pid) = builder.types.read_product_place(callee.parameters[position]) {
                            var value = try builder.pop_value(item.span)
                            if !result.is(builder.types.product_data(pid)) { throw LoweringError.Inconsistent(item.span) }
                            let product = read checked[pid.module_index].products[pid.index]
                            try builder.borrow_default(value, pid, product.copyable, item.span)
                            value = try builder.pop_value(item.span)
                            final_args.push(value.slot)
                        } else if owns_value(checked, builder.types, result) {
                            try builder.protect(result, item.span)
                            let prot = try builder.pop_value(item.span)
                            move_arguments.push((position, prot))
                            final_args.push(0usize)
                        } else {
                            let value = try builder.pop_value(item.span)
                            final_args.push(value.slot)
                        }
                    } else {
                        throw LoweringError.Inconsistent(item.span)
                    }
                }
                arguments = take final_args
            } else if let present(plan) = callee.defaults {
                if count < plan.first_parameter { throw LoweringError.Inconsistent(item.span) }
                arguments.reserve_exact(callee.parameters.len() - arguments.len())
                for position in count..callee.parameters.len() {
                    let helper = FunctionId(target.module_index, plan.first_helper + (position - plan.first_parameter))
                    let helper_fn = read checked[helper.module_index].functions[helper.index]
                    let helper_params = helper_fn.parameters.len()
                    var helper_args = with_capacity<usize>(helper_params)
                    for hi in 0usize..helper_params {
                        if hi < arguments.len() {
                            var ha = arguments[hi]
                            for (mpos, mval) in move_arguments.as_slice() {
                                if mpos == hi, let present(mr) = mval.root {
                                    let hpty = helper_fn.parameters[hi]
                                    if builder.types.stored_type(hpty).is_present() {
                                        ha = (try builder.read_value(mval, item.span, !builder.types.is_read_place(hpty))).slot
                                    } else if let present(CopyPayload.ReadProduct(dst_p)) = builder.types.optional_payload_of(hpty),
                                        let present(CopyPayload.Product(src_p)) = builder.types.optional_payload_of(mval.value_type), src_p.is(dst_p) {
                                        try builder.borrow_owned_optional(mval, item.span)
                                        let cell_v = try builder.pop_value(item.span)
                                        builder.emit_value(Operation.Ext(ExtOp(26u8, 0u8, 1u8, Scalar.Unit, dst_p.module_index, dst_p.index, cell_v.slot, src_p.module_index, src_p.index)), hpty, item.span)
                                        ha = (try builder.pop_value(item.span)).slot
                                    } else if let present(CopyPayload.ReadEnumeration(dst_e)) = builder.types.optional_payload_of(hpty),
                                        let present(CopyPayload.Enumeration(src_e)) = builder.types.optional_payload_of(mval.value_type), src_e.is(dst_e) {
                                        builder.emit_value(Operation.BorrowOwned(mr, false), mval.value_type, item.span)
                                        let bv = try builder.pop_value(item.span)
                                        builder.emit_value(Operation.Ext(ExtOp(26u8, 1u8, 1u8, Scalar.Unit, dst_e.module_index, dst_e.index, bv.slot, src_e.module_index, src_e.index)), hpty, item.span)
                                        ha = (try builder.pop_value(item.span)).slot
                                    } else {
                                        builder.emit_value(Operation.BorrowOwned(mr, false), mval.value_type, item.span)
                                        let bv = try builder.pop_value(item.span)
                                        builder.emit_value(Operation.Ext(ExtOp.make(5u8, hpty, bv.slot)), hpty, item.span)
                                        ha = (try builder.pop_value(item.span)).slot
                                    }
                                    break
                                }
                            }
                            helper_args.push(ha)
                        }
                    }
                    let result = checked[helper.module_index].functions[helper.index].result
                    builder.emit_value(Operation.Call(helper, take helper_args), result, item.span)
                    if let present(id) = builder.types.read_product_place(callee.parameters[position]) {
                        var value = try builder.pop_value(item.span)
                        if !result.is(builder.types.product_data(id)) { throw LoweringError.Inconsistent(item.span) }
                        let product = read checked[id.module_index].products[id.index]
                        try builder.borrow_default(value, id, product.copyable, item.span)
                        value = try builder.pop_value(item.span)
                        arguments.push(value.slot)
                    } else if owns_value(checked, builder.types, result) {
                        try builder.protect(result, item.span)
                        let prot = try builder.pop_value(item.span)
                        move_arguments.push((position, prot))
                        arguments.push(0usize)
                    } else {
                        let value = try builder.pop_value(item.span)
                        arguments.push(value.slot)
                    }
                }
            } else if arguments.len() < callee.parameters.len() {
                throw LoweringError.Inconsistent(item.span)
            }
        },
        _ => {}
    }
    while let present((position, value)) = move_arguments.pop() {
        let raw = try builder.take_value(value, item.span)
        arguments[position] = raw.slot
    }
    let fmt_roots = core.mem.replace(mut builder.format_roots, List<usize>())
    for fmt_r in fmt_roots.as_slice() {
        temp_borrowed_roots.push(fmt_r)
    }
    match fact.binding {
        present(Binding.RawWitnessCall(target, _, field)) => {
            builder.emit_value(Operation.RawWitnessCall(FunctionId(target.module_index, target.index), field, take arguments),
                DataType.from_scalar(Scalar.Unit), item.span)
        },
        present(Binding.ErasedCall(receiver_shape, owner, slot)) => {
            let callee = parsed.nodes[child(parsed, item, 0usize).index as usize]
            let projected = if callee.kind.is(NodeKind.Field),
                let present(member_fact) = expressions.expression(child(parsed, callee, 1usize)),
                let present(Binding.Function(_)) = member_fact.binding { true } else { false }
            var target_slot = if callee.kind.is(NodeKind.Projection) || projected {
                if arguments.is_empty() { throw LoweringError.Inconsistent(item.span) }
                let first = arguments[0usize]
                var rest = with_capacity<usize>(arguments.len() - 1usize)
                for idx in 1usize..arguments.len() {
                    let arg_slot = arguments[idx]
                    rest.push(arg_slot)
                }
                arguments = take rest
                first
            } else {
                (try builder.pop_value(item.span)).slot
            }
            var shape = receiver_shape
            for parent in erased_path(checked, receiver_shape, owner).as_slice() {
                let next = checked[0usize].erased_shapes[shape].parents[parent]
                let erased_ty = builder.types.erased_data(next)
                builder.emit_value(Operation.ErasedUpcast(target_slot, parent), erased_ty, item.span)
                target_slot = (try builder.pop_value(item.span)).slot
                shape = next
            }
            let result = checked[0usize].erased_shapes[owner].methods[slot].result
            if let present(error) = checked[0usize].erased_shapes[owner].methods[slot].error {
                // A throwing slot dispatches like an indirect throwing call: the failure edge propagates.
                let invoked = value_type(mut builder.types, fact)
                try builder.invoke(nylon_ir.InvokeTarget.Erased(target_slot, slot), take arguments, invoked, error, item.span)
                if !builder.blocks[builder.current].terminator.is_present() {
                    let keeps_borrow = if let present(r) = invoked { returns_borrowed_view(builder.types, checked, r) } else { false }
                    if !keeps_borrow {
                        for tr in temp_borrowed_roots.as_slice() {
                            builder.blocks[builder.current].instructions.push(Instruction(Operation.DropOwned(tr), item.span))
                        }
                    }
                    for fr in temp_forget_roots.as_slice() {
                        builder.emit_value(Operation.MoveOwned(fr), builder.owned[fr].value_type, item.span)
                        let mv = try builder.pop_value(item.span)
                        builder.emit(Operation.Ext(ExtOp.make(24u8, DataType.from_scalar(Scalar.Unit), mv.slot)), Scalar.Unit, item.span)
                        let _ = try builder.pop_value(item.span)
                    }
                }
                return
            }
            builder.emit_value(Operation.ErasedCall(target_slot, slot, take arguments), result, item.span)
            if !returns_borrowed_view(builder.types, checked, result) {
                for tr in temp_borrowed_roots.as_slice() {
                    builder.blocks[builder.current].instructions.push(Instruction(Operation.DropOwned(tr), item.span))
                }
            }
            for fr in temp_forget_roots.as_slice() {
                builder.emit_value(Operation.MoveOwned(fr), builder.owned[fr].value_type, item.span)
                let mv = try builder.pop_value(item.span)
                builder.emit(Operation.Ext(ExtOp.make(24u8, DataType.from_scalar(Scalar.Unit), mv.slot)), Scalar.Unit, item.span)
                let _ = try builder.pop_value(item.span)
            }
        },
        present(Binding.IndirectCall(effect)) => {
            let target = try builder.pop_value(item.span)
            let present(contract) = builder.types.callable_of(target.value_type) else { throw LoweringError.Inconsistent(item.span) }
            let result = value_type(mut builder.types, fact)
            match effect {
                frontend.IndirectEffect.Propagate(error) => {
                    try builder.invoke(nylon_ir.InvokeTarget.Indirect(target.slot, contract), take arguments, result, error, item.span)
                    if !builder.blocks[builder.current].terminator.is_present() {
                        let keeps_borrow = if let present(r) = result { returns_borrowed_view(builder.types, checked, r) } else { false }
                        if !keeps_borrow {
                            for tr in temp_borrowed_roots.as_slice() {
                                builder.blocks[builder.current].instructions.push(Instruction(Operation.DropOwned(tr), item.span))
                            }
                        }
                        for fr in temp_forget_roots.as_slice() {
                            builder.emit_value(Operation.MoveOwned(fr), builder.owned[fr].value_type, item.span)
                            let mv = try builder.pop_value(item.span)
                            builder.emit(Operation.Ext(ExtOp.make(24u8, DataType.from_scalar(Scalar.Unit), mv.slot)), Scalar.Unit, item.span)
                            let _ = try builder.pop_value(item.span)
                        }
                    }
                },
                frontend.IndirectEffect.Plain | frontend.IndirectEffect.Capture => {
                    let present(value) = result else { throw LoweringError.Inconsistent(item.span) }
                    let capturing = if let frontend.IndirectEffect.Capture = effect { true } else { false }
                    builder.emit_value(Operation.IndirectCall(target.slot, contract, take arguments, capturing), value, item.span)
                    // An owned product or enumeration result is rooted, as for a direct call.
                    if (builder.types.product_of(value).is_present() || builder.types.enumeration_of(value).is_present()) &&
                        owns_value(checked, builder.types, value) {
                        try builder.protect(value, item.span)
                    }
                    if !returns_borrowed_view(builder.types, checked, value) {
                        for tr in temp_borrowed_roots.as_slice() {
                            builder.blocks[builder.current].instructions.push(Instruction(Operation.DropOwned(tr), item.span))
                        }
                    }
                    for fr in temp_forget_roots.as_slice() {
                        builder.emit_value(Operation.MoveOwned(fr), builder.owned[fr].value_type, item.span)
                        let mv = try builder.pop_value(item.span)
                        builder.emit(Operation.Ext(ExtOp.make(24u8, DataType.from_scalar(Scalar.Unit), mv.slot)), Scalar.Unit, item.span)
                        let _ = try builder.pop_value(item.span)
                    }
                }
            }
        },
        present(Binding.Function(target) | Binding.ValueReceiverCall(target) | Binding.ClosureEnvCall(target)) => {
            let fn_id = FunctionId(target.module_index, target.index)
            let callee_res = checked[target.module_index].functions[target.index].result
            let fact_res = value_type(mut builder.types, fact)
            let sret_value = if let present(pid) = builder.types.mut_product_place(callee_res),
                checked[target.module_index].functions[target.index].result_source.is_none(),
                source_file(sources, target.module_index).syntax.nodes[checked[target.module_index].functions[target.index].declaration.index as usize].kind.is(NodeKind.Constructor),
                let present(fr) = fact_res, let present(fpid) = builder.types.product_of(fr), fpid.is(pid) {
                present(builder.types.product_data(pid))
            } else { none }
            let call_res = if sret_value.is_present() { present(callee_res) }
                else if builder.types.product_of(callee_res).is_present() { present(callee_res) }
                else if let present((_, _)) = builder.types.scalar_place(callee_res) { present(callee_res) }
                else { fact_res }
            if let present(result) = call_res {
                let operation = if variadic.is_empty() { Operation.Call(fn_id, take arguments) }
                    else { Operation.CallVariadic(fn_id, take arguments, take variadic) }
                builder.emit_value(take operation, result, item.span)
                // A scalar view result read as a value is loaded at the call, unless
                // an enclosing atomic intrinsic consumes the scalar place directly.
                if let present((viewed, _)) = builder.types.scalar_place(result),
                    let present(res_dt) = fact_res, let present(wanted) = res_dt.scalar(), wanted.is(viewed) {
                    var atomic_receiver = false
                    var wi = builder.work.len()
                    while wi > 0usize {
                        wi -= 1usize
                        if let Work.PtrIntrinsic(pid) = builder.work[wi] {
                            if let present(pf) = expressions.expression(pid) {
                                if let present(Binding.Ext(55u8, _, a_id, _, _)) = pf.binding {
                                    var target_a = a_id
                                    while parsed.nodes[target_a.index as usize].kind.is(NodeKind.Group) {
                                        target_a = child(parsed, parsed.nodes[target_a.index as usize], 0usize)
                                    }
                                    if target_a.index == id.index { atomic_receiver = true; break }
                                }
                            }
                        }
                    }
                    if !atomic_receiver {
                        let place = try builder.pop_value(item.span)
                        let loaded = try builder.load(place, item.span)
                        builder.values.push(loaded)
                    }
                }
                if let present(prod_ty) = sret_value {
                    if owns_value(checked, builder.types, prod_ty) {
                        try builder.protect(prod_ty, item.span)
                    } else {
                        let place = try builder.pop_value(item.span)
                        let loaded = try builder.load(place, item.span)
                        builder.values.push(loaded)
                    }
                } else if owns_value(checked, builder.types, result) {
                    try builder.protect(result, item.span)
                }
                let root = builder.values[builder.values.len() - 1usize].root
                builder.drop_roots(first_default, item.span, root)
                if !returns_borrowed_view(builder.types, checked, result) {
                    for tr in temp_borrowed_roots.as_slice() {
                        builder.blocks[builder.current].instructions.push(Instruction(Operation.DropOwned(tr), item.span))
                    }
                }
                for fr in temp_forget_roots.as_slice() {
                    builder.emit_value(Operation.MoveOwned(fr), builder.owned[fr].value_type, item.span)
                    let mv = try builder.pop_value(item.span)
                    builder.emit(Operation.Ext(ExtOp.make(24u8, DataType.from_scalar(Scalar.Unit), mv.slot)), Scalar.Unit, item.span)
                    let _ = try builder.pop_value(item.span)
                }
            } else { builder.close(Terminator.CallNever(fn_id, take arguments, take variadic, item.span)) }
        },
        present(Binding.ThrowingCall(target, error, _)) => {
            let callee_res = checked[target.module_index].functions[target.index].result
            let result = if builder.types.product_of(callee_res).is_present() { present(callee_res) } else { value_type(mut builder.types, fact) }
            let owned = if let present(ty) = result { owns_value(checked, builder.types, ty) } else { false }
            let err_owned = owns_value(checked, builder.types, error)
            try builder.invoke(nylon_ir.InvokeTarget.Direct(FunctionId(target.module_index, target.index)), take arguments,
                result, error, item.span, present(first_default), owned, err_owned)
            if !builder.blocks[builder.current].terminator.is_present() {
                let keeps_borrow = if let present(r) = result { returns_borrowed_view(builder.types, checked, r) } else { false }
                if !keeps_borrow {
                    for tr in temp_borrowed_roots.as_slice() {
                        builder.blocks[builder.current].instructions.push(Instruction(Operation.DropOwned(tr), item.span))
                    }
                }
                for fr in temp_forget_roots.as_slice() {
                    builder.emit_value(Operation.MoveOwned(fr), builder.owned[fr].value_type, item.span)
                    let mv = try builder.pop_value(item.span)
                    builder.emit(Operation.Ext(ExtOp.make(24u8, DataType.from_scalar(Scalar.Unit), mv.slot)), Scalar.Unit, item.span)
                    let _ = try builder.pop_value(item.span)
                }
            }
        },
        present(Binding.CaptureCall(target, outcome, _)) => {
            let ty = builder.types.outcome_data(outcome)
            builder.emit_value(Operation.CaptureCall(FunctionId(target.module_index, target.index),
                take arguments), ty, item.span)
            if owns_value(checked, builder.types, ty) { try builder.protect(ty, item.span) }
            let root = builder.values[builder.values.len() - 1usize].root
            builder.drop_roots(first_default, item.span, root)
            if !returns_borrowed_view(builder.types, checked, ty) {
                for tr in temp_borrowed_roots.as_slice() {
                    builder.blocks[builder.current].instructions.push(Instruction(Operation.DropOwned(tr), item.span))
                }
            }
            for fr in temp_forget_roots.as_slice() {
                builder.emit_value(Operation.MoveOwned(fr), builder.owned[fr].value_type, item.span)
                let mv = try builder.pop_value(item.span)
                builder.emit(Operation.Ext(ExtOp.make(24u8, DataType.from_scalar(Scalar.Unit), mv.slot)), Scalar.Unit, item.span)
                let _ = try builder.pop_value(item.span)
            }
        },
        present(Binding.Construct(product)) => {
            let present(raw_result) = value_type(mut builder.types, fact) else { throw LoweringError.Inconsistent(item.span) }
            let result = if builder.types.region_product_of(raw_result).is_present() { raw_result } else { builder.types.product_data(product) }
            if is_union(builder.types, product) {
                if arguments.len() != 1usize || !any_named { throw LoweringError.Inconsistent(item.span) }
                let member = param_map[0usize]
                let field = try union_field_type(mut builder.types, checked, product, member, item.span)
                let value = Value(arguments[0usize], field, none)
                let constructed = try union_construct(mut builder, checked, product, member, value, item.span)
                builder.values.push(constructed)
                if owns_value(checked, builder.types, result) { try builder.protect(result, item.span) }
                return
            }
            if any_named {
                var reordered = with_capacity<usize>(arguments.len())
                reordered.resize(arguments.len(), 0usize)
                for ai in 0usize..arguments.len() {
                    if ai < param_map.len() && param_map[ai] < reordered.len() {
                        reordered[param_map[ai]] = arguments[ai]
                    }
                }
                arguments = reordered
            }
            if arguments.is_empty() && !checked[product.module_index].products[product.index].fields.is_empty() {
                // `MaybeUninit<T>.uninit()`/`zeroed()` have no payload argument: a zero payload
                // stands for the uninitialized one (any bit pattern is a valid MaybeUninit).
                let zero = try emit_zero_value(mut builder, checked, result, item.span)
                builder.values.push(zero)
            } else {
                builder.emit_value(Operation.Construct(product, take arguments), result, item.span)
            }
            if owns_value(checked, builder.types, result) { try builder.protect(result, item.span) }
            for tr in temp_borrowed_roots.as_slice() {
                builder.blocks[builder.current].instructions.push(Instruction(Operation.DropOwned(tr), item.span))
            }
            for fr in temp_forget_roots.as_slice() {
                builder.emit_value(Operation.MoveOwned(fr), builder.owned[fr].value_type, item.span)
                let mv = try builder.pop_value(item.span)
                builder.emit(Operation.Ext(ExtOp.make(24u8, DataType.from_scalar(Scalar.Unit), mv.slot)), Scalar.Unit, item.span)
                let _ = try builder.pop_value(item.span)
            }
        },
        present(Binding.ConstructRefCell(product)) => {
            let present(zero) = counter else { throw LoweringError.Inconsistent(item.span) }
            let fields = alloc.vec.from_array([zero, arguments[0usize]])
            let ty = builder.types.product_data(product)
            builder.emit_value(Operation.Construct(product, take fields), ty, item.span)
            try builder.protect(ty, item.span)
        },
        present(Binding.ConstructVariant(ordinal)) => {
            let present(owner) = fact.enumeration else { throw LoweringError.Inconsistent(item.span) }
            let ty = builder.types.enumeration_data(owner)
            if any_named {
                var reordered = with_capacity<usize>(arguments.len())
                reordered.resize(arguments.len(), 0usize)
                for ai in 0usize..arguments.len() {
                    if ai < param_map.len() && param_map[ai] < reordered.len() {
                        reordered[param_map[ai]] = arguments[ai]
                    }
                }
                builder.emit_value(Operation.ConstructVariant(owner, ordinal, take reordered), ty, item.span)
            } else {
                builder.emit_value(Operation.ConstructVariant(owner, ordinal, take arguments), ty, item.span)
            }
            if owns_value(checked, builder.types, ty) { try builder.protect(ty, item.span) }
            for tr in temp_borrowed_roots.as_slice() {
                builder.blocks[builder.current].instructions.push(Instruction(Operation.DropOwned(tr), item.span))
            }
            for fr in temp_forget_roots.as_slice() {
                builder.emit_value(Operation.MoveOwned(fr), builder.owned[fr].value_type, item.span)
                let mv = try builder.pop_value(item.span)
                builder.emit(Operation.Ext(ExtOp.make(24u8, DataType.from_scalar(Scalar.Unit), mv.slot)), Scalar.Unit, item.span)
                let _ = try builder.pop_value(item.span)
            }
        },
        _ => {
            if fact.binding.is_none() && item.kind.is(NodeKind.Call) {
                let callee = parsed.nodes[child(parsed, item, 0usize).index as usize]
                if callee.kind.is(NodeKind.Field) {
                    let member_node = parsed.nodes[child(parsed, callee, 1usize).index as usize]
                    let msp = read source.bytes.as_slice()[member_node.span.begin as usize..member_node.span.end as usize]
                    if (msp == b"min" || msp == b"max") && arguments.len() == 2usize, let present(sc) = fact.scalar {
                        let cmp = if msp == b"min" { Comparison.Less } else { Comparison.Greater }
                        let l_val = Value(arguments[0usize], DataType.from_scalar(sc), none)
                        let r_val = Value(arguments[1usize], DataType.from_scalar(sc), none)
                        builder.emit(Operation.Compare(cmp, sc, l_val.slot, r_val.slot), Scalar.Bool, item.span)
                        let cond = try builder.pop_value(item.span)
                        let base_vals = builder.values.len()
                        let done = builder.continuation(present(DataType.from_scalar(sc)), item.span)
                        builder.values.push(l_val)
                        let take_l = builder.continuation(none, item.span)
                        let yes = builder.edge(take_l)
                        builder.values.truncate(base_vals)
                        builder.values.push(r_val)
                        let take_r = builder.continuation(none, item.span)
                        let no = builder.edge(take_r)
                        builder.values.truncate(base_vals)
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
                    if msp == b"wrapping_neg" && arguments.len() == 1usize, let present(sc) = fact.scalar {
                        builder.emit(Operation.Integer(sc, 0u128), sc, item.span)
                        let zero = try builder.pop_value(item.span)
                        builder.emit(Operation.WrappingSub(sc, zero.slot, arguments[0usize]), sc, item.span)
                        return
                    }
                    if msp == b"is_ascii" && arguments.len() == 1usize {
                        let at = item.span
                        let raw_slot = arguments[0usize]
                        let recv_id = child(parsed, callee, 0usize)
                        let is_txt = if let present(rf) = expressions.expression(recv_id), let present(rt) = value_type(mut builder.types, rf) { builder.types.is_text_data(rt) } else { false }
                        let anon_bytes = builder.types.tracked_slice(SliceElement.Byte, SliceBacking.Anonymous)
                        let bslot = if is_txt {
                            builder.emit_value(Operation.TextBytes(raw_slot), anon_bytes, at)
                            (try builder.pop_value(at)).slot
                        } else { raw_slot }
                        let bval = Value(bslot, anon_bytes, none)
                        builder.emit(Operation.SliceLength(bslot), Scalar.Usize, at)
                        let blen = try builder.pop_value(at)
                        builder.emit(Operation.Integer(Scalar.Usize, 0u128), Scalar.Usize, at)
                        let zero = try builder.pop_value(at)
                        let base_vals = builder.values.len()
                        let done = builder.continuation(present(DataType.from_scalar(Scalar.Bool)), at)
                        let fail_blk = builder.continuation(none, at)
                        builder.values.push(zero)
                        builder.values.push(blen)
                        builder.values.push(bval)
                        let header = builder.continuation(none, at)
                        let enter_e = builder.edge(header)
                        builder.close(Terminator.Jump(take enter_e))
                        builder.enter(header)
                        let cur_i = builder.values[base_vals]
                        let cur_len = builder.values[base_vals + 1usize]
                        builder.emit(Operation.Compare(Comparison.Less, Scalar.Usize, cur_i.slot, cur_len.slot), Scalar.Bool, at)
                        let in_b = try builder.pop_value(at)
                        let step_blk = builder.continuation(none, at)
                        let go_step = builder.edge(step_blk)
                        builder.values.truncate(base_vals)
                        let ok_blk = builder.continuation(none, at)
                        let go_ok = builder.edge(ok_blk)
                        builder.close(Terminator.Branch(in_b.slot, take go_step, take go_ok))
                        builder.enter(step_blk)
                        let s_i = builder.values[base_vals]
                        let s_len = builder.values[base_vals + 1usize]
                        let s_b = builder.values[base_vals + 2usize]
                        builder.emit_value(Operation.SliceIndex(s_b.slot, s_i.slot, Scalar.Usize, DataType.from_scalar(Scalar.U8), false), DataType.from_scalar(Scalar.U8), at)
                        let ch = try builder.pop_value(at)
                        builder.emit(Operation.Integer(Scalar.U8, 128u128), Scalar.U8, at)
                        let lim = try builder.pop_value(at)
                        builder.emit(Operation.Compare(Comparison.Less, Scalar.U8, ch.slot, lim.slot), Scalar.Bool, at)
                        let is_a = try builder.pop_value(at)
                        builder.emit(Operation.Integer(Scalar.Usize, 1u128), Scalar.Usize, at)
                        let one = try builder.pop_value(at)
                        builder.emit(Operation.Arithmetic(Arithmetic.Add, Scalar.Usize, s_i.slot, one.slot), Scalar.Usize, at)
                        let next_i = try builder.pop_value(at)
                        builder.values.truncate(base_vals)
                        let go_fail = builder.edge(fail_blk)
                        builder.values.push(next_i)
                        builder.values.push(s_len)
                        builder.values.push(s_b)
                        let go_next = builder.edge(header)
                        builder.close(Terminator.Branch(is_a.slot, take go_next, take go_fail))
                        builder.enter(fail_blk)
                        builder.emit(Operation.Boolean(false), Scalar.Bool, at)
                        let ef = builder.edge(done)
                        builder.close(Terminator.Jump(take ef))
                        builder.enter(ok_blk)
                        builder.emit(Operation.Boolean(true), Scalar.Bool, at)
                        let eo = builder.edge(done)
                        builder.close(Terminator.Jump(take eo))
                        builder.enter(done)
                        return
                    }
                    if msp == b"copy_from_slice" && arguments.len() == 2usize {
                        let at = item.span
                        let dst_slot = arguments[0usize]
                        let src_slot = arguments[1usize]
                        let recv_id = child(parsed, callee, 0usize)
                        let args_node = parsed.nodes[child(parsed, item, 1usize).index as usize]
                        let arg0_id = child(parsed, args_node, 0usize)
                        let recv_ty = if let present(rf) = expressions.expression(recv_id) { value_type(mut builder.types, rf) } else { none }
                        let src_ty = if let present(af) = expressions.expression(arg0_id) { value_type(mut builder.types, af) } else { none }
                        let elem_ty = if let present(st) = src_ty, let present(el) = builder.types.slice_element_of(st) { el }
                            else if let present(arr) = builder.types.array_or_place_opt(src_ty) { DataType.from_scalar(arr.element) }
                            else if let present(rt) = recv_ty, let present(el) = builder.types.slice_element_of(rt) { el }
                            else if let present(arr) = builder.types.array_or_place_opt(recv_ty) { DataType.from_scalar(arr.element) }
                            else { DataType.from_scalar(Scalar.U8) }
                        let dst_arr_opt: ScalarArray? = if let present(ty) = recv_ty, let present(arr) = builder.types.array_of(ty) { present(arr) } else if let present(ty) = recv_ty { builder.types.mut_array_place(ty) } else { none }
                        let src_arr_opt: ScalarArray? = if let present(arr) = builder.types.array_or_place_opt(src_ty) { present(arr) } else { none }
                        builder.emit(Operation.SliceLength(dst_slot), Scalar.Usize, at)
                        let dlen = try builder.pop_value(at)
                        builder.emit(Operation.SliceLength(src_slot), Scalar.Usize, at)
                        let slen = try builder.pop_value(at)
                        builder.emit(Operation.Compare(Comparison.Equal, Scalar.Usize, dlen.slot, slen.slot), Scalar.Bool, at)
                        let same_len = try builder.pop_value(at)
                        let base_vals = builder.values.len()
                        let bad_blk = builder.continuation(none, at)
                        let dst_val = Value(dst_slot, recv_ty.or(builder.types.byte_slice_pointer(nylon_types.PointerAccess.Mut)), none)
                        let anon_bytes = builder.types.tracked_slice(SliceElement.Byte, SliceBacking.Anonymous)
                        let src_val = Value(src_slot, src_ty.or(anon_bytes), none)
                        builder.values.push(dst_val)
                        builder.values.push(src_val)
                        builder.values.push(slen)
                        let copy_blk = builder.continuation(none, at)
                        let go_copy = builder.edge(copy_blk)
                        builder.values.truncate(base_vals)
                        let go_bad = builder.edge(bad_blk)
                        builder.close(Terminator.Branch(same_len.slot, take go_copy, take go_bad))
                        builder.enter(bad_blk)
                        let static_text = builder.types.text_data(SliceBacking.Static)
                        builder.emit_value(Operation.StaticView(b"source slice length does not match destination slice length".to_vec(), true), static_text, at)
                        let panic_msg = try builder.pop_value(at)
                        builder.close(Terminator.Panic(panic_msg.slot))
                        builder.enter(copy_blk)
                        let c_slen = try builder.pop_value(at)
                        let c_src = try builder.pop_value(at)
                        let c_dst = try builder.pop_value(at)
                        if dst_arr_opt.is_none() && src_arr_opt.is_none() {
                            let mut_ptr_ty = builder.types.thin_pointer(nylon_types.ThinPointer(nylon_types.PointerAccess.Mut, Pointee.Scalar(Scalar.U8)))
                            let rd_ptr_ty = builder.types.thin_pointer(nylon_types.ThinPointer(nylon_types.PointerAccess.Read, Pointee.Scalar(Scalar.U8)))
                            builder.emit_value(Operation.Ext(ExtOp.make(25u8, mut_ptr_ty, c_dst.slot)), mut_ptr_ty, at)
                            let dst_ptr = try builder.pop_value(at)
                            builder.emit_value(Operation.Ext(ExtOp.make(25u8, rd_ptr_ty, c_src.slot)), rd_ptr_ty, at)
                            let src_ptr = try builder.pop_value(at)
                            builder.emit(Operation.Ext(ExtOp.make(7u8, elem_ty, src_ptr.slot, dst_ptr.slot, c_slen.slot)), Scalar.Unit, at)
                            return
                        }
                        builder.emit(Operation.Integer(Scalar.Usize, 0u128), Scalar.Usize, at)
                        let zero = try builder.pop_value(at)
                        let done = builder.continuation(none, at)
                        builder.values.push(zero)
                        builder.values.push(c_slen)
                        builder.values.push(c_dst)
                        builder.values.push(c_src)
                        let header = builder.continuation(none, at)
                        let enter_e = builder.edge(header)
                        builder.close(Terminator.Jump(take enter_e))
                        builder.enter(header)
                        let cur_i = builder.values[base_vals]
                        let cur_len = builder.values[base_vals + 1usize]
                        builder.emit(Operation.Compare(Comparison.Less, Scalar.Usize, cur_i.slot, cur_len.slot), Scalar.Bool, at)
                        let in_b = try builder.pop_value(at)
                        let step_blk = builder.continuation(none, at)
                        let go_step = builder.edge(step_blk)
                        builder.values.truncate(base_vals)
                        let go_done = builder.edge(done)
                        builder.close(Terminator.Branch(in_b.slot, take go_step, take go_done))
                        builder.enter(step_blk)
                        let s_i = builder.values[base_vals]
                        let s_len = builder.values[base_vals + 1usize]
                        let s_dst = builder.values[base_vals + 2usize]
                        let s_src = builder.values[base_vals + 3usize]
                        builder.emit_value(Operation.SliceIndex(s_src.slot, s_i.slot, Scalar.Usize, elem_ty, false), elem_ty, at)
                        let sb = try builder.pop_value(at)
                        if let present(arr) = dst_arr_opt {
                            builder.emit_value(Operation.IndexArray(arr, s_dst.slot, s_i.slot, Scalar.Usize), builder.types.place(Pointee.Scalar(arr.element), PointerAccess.Mut), at)
                            let dp = try builder.pop_value(at)
                            try builder.store(dp, sb, at)
                        } else {
                            let mut_ptr_ty = builder.types.thin_pointer(nylon_types.ThinPointer(nylon_types.PointerAccess.Mut, Pointee.Scalar(Scalar.U8)))
                            builder.emit_value(Operation.Ext(ExtOp.make(25u8, mut_ptr_ty, s_dst.slot)), mut_ptr_ty, at)
                            let dp = try builder.pop_value(at)
                            builder.emit_value(Operation.Ext(ExtOp.make(4u8, elem_ty, dp.slot, s_i.slot)), mut_ptr_ty, at)
                            let ep = try builder.pop_value(at)
                            builder.emit(Operation.Ext(ExtOp.make(6u8, elem_ty, ep.slot, sb.slot)), Scalar.Unit, at)
                            let _ = try builder.pop_value(at)
                        }
                        builder.emit(Operation.Integer(Scalar.Usize, 1u128), Scalar.Usize, at)
                        let one = try builder.pop_value(at)
                        builder.emit(Operation.Arithmetic(Arithmetic.Add, Scalar.Usize, s_i.slot, one.slot), Scalar.Usize, at)
                        let next_i = try builder.pop_value(at)
                        builder.values.truncate(base_vals)
                        builder.values.push(next_i)
                        builder.values.push(s_len)
                        builder.values.push(s_dst)
                        builder.values.push(s_src)
                        let go_next = builder.edge(header)
                        builder.close(Terminator.Jump(take go_next))
                        builder.enter(done)
                        builder.emit(Operation.Unit, Scalar.Unit, at)
                        return
                    }
                }
            }
            throw LoweringError.Inconsistent(item.span)
        }
    }
}

fn decode_format_piece(read raw_quoted: [u8], span: Span): List<u8> throws LoweringError {
    var diagnostics = Diagnostics()
    let present(bytes) = text_literal(raw_quoted, span, mut diagnostics) else {
        throw LoweringError.Inconsistent(span)
    }
    bytes
}

fn push_unescaped_format_piece(mut dst: List<u8>, read raw: [u8]): Unit {
    var pos = 0usize
    while pos < raw.len() {
        let byte = raw[pos]
        pos += 1usize
        if (byte == b'{' || byte == b'}') && pos < raw.len() && raw[pos] == byte {
            pos += 1usize
        }
        dst.push(byte)
    }
}

fn track_temp_format_root<region r>(mut builder: Builder<region r>, root: usize): Unit {
    if builder.owned[root].parameter.is_present() { return }
    for lv in builder.locals.as_slice() {
        if lv.value.root == present(root) { return }
    }
    builder.format_roots.push(root)
}

fn lower_format_recipe<region r>(mut builder: Builder<region r>, read source: SourceFile, read parsed: Parsed,
    read expressions: BodyFacts, read checked: List<CheckedModule>, id: NodeId): Unit throws LoweringError {
    let item = parsed.nodes[id.index as usize]
    let span = item.span
    let present(fact) = expressions.expression(id) else { throw LoweringError.Inconsistent(span) }
    let present(Binding.FormatRecipe(msg_fn, tf_fn, piece_fn, field_prod)) = fact.binding else {
        throw LoweringError.Inconsistent(span)
    }
    let present(view) = fact.view else { throw LoweringError.Inconsistent(span) }
    var hole_count = 0usize
    for index in item.children.begin..item.children.end {
        let part = parsed.nodes[parsed.children[index as usize].index as usize]
        if part.kind.is(NodeKind.FormatHole) && part.children.end > part.children.begin {
            hole_count += 1usize
        }
    }
    var hole_vals = with_capacity<Value>(hole_count)
    for _ in 0usize..hole_count {
        hole_vals.push(try builder.pop_value(span))
    }
    hole_vals.reverse()
    let piece_ty = try field_data_type(mut builder.types, checked[field_prod.module_index].products[field_prod.index].fields[0usize].field_type, span)
    let render_ft = try field_data_type(mut builder.types, checked[field_prod.module_index].products[field_prod.index].fields[3usize].field_type, span)
    let present(render_contract) = builder.types.callable_of(render_ft) else {
        throw LoweringError.Inconsistent(span)
    }
    var raw_piece = b"\"".to_vec()
    var hole_idx = 0usize
    var field_slots = with_capacity<usize>(hole_count)
    for index in item.children.begin..item.children.end {
        let part_id = parsed.children[index as usize]
        let part = parsed.nodes[part_id.index as usize]
        if part.kind.is(NodeKind.FormatPiece) {
            push_unescaped_format_piece(mut raw_piece, read source.bytes.as_slice()[part.span.begin as usize..part.span.end as usize])
            continue
        }
        if !(part.kind.is(NodeKind.FormatHole) && part.children.end > part.children.begin) { continue }
        raw_piece.push(b'"')
        let prefix_bytes = try decode_format_piece(raw_piece.as_slice(), span)
        raw_piece = b"\"".to_vec()
        let static_text = builder.types.text_data(SliceBacking.Static)
        builder.emit_value(Operation.StaticView(take prefix_bytes, true), static_text, span)
        let prefix_text = try builder.pop_value(span)
        let hv = hole_vals[hole_idx]
        hole_idx += 1usize
        let part_fact = expressions.expression(part_id)
        if let present(pf) = part_fact, let present(Binding.FunctionAddress(render_target)) = pf.binding {
            let addr = if let present(r) = hv.root {
                track_temp_format_root(mut builder, r)
                try builder.read_value(hv, span, false)
            } else if builder.types.stored_type(hv.value_type).is_present() ||
                (if let present(_) = builder.types.pointer_of(hv.value_type) { true } else { false }) {
                hv
            } else if let present(e) = builder.types.enumeration_of(hv.value_type) {
                let tag_sc = checked[e.module_index].enumerations[e.index].representation.tag().or(Scalar.I32)
                builder.emit(Operation.Cast(tag_sc, tag_sc, hv.slot), tag_sc, span)
                let cast_v = try builder.pop_value(span)
                try builder.address(cast_v, span)
                try builder.pop_value(span)
            } else {
                try builder.address(hv, span)
                try builder.pop_value(span)
            }
            let ptr_u8_ty = builder.types.thin_pointer(nylon_types.ThinPointer(nylon_types.PointerAccess.Read, Pointee.Scalar(Scalar.U8)))
            builder.emit_value(Operation.Ext(ExtOp.make(3u8, ptr_u8_ty, addr.slot)), ptr_u8_ty, span)
            let ptr_u8 = try builder.pop_value(span)
            builder.emit_value(Operation.Call(FunctionId(piece_fn.module_index, piece_fn.index),
                alloc.vec.from_array([prefix_text.slot])), piece_ty, span)
            let piece_val = try builder.pop_value(span)
            builder.emit(Operation.Integer(Scalar.Usize, 0u128), Scalar.Usize, span)
            let zero_val = try builder.pop_value(span)
            builder.emit_value(Operation.FunctionAddress(FunctionId(render_target.module_index, render_target.index), render_contract),
                builder.types.callable_data(render_contract), span)
            let fn_val = try builder.pop_value(span)
            builder.emit_value(Operation.Construct(field_prod,
                alloc.vec.from_array([piece_val.slot, ptr_u8.slot, zero_val.slot, fn_val.slot])),
                builder.types.product_data(field_prod), span)
            field_slots.push((try builder.pop_value(span)).slot)
        } else {
            let text_val = if builder.types.is_text_data(hv.value_type) {
                hv
            } else if let present(bp) = builder.types.read_byte_product_of(hv.value_type) {
                let anon_bytes = builder.types.tracked_slice(SliceElement.Byte, SliceBacking.Anonymous)
                let anon_text = builder.types.text_data(SliceBacking.Anonymous)
                builder.emit_value(Operation.ProjectByteTail(bp, hv.slot), anon_bytes, span)
                let bv = try builder.pop_value(span)
                builder.emit_value(Operation.Ext(ExtOp.make(3u8, anon_text, bv.slot)), anon_text, span)
                try builder.pop_value(span)
            } else if let present((rp, _)) = builder.types.region_product_of(hv.value_type),
                checked[rp.module_index].products[rp.index].fields.len() == 1usize,
                let present((bp, 0usize, PointerAccess.Read)) = builder.types.field_region_product_of(checked[rp.module_index].products[rp.index].fields[0usize].field_type),
                checked[bp.module_index].products[bp.index].layout.is_none() {
                let place_v = if let present(r) = hv.root {
                    track_temp_format_root(mut builder, r)
                    let borrowed_disp = try builder.read_value(hv, span, false)
                    builder.emit_value(Operation.LoadField(rp, 0usize, borrowed_disp.slot), builder.types.place(Pointee.Product(bp), PointerAccess.Read), span)
                    try builder.pop_value(span)
                } else {
                    builder.emit_value(Operation.Project(rp, 0usize, hv.slot), builder.types.place(Pointee.Product(bp), PointerAccess.Read), span)
                    try builder.pop_value(span)
                }
                let anon_bytes = builder.types.tracked_slice(SliceElement.Byte, SliceBacking.Anonymous)
                let anon_text = builder.types.text_data(SliceBacking.Anonymous)
                builder.emit_value(Operation.ProjectByteTail(bp, place_v.slot), anon_bytes, span)
                let bv = try builder.pop_value(span)
                builder.emit_value(Operation.Ext(ExtOp.make(3u8, anon_text, bv.slot)), anon_text, span)
                try builder.pop_value(span)
            } else if let present((bp, _)) = builder.types.product_place(hv.value_type),
                checked[bp.module_index].products[bp.index].layout.is_none() {
                let rbp_ty = builder.types.read_byte_product(bp)
                builder.emit_value(Operation.Ext(ExtOp.make(3u8, rbp_ty, hv.slot)), rbp_ty, span)
                let rbp = try builder.pop_value(span)
                let anon_bytes = builder.types.tracked_slice(SliceElement.Byte, SliceBacking.Anonymous)
                let anon_text = builder.types.text_data(SliceBacking.Anonymous)
                builder.emit_value(Operation.ProjectByteTail(bp, rbp.slot), anon_bytes, span)
                let bv = try builder.pop_value(span)
                builder.emit_value(Operation.Ext(ExtOp.make(3u8, anon_text, bv.slot)), anon_text, span)
                try builder.pop_value(span)
            } else {
                let prod_opt: (ProductId, bool)? = if let present((p, _)) = builder.types.product_place(hv.value_type) { present((p, true)) } else if let present(p) = builder.types.product_of(hv.value_type) { present((p, false)) } else { none }
                let present((p, is_pl)) = prod_opt else { throw LoweringError.Inconsistent(span) }
                let present(chain) = unwrap_byte_list_chain(checked, builder.types, p) else { throw LoweringError.Inconsistent(span) }
                var cur_v = if let present(r) = hv.root {
                    track_temp_format_root(mut builder, r)
                    try builder.read_value(hv, span, false)
                } else if is_pl {
                    hv
                } else {
                    try builder.address(hv, span)
                    try builder.pop_value(span)
                }
                var ci = 0usize
                while ci + 1usize < chain.len() {
                    let outer = chain[ci]
                    let inner = chain[ci + 1usize]
                    builder.emit_value(Operation.ProjectStorage(outer, 0usize, cur_v.slot), builder.types.place(Pointee.Product(inner), PointerAccess.Read), span)
                    cur_v = try builder.pop_value(span)
                    ci += 1usize
                }
                let list_p = chain[chain.len() - 1usize]
                let ptr_dt = try field_data_type(mut builder.types, checked[list_p.module_index].products[list_p.index].fields[0usize].field_type, span)
                builder.emit_value(Operation.LoadField(list_p, 0usize, cur_v.slot), ptr_dt, span)
                let p_v = try builder.pop_value(span)
                builder.emit_value(Operation.LoadField(list_p, 1usize, cur_v.slot), DataType.from_scalar(Scalar.Usize), span)
                let l_v = try builder.pop_value(span)
                let anon_bytes = builder.types.tracked_slice(SliceElement.Byte, SliceBacking.Anonymous)
                let anon_text = builder.types.text_data(SliceBacking.Anonymous)
                builder.emit_value(Operation.Ext(ExtOp.make(8u8, anon_bytes, p_v.slot, l_v.slot)), anon_bytes, span)
                let b_v = try builder.pop_value(span)
                builder.emit_value(Operation.Ext(ExtOp.make(3u8, anon_text, b_v.slot)), anon_text, span)
                try builder.pop_value(span)
            }
            builder.emit_value(Operation.Call(FunctionId(tf_fn.module_index, tf_fn.index),
                alloc.vec.from_array([text_val.slot, prefix_text.slot])), builder.types.product_data(field_prod), span)
            field_slots.push((try builder.pop_value(span)).slot)
        }
    }
    raw_piece.push(b'"')
    let tail_bytes = try decode_format_piece(raw_piece.as_slice(), span)
    let static_text = builder.types.text_data(SliceBacking.Static)
    builder.emit_value(Operation.StaticView(take tail_bytes, true), static_text, span)
    let tail_text = try builder.pop_value(span)
    let site = 0x8000_0000u32 | id.index
    let stack_slice_ty = builder.types.tracked_slice(SliceElement.Product(field_prod), SliceBacking.Temporary(site))
    builder.emit_value(Operation.StackSlice(site, field_prod, take field_slots), stack_slice_ty, span)
    let slice_val = try builder.pop_value(span)
    builder.emit_value(Operation.Call(FunctionId(msg_fn.module_index, msg_fn.index),
        alloc.vec.from_array([slice_val.slot, tail_text.slot])), view, span)
}

// Direct-parent slots from erased shape `from` to `to` (mirrors frontend checking/erasure.ny).
fn erased_path(read checked: List<CheckedModule>, from: usize, to: usize): List<usize> {
    if from == to { return List<usize>() }
    let parents = read checked[0usize].erased_shapes[from].parents
    for slot in 0usize..parents.len() {
        let rest = erased_path(checked, parents[slot], to)
        if parents[slot] == to || !rest.is_empty() {
            var path = List<usize>()
            path.push(slot)
            for step in rest.as_slice() { { let copied0 = step; path.push(copied0) } }
            return path
        }
    }
    List<usize>()
}
