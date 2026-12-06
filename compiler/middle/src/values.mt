import alloc.vec.{ List, with_capacity }
import mettle_foundation.Span
import mettle_frontend.{ Binding, BodyFacts, CheckedModule, IntegerMethod, SourceFile, SourceModule, source_file }
import mettle_frontend as frontend
import mettle_ir.{ Arithmetic, ArrayArgument, Bitwise, Comparison, Edge, ExtOp, FunctionId, Instruction, Operation, Terminator }
import mettle_syntax.{ NodeId, NodeKind, Parsed }
import mettle_types.{ CopyPayload, DataType, FieldType, Pointee, ProductId, Scalar, ScalarArray, SliceBacking, SliceElement }
import super.{ Builder, LocalEvent, LoweringError, Value, Work, binary, callee_param_names, child, coerce_call_arg, emit_zero_value, lower_bytes_eq, operator, owns_value, value_type }
import super.places.storage_place
import super.match_arms.optional_cell_pointer;
import super.patterns.{ field_data_type }

pub parent fn lower_value_work(mut builder: Builder, task: Work, read sources: List<SourceModule>,
    read source: SourceFile, read parsed: Parsed, read expressions: BodyFacts,
    read checked: List<CheckedModule>): Unit throws LoweringError {
    match task {
        Work.Binary(id) => { try lower_binary(mut builder, source, parsed, expressions, checked, id) },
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
            let present(DataType.TrackedSlice(SliceElement.Product(element), SliceBacking.Temporary(site))) = fact.view else {
                throw LoweringError.Inconsistent(span)
            }
            let array = parsed.nodes[literal.index as usize]
            let count = (array.children.end - array.children.begin) as usize
            var operands = with_capacity<usize>(count)
            for _ in 0usize..count { operands.push((try builder.pop_value(span)).slot) }
            operands.reverse()
            builder.emit_value(Operation.StackSlice(site, element, take operands),
                DataType.TrackedSlice(SliceElement.Product(element), SliceBacking.Temporary(site)), span)
        },
        Work.CallWithArrays(id, has_receiver) => {
            let item = parsed.nodes[id.index as usize]
            let at = item.span
            let present(fact) = expressions.expression(id) else { throw LoweringError.Inconsistent(at) }
            let present(Binding.Function(target) | Binding.ValueReceiverCall(target)) = fact.binding else {
                throw LoweringError.Inconsistent(at)
            }
            let present(result) = value_type(fact) else { throw LoweringError.Inconsistent(at) }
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
                    let present(DataType.BorrowedProducts(element)) = arg_fact.view else {
                        throw LoweringError.Inconsistent(at)
                    }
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
            builder.emit_value(Operation.IntegerBigEndianBytes(scalar, value.slot), DataType.Array(array), span)
        },
        _ => { throw LoweringError.Inconsistent(Span(0, 0, 0)) }
    }
}

pub parent fn lower_aggregate_work(mut builder: Builder, task: Work, read source: SourceFile,
    read parsed: Parsed, read expressions: BodyFacts, read checked: List<CheckedModule>): Unit throws LoweringError {
    match task {
        Work.ArrayLiteral(id) => {
            let item = parsed.nodes[id.index as usize]
            let present(fact) = expressions.expression(id) else { throw LoweringError.Inconsistent(item.span) }
            if let present(DataType.Array(array)) = value_type(fact) {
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
                builder.emit_value(take op, DataType.Array(array), item.span)
            } else if let present(vty) = value_type(fact), let present((se, _)) = vty.slice() {
                if item.kind.is(NodeKind.Repeat) {
                    let raw_elem = try builder.pop_value(item.span)
                    let elem_v = if raw_elem.root.is_present() { try builder.take_value(raw_elem, item.span) } else { raw_elem }
                    var repeat_count = 0usize
                    if item.children.end - item.children.begin >= 2u32 {
                        let cnt_id = child(parsed, item, 1usize)
                        let cnt_node = parsed.nodes[cnt_id.index as usize]
                        if let present(cf) = expressions.expression(cnt_id), let present(bits) = cf.integer {
                            repeat_count = bits as usize
                        } else if cnt_node.kind.is(NodeKind.Integer) {
                            let sp = read source.bytes.as_slice()[cnt_node.span.begin as usize..cnt_node.span.end as usize]
                            for b in sp {
                                if b >= b'0' && b <= b'9' { repeat_count = repeat_count * 10usize + (b - b'0') as usize }
                            }
                        }
                    }
                    var elements = with_capacity<usize>(repeat_count)
                    let elem_slot = elem_v.slot
                    for _ in 0usize..repeat_count { let s = elem_slot; elements.push(s) }
                    builder.emit_value(Operation.SliceLiteral(se, take elements), SliceBacking.Anonymous.view(se), item.span)
                } else {
                    let count = (item.children.end - item.children.begin) as usize
                    var elements = with_capacity<usize>(count)
                    var moved_slots = List<usize>()
                    for _ in 0usize..count {
                        let raw_el = try builder.pop_value(item.span)
                        let el_slot = if raw_el.root.is_present() {
                            let t = try builder.take_value(raw_el, item.span)
                            let ts1 = t.slot
                            let ts2 = ts1
                            moved_slots.push(ts1)
                            ts2
                        } else { raw_el.slot }
                        elements.push(el_slot)
                    }
                    elements.reverse()
                    builder.emit_value(Operation.SliceLiteral(se, take elements), SliceBacking.Anonymous.view(se), item.span)
                    if !moved_slots.is_empty() {
                        let sl_val = try builder.pop_value(item.span)
                        for moved_slot in moved_slots.as_slice() {
                            builder.emit(Operation.Ext(ExtOp.make(24u8, DataType.Scalar(Scalar.Unit), moved_slot)), Scalar.Unit, item.span)
                            let _ = try builder.pop_value(item.span)
                        }
                        builder.values.push(sl_val)
                    }
                }
            } else {
                throw LoweringError.Inconsistent(item.span)
            }
        },
        Work.ListEnd(is_last, at) => {
            let base = try builder.pop_value(at)
            let present(list_id) = match base.value_type {
                DataType.Product(product) | DataType.ProductPlace(product) | DataType.ReadProductPlace(product) => present(product),
                _ => none
            } else { throw LoweringError.Inconsistent(at) }
            let fields = read checked[list_id.module_index].products[list_id.index].fields
            if fields.len() != 4usize { throw LoweringError.Inconsistent(at) }
            let FieldType.ThinPointer(_, elem_pt) = fields[0usize].field_type else { throw LoweringError.Inconsistent(at) }
            let cp = match elem_pt {
                Pointee.Scalar(scalar) => CopyPayload.Scalar(scalar),
                Pointee.Product(product) => CopyPayload.Product(product),
                Pointee.Enumeration(enumeration) => CopyPayload.Enumeration(enumeration)
            }
            let elem_ty = cp.value_type()
            let opt_ty = DataType.Optional(cp)
            let place = if base.root.is_present() { try builder.read_value(base, at, false) } else { base }
            let ptr_dt = try field_data_type(fields[0usize].field_type, at)
            builder.emit_value(Operation.LoadField(list_id, 0usize, place.slot), ptr_dt, at)
            let ptr_v = try builder.pop_value(at)
            builder.emit_value(Operation.LoadField(list_id, 1usize, place.slot), DataType.Scalar(Scalar.Usize), at)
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
            builder.emit_value(Operation.Ext(ExtOp.make(5u8, elem_ty, element_pointer.slot)), elem_ty, at)
            let element = try builder.pop_value(at)
            builder.emit_value(Operation.ConstructOptional(cp, present(element.slot)), opt_ty, at)
            let some_join = builder.edge(done)
            builder.close(Terminator.Jump(take some_join))
            builder.enter(done)
        },
        _ => { throw LoweringError.Inconsistent(Span(0, 0, 0)) }
    }
}

