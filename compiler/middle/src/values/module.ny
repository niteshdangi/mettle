import alloc.vec.{ List, with_capacity }
import nylon_foundation.{ Span }
import nylon_frontend.{ Binding, BodyFacts, CheckedModule, IntegerMethod, SourceFile, SourceModule }
import nylon_ir.{ Arithmetic, ArrayArgument, Bitwise, Comparison, ExtOp, FunctionId, Operation, Terminator }
import nylon_syntax.{ NodeKind, Parsed }
import nylon_types.{ CopyPayload, DataType, Pointee, PointerAccess, Scalar, ScalarArray, SliceBacking, SliceElement }
import super.{ Builder, LoweringError, UnsupportedReason, Value, Work, child, coerce_call_arg, owns_value, value_type }
import super.value_helpers.{ emit_zero_array_place, store_backing_array }
import super.indexing.{ stored_array_parts }
import super.patterns.{ field_data_type }
import binary_ops.{ comparison_operand, drop_unbound_operand, lower_binary, operator_borrows }
import call_lowering.{ lower_call }
import format_recipe.{ lower_format_recipe }

internal module assignment;
internal module equality;
internal module binary_ops;
internal module call_lowering;
internal module format_recipe;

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
        _ => { throw LoweringError.Inconsistent(builder.current_span()) }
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
            } else if let present(vty) = arr_vt, let present((element, count)) = stored_array_parts(builder.types, vty) {
                let present(layout) = nylon_types.store.layout.object_layout(builder.types, vty.id()) else {
                    throw LoweringError.Unsupported(item.span, UnsupportedReason.LayoutUnavailable)
                }
                let backing = store_backing_array(layout.size, layout.alignment)
                let place = try emit_zero_array_place(mut builder, backing, item.span)
                let element_type = if let present(scalar) = nylon_types.id_scalar(element) { DataType.from_scalar(scalar) }
                    else { DataType.Store(element) }
                let pointer = builder.types.ensure_thin_pointer(nylon_types.ThinPointer(PointerAccess.Mut, Pointee.Store(element)))
                if item.kind.is(NodeKind.Repeat) {
                    let raw = try builder.pop_value(item.span)
                    let value = if raw.root.is_present() { try builder.take_value(raw, item.span) } else { raw }
                    for position in 0u64..count {
                        builder.emit(Operation.Integer(Scalar.Usize, position as u128), Scalar.Usize, item.span)
                        let index = try builder.pop_value(item.span)
                        builder.emit_value(Operation.Ext(ExtOp.make(4u8, element_type, place.slot, index.slot)), place.value_type, item.span)
                        let destination = try builder.pop_value(item.span)
                        builder.emit_value(Operation.Ext(ExtOp.make(3u8, pointer, destination.slot)), pointer, item.span)
                        let typed = try builder.pop_value(item.span)
                        builder.emit(Operation.Ext(ExtOp.make(6u8, element_type, typed.slot, value.slot)), Scalar.Unit, item.span)
                        let _ = try builder.pop_value(item.span)
                    }
                } else {
                    var elements = with_capacity<Value>(count as usize)
                    for _ in 0u64..count { elements.push(try builder.pop_value(item.span)) }
                    elements.reverse()
                    for position in 0u64..count {
                        let raw = elements[position as usize]
                        let value = if raw.root.is_present() { try builder.take_value(raw, item.span) } else { raw }
                        builder.emit(Operation.Integer(Scalar.Usize, position as u128), Scalar.Usize, item.span)
                        let index = try builder.pop_value(item.span)
                        builder.emit_value(Operation.Ext(ExtOp.make(4u8, element_type, place.slot, index.slot)), place.value_type, item.span)
                        let destination = try builder.pop_value(item.span)
                        builder.emit_value(Operation.Ext(ExtOp.make(3u8, pointer, destination.slot)), pointer, item.span)
                        let typed = try builder.pop_value(item.span)
                        builder.emit(Operation.Ext(ExtOp.make(6u8, element_type, typed.slot, value.slot)), Scalar.Unit, item.span)
                        let _ = try builder.pop_value(item.span)
                    }
                }
                builder.emit_value(Operation.Ext(ExtOp.make(5u8, vty, place.slot)), vty, item.span)
                if owns_value(checked, builder.types, vty) { try builder.protect(vty, item.span) }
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
        _ => { throw LoweringError.Inconsistent(builder.current_span()) }
    }
}