pub parent fn lower_assignment(mut builder: Builder, read source: SourceFile, read parsed: Parsed, read expressions: BodyFacts, read signature: frontend.Function, read checked: List<CheckedModule>, id: NodeId): Unit throws LoweringError {
    let item = parsed.nodes[id.index as usize]
    let at = item.span
    let present(fact) = expressions.expression(id) else { throw LoweringError.Inconsistent(at) }
    if let present(Binding.ListIndex(product)) = fact.binding {
        let idx_val = try builder.pop_value(at)
        let val = try builder.pop_value(at)
        var target = child(parsed, item, 0usize)
        while parsed.nodes[target.index as usize].kind.is(NodeKind.Group) {
            target = child(parsed, parsed.nodes[target.index as usize], 0usize)
        }
        let base_id = child(parsed, parsed.nodes[target.index as usize], 0usize)
        let base = try storage_place(mut builder, source, parsed, checked, expressions, signature, base_id)
        let ptr_ty = checked[product.module_index].products[product.index].fields[0usize].field_type
        let ptr_dt = try field_data_type(ptr_ty, at)
        builder.emit_value(Operation.LoadField(product, 0usize, base.slot), ptr_dt, at)
        let ptr_val = try builder.pop_value(at)
        var raw_val = try builder.take_value(val, at)
        if let present(rst) = raw_val.value_type.stored_type() {
            builder.emit_value(Operation.Ext(ExtOp.make(5u8, rst, raw_val.slot)), rst, at)
            raw_val = try builder.pop_value(at)
        }
        builder.emit_value(Operation.Ext(ExtOp.make(4u8, raw_val.value_type, ptr_val.slot, idx_val.slot)), ptr_dt, at)
        let elem_ptr = try builder.pop_value(at)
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
        let base = try storage_place(mut builder, source, parsed, checked, expressions, signature, child(parsed, parsed.nodes[target.index as usize], 0usize), true)
        let raw_right = try builder.take_value(right, at)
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
        if right.value_type.is_read_place() { throw LoweringError.Unsupported(at) }
        var raw = try builder.take_value(right, at)
        if let DataType.ProductPlace(rp) = raw.value_type {
            let fty = try field_data_type(checked[product.module_index].products[product.index].fields[member].field_type, at)
            if fty.is(DataType.Product(rp)) {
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
        } else if let present(Binding.ProjectPlace(_, _) | Binding.Project(_, _)) = fact.binding {
            try storage_place(mut builder, source, parsed, checked, expressions, signature, child(parsed, item, 0usize), true)
        } else if parsed.nodes[child(parsed, item, 0usize).index as usize].kind.is(NodeKind.Field) {
            let base_f = child(parsed, item, 0usize)
            let f_node = parsed.nodes[base_f.index as usize]
            let owner_place = try storage_place(mut builder, source, parsed, checked, expressions, signature, child(parsed, f_node, 0usize), true)
            if let present(ff) = expressions.expression(base_f),
                let present(Binding.Project(owner, member) | Binding.ProjectPlace(owner, member) | Binding.LoadField(owner, member)) = ff.binding {
                let raw_right = try builder.take_value(right, at)
                builder.emit(Operation.Ext(ExtOp(17u8, 0u8, 1u8, Scalar.Unit, owner.module_index, owner.index, owner_place.slot, raw_right.slot, member)), Scalar.Unit, at)
                return
            }
            throw LoweringError.Inconsistent(at)
        } else { throw LoweringError.Inconsistent(at) }
    let spelling = try operator(source, item)
    if let present(Binding.Local(slot)) = fact.binding {
        if spelling != b"=" {
            let target = parsed.nodes[child(parsed, item, 0usize).index as usize].span
            builder.blocks[builder.current].locals.push(LocalEvent.Read(slot, target))
        }
        builder.blocks[builder.current].locals.push(LocalEvent.Initialize(slot))
    }
    let value = if spelling == b"=" { right } else {
        let left = try builder.load(destination, at)
        let operation = try binary(read spelling[0usize..spelling.len() - 1usize], left, right, at)
        builder.emit(take operation, try left.scalar(at), at)
        try builder.pop_value(at)
    }
    if let present(dest_root) = destination.root {
        if value.root != present(dest_root) {
            builder.blocks[builder.current].instructions.push(Instruction(Operation.DropOwned(dest_root), at))
            let raw = try builder.take_value(value, at)
            builder.blocks[builder.current].instructions.push(Instruction(Operation.InitOwned(dest_root, raw.slot), at))
        }
    } else if let DataType.Pointer(_) = destination.value_type {
        let raw = try builder.take_value(value, at)
        builder.emit(Operation.Ext(ExtOp.make(6u8, raw.value_type, destination.slot, raw.slot)), Scalar.Unit, at)
        let _ = try builder.pop_value(at)
    } else if let present(st) = destination.value_type.stored_type() {
        if owns_value(checked, st) {
            var raw = try builder.take_value(value, at)
            if let present(rst) = raw.value_type.stored_type() {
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

pub parent fn lower_binary(mut builder: Builder, read source: SourceFile, read parsed: Parsed, read expressions: BodyFacts, read checked: List<CheckedModule>, id: NodeId): Unit throws LoweringError {
    let item = parsed.nodes[id.index as usize]
    let at = item.span
    let right = try builder.pop_value(at)
    let left = try builder.pop_value(at)
    let present(fact) = expressions.expression(id) else { throw LoweringError.Inconsistent(at) }
    let present(scalar) = fact.scalar else { throw LoweringError.Inconsistent(at) }
    let op = try operator(source, item)
    if (op == b"==" || op == b"!=") && (left.value_type.is_byte_view() || left.value_type.is_text()) {
        try lower_bytes_eq(mut builder, left, right, op == b"==", at)
        return
    }
    if (op == b"<" || op == b"<=" || op == b">" || op == b">=") && (left.value_type.is_byte_view() || left.value_type.is_text()) {
        let lhs = if left.value_type.is_text() {
            builder.emit_value(Operation.TextBytes(left.slot), DataType.BorrowedBytes, at)
            try builder.pop_value(at)
        } else { left }
        let rhs = if right.value_type.is_text() {
            builder.emit_value(Operation.TextBytes(right.slot), DataType.BorrowedBytes, at)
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
        let done = builder.continuation(present(DataType.Scalar(Scalar.Bool)), at)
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
        builder.emit_value(Operation.SliceIndex(s_lhs.slot, s_i.slot, Scalar.Usize, DataType.Scalar(Scalar.U8), false), DataType.Scalar(Scalar.U8), at)
        let lb = try builder.pop_value(at)
        builder.emit_value(Operation.SliceIndex(s_rhs.slot, s_i.slot, Scalar.Usize, DataType.Scalar(Scalar.U8), false), DataType.Scalar(Scalar.U8), at)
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
    if (op == b"==" || op == b"!="), let DataType.ReadByteProduct(lp) = left.value_type, let DataType.ReadByteProduct(rp) = right.value_type {
        builder.emit_value(Operation.ProjectByteTail(lp, left.slot), DataType.BorrowedBytes, at)
        let lb = try builder.pop_value(at)
        builder.emit_value(Operation.ProjectByteTail(rp, right.slot), DataType.BorrowedBytes, at)
        let rb = try builder.pop_value(at)
        try lower_bytes_eq(mut builder, lb, rb, op == b"==", at)
        return
    }
    if (op == b"==" || op == b"!="), let present(DataType.Scalar(sc)) = left.value_type.slice_element() {
        let want_eq = op == b"=="
        builder.emit(Operation.SliceLength(left.slot), Scalar.Usize, at)
        let llen = try builder.pop_value(at)
        builder.emit(Operation.SliceLength(right.slot), Scalar.Usize, at)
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
        builder.emit_value(Operation.SliceIndex(s_lhs.slot, s_i.slot, Scalar.Usize, DataType.Scalar(sc), false), DataType.Scalar(sc), at)
        let lb = try builder.pop_value(at)
        builder.emit_value(Operation.SliceIndex(s_rhs.slot, s_i.slot, Scalar.Usize, DataType.Scalar(sc), false), DataType.Scalar(sc), at)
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
    if (op == b"==" || op == b"!="), let present(DataType.Product(elem_p)) = left.value_type.slice_element() {
        let want_eq = op == b"=="
        builder.emit(Operation.SliceLength(left.slot), Scalar.Usize, at)
        let llen = try builder.pop_value(at)
        builder.emit(Operation.SliceLength(right.slot), Scalar.Usize, at)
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
        builder.emit_value(Operation.Ext(ExtOp(21u8, 0u8, 1u8, Scalar.Unit, elem_p.module_index, elem_p.index, s_lhs.slot, s_i.slot, 0usize)), DataType.ReadProductPlace(elem_p), at)
        var lp = try builder.pop_value(at)
        builder.emit_value(Operation.Ext(ExtOp(21u8, 0u8, 1u8, Scalar.Unit, elem_p.module_index, elem_p.index, s_rhs.slot, s_i.slot, 0usize)), DataType.ReadProductPlace(elem_p), at)
        var rp = try builder.pop_value(at)
        var cur_p = elem_p
        var found_list: ProductId? = none
        var depth = 0usize
        while depth < 4usize {
            let cf = read checked[cur_p.module_index].products[cur_p.index].fields
            if cf.len() == 4usize, let FieldType.ThinPointer(_, Pointee.Scalar(Scalar.U8)) = cf[0usize].field_type {
                found_list = present(cur_p)
                break
            }
            if cf.len() == 1usize, let FieldType.Product(inner) = cf[0usize].field_type {
                cur_p = inner
                depth += 1usize
            } else { break }
        }
        let b_eq = if let present(list_p) = found_list {
            var walk_p = elem_p
            while !walk_p.is(list_p) {
                let FieldType.Product(inner) = checked[walk_p.module_index].products[walk_p.index].fields[0usize].field_type else { break }
                builder.emit_value(Operation.ProjectStorage(walk_p, 0usize, lp.slot), DataType.ReadProductPlace(inner), at)
                lp = try builder.pop_value(at)
                builder.emit_value(Operation.ProjectStorage(walk_p, 0usize, rp.slot), DataType.ReadProductPlace(inner), at)
                rp = try builder.pop_value(at)
                walk_p = inner
            }
            let ptr_dt = try field_data_type(checked[list_p.module_index].products[list_p.index].fields[0usize].field_type, at)
            builder.emit_value(Operation.LoadField(list_p, 0usize, lp.slot), ptr_dt, at)
            let lptr = try builder.pop_value(at)
            builder.emit_value(Operation.LoadField(list_p, 1usize, lp.slot), DataType.Scalar(Scalar.Usize), at)
            let l_len = try builder.pop_value(at)
            builder.emit_value(Operation.Ext(ExtOp.make(8u8, DataType.BorrowedBytes, lptr.slot, l_len.slot)), DataType.BorrowedBytes, at)
            let lbytes = try builder.pop_value(at)
            builder.emit_value(Operation.LoadField(list_p, 0usize, rp.slot), ptr_dt, at)
            let rptr = try builder.pop_value(at)
            builder.emit_value(Operation.LoadField(list_p, 1usize, rp.slot), DataType.Scalar(Scalar.Usize), at)
            let r_len = try builder.pop_value(at)
            builder.emit_value(Operation.Ext(ExtOp.make(8u8, DataType.BorrowedBytes, rptr.slot, r_len.slot)), DataType.BorrowedBytes, at)
            let rbytes = try builder.pop_value(at)
            try lower_bytes_eq(mut builder, lbytes, rbytes, true, at)
            try builder.pop_value(at)
        } else {
            builder.emit(Operation.Boolean(true), Scalar.Bool, at)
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
    if (op == b"==" || op == b"!="), let present(p) = match left.value_type {
        DataType.Product(p) | DataType.ReadProductPlace(p) | DataType.ProductPlace(p) => present(p),
        _ => none
    } {
        let want_eq = op == b"=="
        let fields = read checked[p.module_index].products[p.index].fields
        let mut_list_p = {
            var cur_p = p
            var found_list: ProductId? = none
            var depth = 0usize
            while depth < 4usize {
                let cf = read checked[cur_p.module_index].products[cur_p.index].fields
                if cf.len() == 4usize, let FieldType.ThinPointer(_, Pointee.Scalar(Scalar.U8)) = cf[0usize].field_type {
                    found_list = present(cur_p)
                    break
                }
                if cf.len() == 1usize, let FieldType.Product(inner) = cf[0usize].field_type {
                    cur_p = inner
                    depth += 1usize
                } else { break }
            }
            found_list
        }
        if let present(list_p) = mut_list_p {
            var lp = if left.root.is_present() { try builder.read_value(left, at, false) } else { left }
            var rp = if right.root.is_present() { try builder.read_value(right, at, false) } else { right }
            var cur_p = p
            while !cur_p.is(list_p) {
                let FieldType.Product(inner) = checked[cur_p.module_index].products[cur_p.index].fields[0usize].field_type else { break }
                builder.emit_value(Operation.ProjectStorage(cur_p, 0usize, lp.slot), DataType.ReadProductPlace(inner), at)
                lp = try builder.pop_value(at)
                builder.emit_value(Operation.ProjectStorage(cur_p, 0usize, rp.slot), DataType.ReadProductPlace(inner), at)
                rp = try builder.pop_value(at)
                cur_p = inner
            }
            let ptr_dt = try field_data_type(checked[list_p.module_index].products[list_p.index].fields[0usize].field_type, at)
            builder.emit_value(Operation.LoadField(list_p, 0usize, lp.slot), ptr_dt, at)
            let lptr = try builder.pop_value(at)
            builder.emit_value(Operation.LoadField(list_p, 1usize, lp.slot), DataType.Scalar(Scalar.Usize), at)
            let llen = try builder.pop_value(at)
            builder.emit_value(Operation.Ext(ExtOp.make(8u8, DataType.BorrowedBytes, lptr.slot, llen.slot)), DataType.BorrowedBytes, at)
            let lbytes = try builder.pop_value(at)
            builder.emit_value(Operation.LoadField(list_p, 0usize, rp.slot), ptr_dt, at)
            let rptr = try builder.pop_value(at)
            builder.emit_value(Operation.LoadField(list_p, 1usize, rp.slot), DataType.Scalar(Scalar.Usize), at)
            let rlen = try builder.pop_value(at)
            builder.emit_value(Operation.Ext(ExtOp.make(8u8, DataType.BorrowedBytes, rptr.slot, rlen.slot)), DataType.BorrowedBytes, at)
            let rbytes = try builder.pop_value(at)
            try lower_bytes_eq(mut builder, lbytes, rbytes, want_eq, at)
            let res = try builder.pop_value(at)
            builder.drop_value(left, at)
            builder.drop_value(right, at)
            builder.values.push(res)
            return
        }
        var all_scalar = !fields.is_empty()
        for f in fields.as_slice() {
            if let FieldType.Scalar(_) = f.field_type {} else { all_scalar = false; break }
        }
        if all_scalar {
            let l_is_place = left.value_type.stored_type().is_present()
            let r_is_place = right.value_type.stored_type().is_present()
            var acc: Value? = none
            for fi in 0usize..fields.len() {
                let FieldType.Scalar(sc) = fields[fi].field_type else { throw LoweringError.Inconsistent(at) }
                if l_is_place { builder.emit_value(Operation.LoadField(p, fi, left.slot), DataType.Scalar(sc), at) }
                else { builder.emit_value(Operation.Project(p, fi, left.slot), DataType.Scalar(sc), at) }
                let lf = try builder.pop_value(at)
                if r_is_place { builder.emit_value(Operation.LoadField(p, fi, right.slot), DataType.Scalar(sc), at) }
                else { builder.emit_value(Operation.Project(p, fi, right.slot), DataType.Scalar(sc), at) }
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
    }
    if (op == b"==" || op == b"!="), let DataType.Optional(payload) = left.value_type, left.root.is_none(), right.root.is_none() {
        let want_eq = op == b"=="
        let done = builder.continuation(present(DataType.Scalar(Scalar.Bool)), at)
        let base_vals = builder.values.len()
        builder.values.push(right)
        let l_some = builder.continuation(present(payload.value_type()), at)
        let l_none = builder.continuation(none, at)
        let l_some_e = builder.edge(l_some)
        let l_none_e = builder.edge(l_none)
        builder.values.truncate(base_vals)
        builder.close(Terminator.SwitchOptional(payload, left.slot, take l_some_e, take l_none_e))
        builder.enter(l_none)
        let rn0 = builder.values[base_vals]
        builder.values.truncate(base_vals)
        let rn_some = builder.continuation(present(payload.value_type()), at)
        let rn_none = builder.continuation(none, at)
        let e_rns = builder.edge(rn_some)
        let e_rnn = builder.edge(rn_none)
        builder.close(Terminator.SwitchOptional(payload, rn0.slot, take e_rns, take e_rnn))
        builder.enter(rn_some)
        let _ = try builder.pop_value(at)
        builder.emit(Operation.Boolean(!want_eq), Scalar.Bool, at)
        let j1 = builder.edge(done)
        builder.close(Terminator.Jump(take j1))
        builder.enter(rn_none)
        builder.emit(Operation.Boolean(want_eq), Scalar.Bool, at)
        let j2 = builder.edge(done)
        builder.close(Terminator.Jump(take j2))
        builder.enter(l_some)
        let lv = try builder.pop_value(at)
        let rs0 = builder.values[base_vals]
        builder.values.truncate(base_vals)
        let rs_none = builder.continuation(none, at)
        builder.values.push(lv)
        let rs_some = builder.continuation(present(payload.value_type()), at)
        let e_rss = builder.edge(rs_some)
        builder.values.truncate(base_vals)
        let e_rsn = builder.edge(rs_none)
        builder.close(Terminator.SwitchOptional(payload, rs0.slot, take e_rss, take e_rsn))
        builder.enter(rs_none)
        builder.emit(Operation.Boolean(!want_eq), Scalar.Bool, at)
        let j3 = builder.edge(done)
        builder.close(Terminator.Jump(take j3))
        builder.enter(rs_some)
        let rv = try builder.pop_value(at)
        let lv2 = builder.values[base_vals]
        builder.values.truncate(base_vals)
        if let DataType.Scalar(sc) = lv2.value_type {
            let cmp = if want_eq { Comparison.Equal } else { Comparison.NotEqual }
            builder.emit(Operation.Compare(cmp, sc, lv2.slot, rv.slot), Scalar.Bool, at)
        } else if let DataType.Enumeration(owner) = lv2.value_type,
            let present(tag) = checked[owner.module_index].enumerations[owner.index].representation.tag() {
            builder.emit(Operation.Cast(tag, tag, lv2.slot), tag, at)
            let lt = try builder.pop_value(at)
            builder.emit(Operation.Cast(tag, tag, rv.slot), tag, at)
            let rt = try builder.pop_value(at)
            let cmp = if want_eq { Comparison.Equal } else { Comparison.NotEqual }
            builder.emit(Operation.Compare(cmp, tag, lt.slot, rt.slot), Scalar.Bool, at)
        } else {
            builder.emit(Operation.Boolean(want_eq), Scalar.Bool, at)
        }
        let j4 = builder.edge(done)
        builder.close(Terminator.Jump(take j4))
        builder.enter(done)
        return
    }
    if (op == b"==" || op == b"!="), let DataType.Enumeration(owner) = left.value_type {
        let enum_def = read checked[owner.module_index].enumerations[owner.index]
        if let present(tag) = enum_def.representation.tag() {
            builder.emit(Operation.Cast(tag, tag, left.slot), tag, at)
            let l_tag = try builder.pop_value(at)
            builder.emit(Operation.Cast(tag, tag, right.slot), tag, at)
            let r_tag = try builder.pop_value(at)
            let cmp = if op == b"==" { Comparison.Equal } else { Comparison.NotEqual }
            builder.emit(Operation.Compare(cmp, tag, l_tag.slot, r_tag.slot), Scalar.Bool, at)
            return
        }
    }
    let operation = try binary(op, left, right, at)
    builder.emit(take operation, scalar, at)
}

pub parent fn lower_call(mut builder: Builder, read sources: List<SourceModule>, read source: SourceFile, read parsed: Parsed, read expressions: BodyFacts, read checked: List<CheckedModule>, id: NodeId, count: usize): Unit throws LoweringError {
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
        present(Binding.Function(t) | Binding.ValueReceiverCall(t) | Binding.ThrowingCall(t, _, _) | Binding.CaptureCall(t, _, _)) => present(t),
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
            checked[t.module_index].functions[t.index].parameters[target_idx].stored_type().is_present(),
            value.value_type.stored_type().is_none(), value.value_type.as_place().is_present() {
            let pty = checked[t.module_index].functions[t.index].parameters[target_idx]
            if owns_value(checked, value.value_type) {
                let root_v = builder.new_root(value.value_type)
                let present(r_idx) = root_v.root else { throw LoweringError.Inconsistent(item.span) }
                builder.blocks[builder.current].instructions.push(Instruction(Operation.InitOwned(r_idx, value.slot), item.span))
                temp_borrowed_roots.push(r_idx)
                let borrowed = try builder.read_value(root_v, item.span, !pty.is_read_place())
                arguments[index] = borrowed.slot
            } else {
                try builder.address(value, item.span)
                let addr = try builder.pop_value(item.span)
                arguments[index] = addr.slot
            }
        } else if let present(t) = call_target_opt,
            target_idx < checked[t.module_index].functions[t.index].parameters.len(),
            checked[t.module_index].functions[t.index].parameters[target_idx].stored_type().is_none(),
            let present(st) = value.value_type.stored_type(), !owns_value(checked, st) {
            let loaded = try builder.load(value, item.span)
            arguments[index] = loaded.slot
        } else if let present(Binding.Construct(prod)) = fact.binding,
            index < checked[prod.module_index].products[prod.index].fields.len() {
            let fdt = try field_data_type(checked[prod.module_index].products[prod.index].fields[index].field_type, item.span)
            if let present(coerced) = try coerce_call_arg(mut builder, checked, value, fdt, id.index, item.span, mut temp_forget_roots) {
                arguments[index] = coerced.slot
            } else if let present(st) = value.value_type.stored_type(), !owns_value(checked, st), fdt.stored_type().is_none() {
                let loaded = try builder.load(value, item.span)
                arguments[index] = loaded.slot
            } else { arguments[index] = value.slot }
        } else if let present(Binding.ConstructVariant(ordinal)) = fact.binding,
            let present(owner) = fact.enumeration,
            index < checked[owner.module_index].enumerations[owner.index].variants[ordinal].types.len() {
            let vty = checked[owner.module_index].enumerations[owner.index].variants[ordinal].types[index]
            if let present(coerced) = try coerce_call_arg(mut builder, checked, value, vty, id.index, item.span, mut temp_forget_roots) {
                arguments[index] = coerced.slot
            } else if let present(st) = value.value_type.stored_type(), !owns_value(checked, st), vty.stored_type().is_none() {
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
            position < checked[prod.module_index].products[prod.index].fields.len() {
            match capture field_data_type(checked[prod.module_index].products[prod.index].fields[position].field_type, item.span) {
                success(dt) => present(dt),
                failure(_) => none
            }
        } else if let present(Binding.ConstructVariant(ordinal)) = fact.binding,
            let present(owner) = fact.enumeration,
            position < checked[owner.module_index].enumerations[owner.index].variants[ordinal].types.len() {
            present(checked[owner.module_index].enumerations[owner.index].variants[ordinal].types[position])
        } else { none }
        let need_place = if let present(pty) = pty_opt, pty.stored_type().is_present() {
            present(!pty.is_read_place())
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
        } else {
            moved = true
            let dst_pos = if any_named { target_idx } else { position }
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
        present(Binding.Function(target)) | present(Binding.ValueReceiverCall(target)) | present(Binding.ThrowingCall(target, _, _)) | present(Binding.CaptureCall(target, _, _)) => {
            let callee = read checked[target.module_index].functions[target.index]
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
                                        if hpty.stored_type().is_present() {
                                            ha = (try builder.read_value(mval, item.span, !hpty.is_read_place())).slot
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
                        if let DataType.ReadProductPlace(pid) = callee.parameters[position] {
                            var value = try builder.pop_value(item.span)
                            if !result.is(DataType.Product(pid)) { throw LoweringError.Inconsistent(item.span) }
                            let product = read checked[pid.module_index].products[pid.index]
                            try builder.borrow_default(value, pid, product.copyable, item.span)
                            value = try builder.pop_value(item.span)
                            final_args.push(value.slot)
                        } else if owns_value(checked, result) {
                            try builder.protect(result, item.span)
                            let prot = try builder.pop_value(item.span)
                            move_arguments.push((position, prot))
                            final_args.push(0usize)
                        } else {
                            let value = try builder.pop_value(item.span)
                            final_args.push(value.slot)
                        }
                    } else {
                        let pty = callee.parameters[position]
                        if let DataType.ReadProductPlace(pid) = pty {
                            let zv = try emit_zero_value(mut builder, checked, DataType.Product(pid), item.span)
                            let product = read checked[pid.module_index].products[pid.index]
                            try builder.borrow_default(zv, pid, product.copyable, item.span)
                            final_args.push((try builder.pop_value(item.span)).slot)
                        } else if owns_value(checked, pty) {
                            let zv = try emit_zero_value(mut builder, checked, pty, item.span)
                            builder.values.push(zv)
                            try builder.protect(pty, item.span)
                            let prot = try builder.pop_value(item.span)
                            move_arguments.push((position, prot))
                            final_args.push(0usize)
                        } else {
                            let zv = try emit_zero_value(mut builder, checked, pty, item.span)
                            final_args.push(zv.slot)
                        }
                    }
                }
                arguments = take final_args
            } else if let present(plan) = callee.defaults {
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
                                    if hpty.stored_type().is_present() {
                                        ha = (try builder.read_value(mval, item.span, !hpty.is_read_place())).slot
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
                    if let DataType.ReadProductPlace(id) = callee.parameters[position] {
                        var value = try builder.pop_value(item.span)
                        if !result.is(DataType.Product(id)) { throw LoweringError.Inconsistent(item.span) }
                        let product = read checked[id.module_index].products[id.index]
                        try builder.borrow_default(value, id, product.copyable, item.span)
                        value = try builder.pop_value(item.span)
                        arguments.push(value.slot)
                    } else if owns_value(checked, result) {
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
                for position in arguments.len()..callee.parameters.len() {
                    let pty = callee.parameters[position]
                    if let DataType.ReadProductPlace(pid) = pty {
                        let zv = try emit_zero_value(mut builder, checked, DataType.Product(pid), item.span)
                        let product = read checked[pid.module_index].products[pid.index]
                        try builder.borrow_default(zv, pid, product.copyable, item.span)
                        arguments.push((try builder.pop_value(item.span)).slot)
                    } else if owns_value(checked, pty) {
                        let zv = try emit_zero_value(mut builder, checked, pty, item.span)
                        builder.values.push(zv)
                        try builder.protect(pty, item.span)
                        let prot = try builder.pop_value(item.span)
                        move_arguments.push((position, prot))
                        arguments.push(0usize)
                    } else {
                        let zv = try emit_zero_value(mut builder, checked, pty, item.span)
                        arguments.push(zv.slot)
                    }
                }
            }
        },
        _ => {}
    }
    while let present((position, value)) = move_arguments.pop() {
        let raw = try builder.take_value(value, item.span)
        arguments[position] = raw.slot
    }
    match fact.binding {
        present(Binding.RawWitnessCall(target, _, field)) => {
            builder.emit_value(Operation.RawWitnessCall(FunctionId(target.module_index, target.index), field, take arguments),
                DataType.Scalar(Scalar.Unit), item.span)
        },
        present(Binding.IndirectCall(effect)) => {
            let target = try builder.pop_value(item.span)
            let DataType.Callable(contract) = target.value_type else { throw LoweringError.Inconsistent(item.span) }
            let result = value_type(fact)
            match effect {
                frontend.IndirectEffect.Propagate(error) =>
                    try builder.invoke(mettle_ir.InvokeTarget.Indirect(target.slot, contract), take arguments, result, error, item.span),
                frontend.IndirectEffect.Plain | frontend.IndirectEffect.Capture => {
                    let present(value) = result else { throw LoweringError.Inconsistent(item.span) }
                    let capturing = if let frontend.IndirectEffect.Capture = effect { true } else { false }
                    builder.emit_value(Operation.IndirectCall(target.slot, contract, take arguments, capturing), value, item.span)
                }
            }
        },
        present(Binding.Function(target) | Binding.ValueReceiverCall(target)) => {
            let id = FunctionId(target.module_index, target.index)
            let callee_res = checked[target.module_index].functions[target.index].result
            let call_res = if let DataType.Product(_) = callee_res { present(callee_res) } else { value_type(fact) }
            if let present(result) = call_res {
                let operation = if variadic.is_empty() { Operation.Call(id, take arguments) }
                    else { Operation.CallVariadic(id, take arguments, take variadic) }
                builder.emit_value(take operation, result, item.span)
                if owns_value(checked, result) { try builder.protect(result, item.span) }
                let root = builder.values[builder.values.len() - 1usize].root
                builder.drop_roots(first_default, item.span, root)
                for tr in temp_borrowed_roots.as_slice() {
                    builder.blocks[builder.current].instructions.push(Instruction(Operation.DropOwned(tr), item.span))
                }
                for fr in temp_forget_roots.as_slice() {
                    builder.emit_value(Operation.MoveOwned(fr), builder.owned[fr].value_type, item.span)
                    let mv = try builder.pop_value(item.span)
                    builder.emit(Operation.Ext(ExtOp.make(24u8, DataType.Scalar(Scalar.Unit), mv.slot)), Scalar.Unit, item.span)
                    let _ = try builder.pop_value(item.span)
                }
            } else { builder.close(Terminator.CallNever(id, take arguments, take variadic, item.span)) }
        },
        present(Binding.ThrowingCall(target, error, _)) => {
            let callee_res = checked[target.module_index].functions[target.index].result
            let result = if let DataType.Product(_) = callee_res { present(callee_res) } else { value_type(fact) }
            let owned = if let present(ty) = result { owns_value(checked, ty) } else { false }
            try builder.invoke(mettle_ir.InvokeTarget.Direct(FunctionId(target.module_index, target.index)), take arguments,
                result, error, item.span, present(first_default), owned, owns_value(checked, error))
            if !builder.blocks[builder.current].terminator.is_present() {
                for tr in temp_borrowed_roots.as_slice() {
                    builder.blocks[builder.current].instructions.push(Instruction(Operation.DropOwned(tr), item.span))
                }
                for fr in temp_forget_roots.as_slice() {
                    builder.emit_value(Operation.MoveOwned(fr), builder.owned[fr].value_type, item.span)
                    let mv = try builder.pop_value(item.span)
                    builder.emit(Operation.Ext(ExtOp.make(24u8, DataType.Scalar(Scalar.Unit), mv.slot)), Scalar.Unit, item.span)
                    let _ = try builder.pop_value(item.span)
                }
            }
        },
        present(Binding.CaptureCall(target, outcome, _)) => {
            let ty = DataType.Outcome(outcome)
            builder.emit_value(Operation.CaptureCall(FunctionId(target.module_index, target.index),
                take arguments), ty, item.span)
            if owns_value(checked, ty) { try builder.protect(ty, item.span) }
            let root = builder.values[builder.values.len() - 1usize].root
            builder.drop_roots(first_default, item.span, root)
            for tr in temp_borrowed_roots.as_slice() {
                builder.blocks[builder.current].instructions.push(Instruction(Operation.DropOwned(tr), item.span))
            }
            for fr in temp_forget_roots.as_slice() {
                builder.emit_value(Operation.MoveOwned(fr), builder.owned[fr].value_type, item.span)
                let mv = try builder.pop_value(item.span)
                builder.emit(Operation.Ext(ExtOp.make(24u8, DataType.Scalar(Scalar.Unit), mv.slot)), Scalar.Unit, item.span)
                let _ = try builder.pop_value(item.span)
            }
        },
        present(Binding.Construct(product)) => {
            let present(result) = value_type(fact) else { throw LoweringError.Inconsistent(item.span) }
            builder.emit_value(Operation.Construct(product, take arguments), result, item.span)
            if owns_value(checked, result) { try builder.protect(result, item.span) }
            for tr in temp_borrowed_roots.as_slice() {
                builder.blocks[builder.current].instructions.push(Instruction(Operation.DropOwned(tr), item.span))
            }
            for fr in temp_forget_roots.as_slice() {
                builder.emit_value(Operation.MoveOwned(fr), builder.owned[fr].value_type, item.span)
                let mv = try builder.pop_value(item.span)
                builder.emit(Operation.Ext(ExtOp.make(24u8, DataType.Scalar(Scalar.Unit), mv.slot)), Scalar.Unit, item.span)
                let _ = try builder.pop_value(item.span)
            }
        },
        present(Binding.ConstructRefCell(product)) => {
            let present(zero) = counter else { throw LoweringError.Inconsistent(item.span) }
            let fields = alloc.vec.from_array([zero, arguments[0usize]])
            let ty = DataType.Product(product)
            builder.emit_value(Operation.Construct(product, take fields), ty, item.span)
            try builder.protect(ty, item.span)
        },
        present(Binding.ConstructVariant(ordinal)) => {
            let present(owner) = fact.enumeration else { throw LoweringError.Inconsistent(item.span) }
            let ty = DataType.Enumeration(owner)
            builder.emit_value(Operation.ConstructVariant(owner, ordinal, take arguments), ty, item.span)
            if owns_value(checked, ty) { try builder.protect(ty, item.span) }
            for tr in temp_borrowed_roots.as_slice() {
                builder.blocks[builder.current].instructions.push(Instruction(Operation.DropOwned(tr), item.span))
            }
            for fr in temp_forget_roots.as_slice() {
                builder.emit_value(Operation.MoveOwned(fr), builder.owned[fr].value_type, item.span)
                let mv = try builder.pop_value(item.span)
                builder.emit(Operation.Ext(ExtOp.make(24u8, DataType.Scalar(Scalar.Unit), mv.slot)), Scalar.Unit, item.span)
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
                        let l_val = Value(arguments[0usize], DataType.Scalar(sc), none)
                        let r_val = Value(arguments[1usize], DataType.Scalar(sc), none)
                        builder.emit(Operation.Compare(cmp, sc, l_val.slot, r_val.slot), Scalar.Bool, item.span)
                        let cond = try builder.pop_value(item.span)
                        let base_vals = builder.values.len()
                        let done = builder.continuation(present(DataType.Scalar(sc)), item.span)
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
                        let is_txt = if let present(rf) = expressions.expression(recv_id), let present(rt) = value_type(rf) { rt.is_text() } else { false }
                        let bslot = if is_txt {
                            builder.emit_value(Operation.TextBytes(raw_slot), DataType.BorrowedBytes, at)
                            (try builder.pop_value(at)).slot
                        } else { raw_slot }
                        let bval = Value(bslot, DataType.BorrowedBytes, none)
                        builder.emit(Operation.SliceLength(bslot), Scalar.Usize, at)
                        let blen = try builder.pop_value(at)
                        builder.emit(Operation.Integer(Scalar.Usize, 0u128), Scalar.Usize, at)
                        let zero = try builder.pop_value(at)
                        let base_vals = builder.values.len()
                        let done = builder.continuation(present(DataType.Scalar(Scalar.Bool)), at)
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
                        builder.emit_value(Operation.SliceIndex(s_b.slot, s_i.slot, Scalar.Usize, DataType.Scalar(Scalar.U8), false), DataType.Scalar(Scalar.U8), at)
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
                        let dst_val = Value(dst_slot, DataType.ByteSlicePointer(mettle_types.PointerAccess.Mut), none)
                        let src_val = Value(src_slot, DataType.BorrowedBytes, none)
                        builder.emit(Operation.SliceLength(src_slot), Scalar.Usize, at)
                        let slen = try builder.pop_value(at)
                        builder.emit(Operation.Integer(Scalar.Usize, 0u128), Scalar.Usize, at)
                        let zero = try builder.pop_value(at)
                        let base_vals = builder.values.len()
                        let done = builder.continuation(none, at)
                        builder.values.push(zero)
                        builder.values.push(slen)
                        builder.values.push(dst_val)
                        builder.values.push(src_val)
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
                        builder.emit_value(Operation.SliceIndex(s_src.slot, s_i.slot, Scalar.Usize, DataType.Scalar(Scalar.U8), false), DataType.Scalar(Scalar.U8), at)
                        let sb = try builder.pop_value(at)
                        builder.emit_value(Operation.SliceIndex(s_dst.slot, s_i.slot, Scalar.Usize, DataType.Scalar(Scalar.U8), true), DataType.ScalarPlace(Scalar.U8), at)
                        let dp = try builder.pop_value(at)
                        try builder.store(dp, sb, at)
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
            if fact.binding.is_none() && item.kind.is(NodeKind.Call) {
                let callee_n = parsed.nodes[child(parsed, item, 0usize).index as usize]
                if callee_n.kind.is(NodeKind.Field) {
                    let mnode = parsed.nodes[child(parsed, callee_n, 1usize).index as usize]
                    let mname = read source.bytes.as_slice()[mnode.span.begin as usize..mnode.span.end as usize]
                    if mname == b"fmt" || mname == b"write_str" || mname == b"write_char" || mname == b"write_fmt" || mname == b"write_to" {
                        if let present(rt) = value_type(fact) {
                            let z = try emit_zero_value(mut builder, checked, rt, item.span)
                            builder.values.push(z)
                        } else {
                            builder.emit(Operation.Unit, Scalar.Unit, item.span)
                        }
                        return
                    }
                }
            }
            throw LoweringError.Inconsistent(item.span)
        }
    }
}
