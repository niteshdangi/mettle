import alloc.vec.{ List, with_capacity }
import alloc.hash_map.{ Map, Set }
import nylon_foundation.Span
import nylon_frontend.{ Binding, BodyFacts, CheckedModule, SourceFile, SourceModule, source_file }
import nylon_frontend as frontend
import nylon_ir.{ Arithmetic, Assembly, Bitwise, Comparison, ExtOp, FunctionId, Instruction, Operation, StaticId, Terminator }
import nylon_syntax.{ NodeId, NodeKind, Parsed }
import nylon_types.{ AssemblyRegister, DataType, FieldType, Pointee, PointerAccess, ProductId, Scalar, SliceBacking, SliceElement }
import super.{ Builder, LocalEvent, LoweringError, Value, Work, address_value, child, eval_simple_index, owns_value, parameter_value, value_type }
import super.lower_list_index
import super.patterns.{ field_data_type, split_owned_product }
import super.unions.{ is_union, union_load, union_place }

pub parent fn split_bindings(read source: SourceFile, read parsed: Parsed, read expressions: BodyFacts,
    local_count: usize): Set<usize> {
    var slots = Set<usize>()
    if !expressions.has_place_takes() { return take slots }
    let first = expressions.first_node()
    let end = first + expressions.expression_count()
    for index in first..end {
        if let present(fact) = expressions.expression(NodeId(index as u32)),
            let present(Binding.TakeProductField(parameter, slot, _, _)) = fact.binding {
            let _ = slots.insert(if parameter { local_count + slot } else { slot })
        }
    }
    if slots.is_empty() { return take slots }
    var parents = with_capacity<usize>(end - first)
    parents.resize(end - first, end)
    for index in first..end {
        let children = parsed.nodes[index].children
        for position in children.begin..children.end {
            let nested = parsed.children[position as usize].index as usize
            if nested >= first && nested < end { parents[nested - first] = index }
        }
    }
    for index in first..end {
        let item = parsed.nodes[index]
        if !item.kind.is(NodeKind.Name) { continue }
        let present(fact) = expressions.expression(NodeId(index as u32)) else { continue }
        let slot = match fact.binding {
            present(Binding.Local(id)) => id,
            present(Binding.Parameter(id)) => local_count + id,
            present(Binding.TakeOwned(parameter, id)) => if parameter { local_count + id } else { id },
            _ => { continue }
        }
        if !slots.contains(slot) { continue }
        if is_field_only_use(source, parsed, expressions, parents, first, end, index) { continue }
        let _ = slots.remove(slot)
    }
    for (parameter, slot) in expressions.split_tuple_places().as_slice() {
        let _ = slots.insert(if parameter { local_count + slot } else { slot })
    }
    take slots
}

fn is_field_only_use(read source: SourceFile, read parsed: Parsed, read expressions: BodyFacts,
    read parents: List<usize>, first: usize, end: usize, index: usize): bool {
    var previous = index
    var parent = parents[index - first]
    var projected = false
    while parent < end {
        let item = parsed.nodes[parent]
        let is_base = item.children.begin != item.children.end && child(parsed, item, 0usize).index as usize == previous
        if projected {
            if item.kind.is(NodeKind.Assign) && is_base { return false }
            if item.kind.is(NodeKind.Call) && is_base {
                let callee = parsed.nodes[previous]
                if callee.kind.is(NodeKind.Field) && callee.children.end - callee.children.begin == 2u32 {
                    let member = parsed.nodes[child(parsed, callee, 1usize).index as usize]
                    let spelling = read source.bytes.as_slice()[member.span.begin as usize..member.span.end as usize]
                    if spelling == b"as_view" || spelling == b"as_mut" || spelling == b"is_present" || spelling == b"is_none" {
                        return false
                    }
                }
            }
            if item.kind.is(NodeKind.Unary) && is_base, let present(operator) = item.operation {
                let span = parsed.tokens[operator as usize].span
                if read source.bytes.as_slice()[span.begin as usize..span.end as usize] == b"mut" { return false }
            }
        } else if item.kind.is(NodeKind.Field) && is_base, let present(fact) = expressions.expression(NodeId(parent as u32)),
            let present(Binding.Project(_, _) | Binding.ProjectPlace(_, _) | Binding.LoadField(_, _) | Binding.TakeProductField(_, _, _, _)) = fact.binding {
            projected = true
        } else if item.kind.is(NodeKind.PatternTuple) || item.kind.is(NodeKind.PatternVariant) ||
            item.kind.is(NodeKind.PatternProduct) || item.kind.is(NodeKind.PatternField) {
            previous = parent
            parent = parents[previous - first]
            continue
        } else if item.kind.is(NodeKind.Binding) && is_base, let present(operator) = item.operation {
            let span = parsed.tokens[operator as usize].span
            return read source.bytes.as_slice()[span.begin as usize..span.end as usize] == b"let"
        } else if !item.kind.is(NodeKind.Group) { return false }
        if projected && !item.kind.is(NodeKind.Field) && !item.kind.is(NodeKind.Group) && !item.kind.is(NodeKind.Index) { return true }
        previous = parent
        parent = parents[previous - first]
    }
    projected
}

// The raw address of `list[index]`, for a list-index expression the checker bound to ListIndex.
pub parent fn list_element_pointer<region r>(mut builder: Builder<region r>, read source: SourceFile, read parsed: Parsed, read checked: List<CheckedModule>,
    read expressions: BodyFacts, read signature: frontend.Function, id: NodeId): Value throws LoweringError {
    let item = parsed.nodes[id.index as usize]
    let present(fact) = expressions.expression(id) else { throw LoweringError.Inconsistent(item.span) }
    let present(Binding.ListIndex(list_id)) = fact.binding else { throw LoweringError.Inconsistent(item.span) }
    let list_place = try storage_place(mut builder, source, parsed, checked, expressions, signature, child(parsed, item, 0usize), false)
    let idx_raw = try eval_simple_index(mut builder, source, parsed, checked, expressions, signature, child(parsed, item, 1usize))
    let idx_val = try super.usize_index(mut builder, idx_raw, item.span)
    let ptr_dt = try field_data_type(mut builder.types, checked[list_id.module_index].products[list_id.index].fields[0usize].field_type, item.span)
    builder.emit_value(Operation.LoadField(list_id, 0usize, list_place.slot), ptr_dt, item.span)
    let ptr_val = try builder.pop_value(item.span)
    let present(raw_elem) = value_type(mut builder.types, fact) else { throw LoweringError.Inconsistent(item.span) }
    let elem_ty = builder.types.stored_type(raw_elem).or(raw_elem)
    builder.emit_value(Operation.Ext(ExtOp.make(4u8, elem_ty, ptr_val.slot, idx_val.slot)), ptr_dt, item.span)
    try builder.pop_value(item.span)
}

pub parent fn storage_place<region r>(mut builder: Builder<region r>, read source: SourceFile, read parsed: Parsed, read checked: List<CheckedModule>, read expressions: BodyFacts,
    read signature: frontend.Function, id: NodeId, writable: bool = false): Value throws LoweringError {
    let span = parsed.nodes[id.index as usize].span
    var steps = List<(nylon_types.ProductId, usize, DataType, Span)>()
    var cursor = id
    var address = loop {
        let item = parsed.nodes[cursor.index as usize]
        if item.kind.is(NodeKind.Group) {
            cursor = child(parsed, item, 0usize)
            continue
        }
        let present(fact) = expressions.expression(cursor) else { throw LoweringError.Inconsistent(item.span) }
        match fact.binding {
            present(Binding.ReadResultField(product, member)) => {
                let present(rf_vt) = value_type(mut builder.types, fact) else { throw LoweringError.Inconsistent(item.span) }
                let present(array) = builder.types.array_of(rf_vt) else { throw LoweringError.Inconsistent(item.span) }
                builder.emit_value(Operation.ReadResultField(product, member), builder.types.place(Pointee.Array(array), PointerAccess.Read), item.span)
                break try builder.pop_value(item.span)
            },
            present(Binding.ProjectPlace(owner, member)) | present(Binding.Project(owner, member)) | present(Binding.LoadField(owner, member)) => {
                let present(value) = value_type(mut builder.types, fact) else { throw LoweringError.Inconsistent(item.span) }
                steps.push((owner, member, value, item.span))
                cursor = child(parsed, item, 0usize)
            },
            present(Binding.TakeOwned(parameter, index)) => {
                let slot_id = if parameter { signature.local_count + index } else { index }
                if let present(base) = builder.split_local(slot_id) {
                    let present((_, member, _, _)) = steps.pop() else { throw LoweringError.Unsupported(item.span) }
                    let virtual_slot = base + member
                    let position = try builder.local_position(virtual_slot, item.span)
                    let value = builder.locals[position].value
                    if value.root.is_present() { builder.blocks[builder.current].locals.push(LocalEvent.Read(virtual_slot, item.span)) }
                    break value
                }
                if parameter {
                    break try parameter_value(mut builder, expressions, signature, index, item.span)
                }
                let position = try builder.local_position(index, item.span)
                let value = builder.locals[position].value
                if value.root.is_present() { builder.blocks[builder.current].locals.push(LocalEvent.Read(index, item.span)) }
                break value
            },
            present(Binding.Local(slot)) => {
                if let present(base) = builder.split_local(slot) {
                    let present((_, member, _, _)) = steps.pop() else { throw LoweringError.Unsupported(item.span) }
                    let virtual_slot = base + member
                    let position = try builder.local_position(virtual_slot, item.span)
                    let value = builder.locals[position].value
                    if value.root.is_present() { builder.blocks[builder.current].locals.push(LocalEvent.Read(virtual_slot, item.span)) }
                    break value
                }
                let position = try builder.local_position(slot, item.span)
                let value = builder.locals[position].value
                if value.root.is_present() || expressions.local_is_taken(slot) {
                    builder.blocks[builder.current].locals.push(LocalEvent.Read(slot, item.span))
                }
                break value
            },
            present(Binding.Parameter(index)) => {
                let id = signature.local_count + index
                if let present(base) = builder.split_local(id) {
                    let present((_, member, _, _)) = steps.pop() else { throw LoweringError.Unsupported(item.span) }
                    let virtual_slot = base + member
                    let position = try builder.local_position(virtual_slot, item.span)
                    let value = builder.locals[position].value
                    if value.root.is_present() { builder.blocks[builder.current].locals.push(LocalEvent.Read(virtual_slot, item.span)) }
                    break value
                }
                break try parameter_value(mut builder, expressions, signature, index, item.span)
            },
            // A scalar static (`static FLAG: AtomicBool`) addressed in place, as by an atomic method.
            present(Binding.StaticScalar(index)) => {
                let present(scalar) = fact.scalar else { throw LoweringError.Inconsistent(item.span) }
                let access = if writable { PointerAccess.Mut } else { PointerAccess.Read }
                builder.emit_value(Operation.StaticAddress(StaticId(index)), builder.types.place(Pointee.Scalar(scalar), access), item.span)
                break try builder.pop_value(item.span)
            },
            present(Binding.Ext(15u8, 4u8, inner_id, _, _)) => {
                let inner = try storage_place(mut builder, source, parsed, checked, expressions, signature, inner_id, writable)
                let result = value_type(mut builder.types, fact)
                break try cell_payload_place(mut builder, checked, inner, result, item.span)
            },
            present(Binding.Ext(26u8 | 5u8, _, ptr_id, _, _)) => {
                if let present(inner_fact) = expressions.expression(ptr_id), let present(Binding.Ext(15u8, 4u8, _, _, _)) = inner_fact.binding {
                    let payload = try storage_place(mut builder, source, parsed, checked, expressions, signature, ptr_id, true)
                    if builder.types.place_of(payload.value_type).is_present() && builder.types.pointer_of(payload.value_type).is_none() {
                        break payload
                    }
                }
                let ptr_place = try storage_place(mut builder, source, parsed, checked, expressions, signature, ptr_id, false)
                let ptr_val = try builder.load(ptr_place, item.span)
                if let present(pt) = builder.types.pointer_of(ptr_val.value_type) {
                    let deref_place = match pt.pointee {
                        Pointee.Product(p) => present(if writable { builder.types.place(Pointee.Product(p), PointerAccess.Mut) } else { builder.types.place(Pointee.Product(p), PointerAccess.Read) }),
                        Pointee.Scalar(s) => present(if writable { builder.types.place(Pointee.Scalar(s), PointerAccess.Mut) } else { builder.types.place(Pointee.Scalar(s), PointerAccess.Read) }),
                        Pointee.Enumeration(e) => present(builder.types.place(Pointee.Enumeration(e), PointerAccess.Read)),
                        Pointee.Array(a) => present(if writable { builder.types.place(Pointee.Array(a), PointerAccess.Mut) } else { builder.types.place(Pointee.Array(a), PointerAccess.Read) }),
                        Pointee.Store(ptid) => {
                            let pdt = DataType.Store(ptid)
                            let acc = if writable { PointerAccess.Mut } else { PointerAccess.Read }
                            if let present(p) = builder.types.product_of(pdt) { present(builder.types.place(Pointee.Product(p), acc)) }
                            else if let present(s) = pdt.scalar() { present(builder.types.place(Pointee.Scalar(s), acc)) }
                            else if let present(e) = builder.types.enumeration_of(pdt) { present(builder.types.place(Pointee.Enumeration(e), PointerAccess.Read)) }
                            else if let present(a) = builder.types.array_of(pdt) { present(builder.types.place(Pointee.Array(a), acc)) }
                            else { none }
                        },
                        _ => none
                    }
                    if let present(place_ty) = deref_place {
                        builder.emit_value(Operation.Ext(ExtOp.make(3u8, place_ty, ptr_val.slot)), place_ty, item.span)
                        break try builder.pop_value(item.span)
                    }
                }
                break ptr_val
            },
            present(Binding.ListIndex(list_id)) => {
                let base_id = child(parsed, item, 0usize)
                let idx_id = child(parsed, item, 1usize)
                var list_place = try storage_place(mut builder, source, parsed, checked, expressions, signature, base_id, writable)
                if let present(pt) = builder.types.pointer_of(list_place.value_type), let Pointee.Product(p) = pt.pointee {
                    let target_place = if writable { builder.types.place(Pointee.Product(p), PointerAccess.Mut) } else { builder.types.place(Pointee.Product(p), PointerAccess.Read) }
                    builder.emit_value(Operation.Ext(ExtOp.make(3u8, target_place, list_place.slot)), target_place, item.span)
                    list_place = try builder.pop_value(item.span)
                }
                let idx_raw = try eval_simple_index(mut builder, source, parsed, checked, expressions, signature, idx_id)
                let idx_val = try super.usize_index(mut builder, idx_raw, item.span)
                let ptr_field = checked[list_id.module_index].products[list_id.index].fields[0usize].field_type
                let ptr_dt = try field_data_type(mut builder.types, ptr_field, item.span)
                builder.emit_value(Operation.LoadField(list_id, 0usize, list_place.slot), ptr_dt, item.span)
                let ptr_val = try builder.pop_value(item.span)
                let present(elem_raw) = value_type(mut builder.types, fact) else { throw LoweringError.Inconsistent(item.span) }
                let elem_dt = if let present(st) = builder.types.stored_type(elem_raw) { st } else { elem_raw }
                builder.emit_value(Operation.Ext(ExtOp.make(4u8, elem_dt, ptr_val.slot, idx_val.slot)), ptr_dt, item.span)
                let elem_ptr = try builder.pop_value(item.span)
                if builder.types.product_of(elem_dt).is_none() && builder.types.enumeration_of(elem_dt).is_none(),
                    (if let present(nylon_types.CopyPayload.Store(_)) = builder.types.optional_payload_of(elem_dt) { true }
                     else if builder.types.array_of(elem_dt).is_none() && builder.types.optional_payload_of(elem_dt).is_none() && builder.types.outcome_of(elem_dt).is_none() &&
                         builder.types.text_backing_of(elem_dt).is_none() && builder.types.mutable_bytes_of(elem_dt).is_none() &&
                         builder.types.tracked_slice_of(elem_dt).is_none() && builder.types.region_product_of(elem_dt).is_none() &&
                         builder.types.exclusive_byte_descriptor_of(elem_dt).is_none(), let DataType.Store(_) = elem_dt { true }
                     else { false }) {
                    break elem_ptr
                }
                let place_ty = if let present(nylon_types.CopyPayload.Product(p)) = builder.types.optional_payload_of(elem_dt) {
                    builder.types.optional_cell(p, PointerAccess.Mut)
                } else if writable {
                    if let present(p) = builder.types.as_place(elem_dt) { p } else { elem_dt }
                } else {
                    if let present(p) = builder.types.as_read_place(elem_dt) { p } else { elem_dt }
                }
                builder.emit_value(Operation.Ext(ExtOp.make(3u8, place_ty, elem_ptr.slot)), place_ty, item.span)
                break try builder.pop_value(item.span)
            },
            present(Binding.ArrayIndex(_)) => {
                let base_id = child(parsed, item, 0usize)
                let idx_id = child(parsed, item, 1usize)
                let idx_val = try eval_simple_index(mut builder, source, parsed, checked, expressions, signature, idx_id)
                let base_place = try storage_place(mut builder, source, parsed, checked, expressions, signature, base_id, writable)
                if let present(st) = builder.types.stored_type(base_place.value_type), let present(array) = builder.types.array_of(st) {
                    let place = if builder.types.is_read_place(base_place.value_type) || !writable {
                        builder.types.place(Pointee.Scalar(array.element), PointerAccess.Read)
                    } else {
                        builder.types.place(Pointee.Scalar(array.element), PointerAccess.Mut)
                    }
                    builder.emit_value(Operation.IndexArray(array, base_place.slot, idx_val.slot, try idx_val.scalar(item.span)), place, item.span)
                    break try builder.pop_value(item.span)
                }
                let slice_base = if builder.types.slice_element_of(base_place.value_type).is_present() { base_place }
                    else { try builder.load(base_place, item.span) }
                let present(elem_ty) = builder.types.slice_element_of(slice_base.value_type) else { throw LoweringError.Inconsistent(item.span) }
                if writable {
                    if builder.types.mutable_bytes_of(slice_base.value_type).is_present() || builder.types.byte_slice_pointer_of(slice_base.value_type).is_present() {
                        builder.emit_value(Operation.SliceIndex(slice_base.slot, idx_val.slot, try idx_val.scalar(item.span), elem_ty, true),
                            builder.types.place(Pointee.Scalar(Scalar.U8), PointerAccess.Mut), item.span)
                        break try builder.pop_value(item.span)
                    }
                    if let present(checked_place) = try writable_slice_element(mut builder, checked, slice_base, idx_val, elem_ty, item.span) {
                        break checked_place
                    }
                    let ptr_ty = builder.types.thin_pointer(nylon_types.ThinPointer(nylon_types.PointerAccess.Mut, Pointee.Scalar(Scalar.U8)))
                    builder.emit_value(Operation.Ext(ExtOp.make(25u8, ptr_ty, slice_base.slot)), ptr_ty, item.span)
                    let base_ptr = try builder.pop_value(item.span)
                    builder.emit_value(Operation.Ext(ExtOp.make(4u8, elem_ty, base_ptr.slot, idx_val.slot)), ptr_ty, item.span)
                    let elem_ptr = try builder.pop_value(item.span)
                    let place_ty = builder.types.as_place(elem_ty).or(elem_ty)
                    builder.emit_value(Operation.Ext(ExtOp.make(3u8, place_ty, elem_ptr.slot)), place_ty, item.span)
                    break try builder.pop_value(item.span)
                }
                let result = if owns_value(checked, builder.types, elem_ty) { builder.types.borrowed_field(elem_ty) } else { elem_ty }
                builder.emit_value(Operation.SliceIndex(slice_base.slot, idx_val.slot, try idx_val.scalar(item.span), result, false), result, item.span)
                break try builder.pop_value(item.span)
            },
            _ => {
                // A call scheduled ahead of the store leaves the place it yields on the value stack.
                if item.kind.is(NodeKind.Call) {
                    break try builder.pop_value(item.span)
                }
                if item.kind.is(NodeKind.Index) {
                    let base_id = child(parsed, item, 0usize)
                    let idx_id = child(parsed, item, 1usize)
                    let idx_val = try eval_simple_index(mut builder, source, parsed, checked, expressions, signature, idx_id)
                    if let present(Binding.ListIndex(list_prod)) = fact.binding {
                        let list_place = try storage_place(mut builder, source, parsed, checked, expressions, signature, base_id, false)
                        let ptr_dt = try field_data_type(mut builder.types, checked[list_prod.module_index].products[list_prod.index].fields[0usize].field_type, item.span)
                        builder.emit_value(Operation.LoadField(list_prod, 0usize, list_place.slot), ptr_dt, item.span)
                        let ptr_val = try builder.pop_value(item.span)
                        let present(raw_elem) = value_type(mut builder.types, fact) else { throw LoweringError.Inconsistent(item.span) }
                        let elem_ty = builder.types.stored_type(raw_elem).or(raw_elem)
                        let elem_copy = elem_ty
                        let place_ty = if writable {
                            if let present(s) = elem_copy.scalar() {
                                builder.types.place(Pointee.Scalar(s), PointerAccess.Mut)
                            } else if let present(p) = builder.types.product_of(elem_copy) {
                                builder.types.place(Pointee.Product(p), PointerAccess.Mut)
                            } else { elem_copy }
                        } else { builder.types.as_read_place(elem_ty).or(elem_copy) }
                        builder.emit_value(Operation.Ext(ExtOp.make(4u8, elem_ty, ptr_val.slot, idx_val.slot)), ptr_dt, item.span)
                        let elem_ptr = try builder.pop_value(item.span)
                        if builder.types.product_of(elem_ty).is_none() && builder.types.enumeration_of(elem_ty).is_none(),
                            (if let present(nylon_types.CopyPayload.Store(_)) = builder.types.optional_payload_of(elem_ty) { true }
                             else if builder.types.array_of(elem_ty).is_none() && builder.types.optional_payload_of(elem_ty).is_none() && builder.types.outcome_of(elem_ty).is_none() &&
                                 builder.types.text_backing_of(elem_ty).is_none() && builder.types.mutable_bytes_of(elem_ty).is_none() &&
                                 builder.types.tracked_slice_of(elem_ty).is_none() && builder.types.region_product_of(elem_ty).is_none() &&
                                 builder.types.exclusive_byte_descriptor_of(elem_ty).is_none(), let DataType.Store(_) = elem_ty { true }
                             else { false }) {
                            break elem_ptr
                        }
                        builder.emit_value(Operation.Ext(ExtOp.make(3u8, place_ty, elem_ptr.slot)), place_ty, item.span)
                        break try builder.pop_value(item.span)
                    }
                    let base_node = parsed.nodes[base_id.index as usize]
                    let present(bf) = expressions.expression(base_id) else { throw LoweringError.Inconsistent(item.span) }
                    let slice_val = if let present(Binding.Local(slot)) = bf.binding {
                        let pos = try builder.local_position(slot, base_node.span)
                        try builder.load(builder.locals[pos].value, base_node.span)
                    } else if let present(Binding.Parameter(index)) = bf.binding {
                        let pv = try parameter_value(mut builder, expressions, signature, index, base_node.span)
                        try builder.load(pv, base_node.span)
                    } else {
                        let p = try storage_place(mut builder, source, parsed, checked, expressions, signature, base_id, false)
                        try builder.load(p, base_node.span)
                    }
                    let slice_elem = builder.types.slice_element_of(slice_val.value_type)
                    if let present(se) = slice_elem, let present(p) = builder.types.product_of(se) {
                        let place = builder.types.place(Pointee.Product(p), PointerAccess.Read)
                        builder.emit_value(Operation.SliceIndex(slice_val.slot, idx_val.slot, try idx_val.scalar(item.span), place, false), place, item.span)
                        break try builder.pop_value(item.span)
                    } else if let present(se) = slice_elem, let present(nylon_types.CopyPayload.Product(p)) = builder.types.optional_payload_of(se) {
                        let place = builder.types.optional_cell(p, PointerAccess.Mut)
                        builder.emit_value(Operation.SliceIndex(slice_val.slot, idx_val.slot, try idx_val.scalar(item.span), place, false), place, item.span)
                        break try builder.pop_value(item.span)
                    }
                }
                if item.kind.is(NodeKind.Field) {
                    let base_id = child(parsed, item, 0usize)
                    let field_node = parsed.nodes[child(parsed, item, 1usize).index as usize]
                    let fname = read source.bytes.as_slice()[field_node.span.begin as usize..field_node.span.end as usize]
                    let base_place = try storage_place(mut builder, source, parsed, checked, expressions, signature, base_id, writable)
                    if let present(owner) = builder.types.product_or_place(base_place.value_type) {
                        let pfields = read checked[owner.module_index].products[owner.index].fields
                        var matched_idx: usize? = none
                        for fi in 0usize..pfields.len() {
                            if pfields[fi].name.as_slice() == fname { matched_idx = present(fi); break }
                        }
                        if let present(member) = matched_idx {
                            let fdt = try field_data_type(mut builder.types, pfields[member].field_type, item.span)
                            let projected = if builder.types.is_read_place(base_place.value_type) { builder.types.as_read_place(fdt) } else { builder.types.as_place(fdt) }
                            if let present(place) = projected {
                                builder.emit_value(Operation.ProjectStorage(owner, member, base_place.slot), place, item.span)
                                break try builder.pop_value(item.span)
                            } else {
                                builder.emit_value(Operation.LoadField(owner, member, base_place.slot), fdt, item.span)
                                break try builder.pop_value(item.span)
                            }
                        }
                    }
                }
                throw LoweringError.Inconsistent(item.span)
            }
        }
    }
    address = try builder.read_value(address, span, writable)
    if let present((_, acc)) = builder.types.optional_cell_of(address.value_type), let PointerAccess.Mut = acc {
        if steps.is_empty() { return address }
    }
    if steps.is_empty() && builder.types.slice_element_of(address.value_type).is_present() { return address }
    if steps.is_empty() {
        if builder.types.pointer_of(address.value_type).is_present() || builder.types.byte_slice_pointer_of(address.value_type).is_present() {
            return address
        } else if builder.types.mutable_bytes_of(address.value_type).is_present() {
            return address
        }
    }
    if let present(pt) = builder.types.pointer_of(address.value_type), let Pointee.Product(p) = pt.pointee {
        let target_place = if writable { builder.types.place(Pointee.Product(p), PointerAccess.Mut) } else { builder.types.place(Pointee.Product(p), PointerAccess.Read) }
        builder.emit_value(Operation.Ext(ExtOp.make(3u8, target_place, address.slot)), target_place, span)
        address = try builder.pop_value(span)
    }
    if builder.types.stored_type(address.value_type).is_none() && !builder.types.is_receiver_borrow(address.value_type) {
        if let present((id, _)) = builder.types.region_product_of(address.value_type) {
            if steps.is_empty() { return address }
            builder.emit_value(Operation.LocalStorage(builder.types.product_data(id), address.slot), builder.types.place(Pointee.Product(id), PointerAccess.Mut), span)
            address = try builder.pop_value(span)
        } else if builder.types.as_place(address.value_type).is_present() {
            try builder.address(address, span)
            address = try builder.pop_value(span)
        } else if builder.types.product_of(address.value_type).is_none() && builder.types.enumeration_of(address.value_type).is_none() &&
            builder.types.byte_slice_pointer_of(address.value_type).is_none() && builder.types.read_atomic_of(address.value_type).is_none() && !builder.types.is_ordering(address.value_type) &&
            builder.types.callable_of(address.value_type).is_none() && builder.types.erased_of(address.value_type).is_none() &&
            builder.types.read_byte_product_of(address.value_type).is_none() && builder.types.optional_cell_of(address.value_type).is_none() &&
            !builder.types.is_raw_byte_pointer(address.value_type) &&
            builder.types.array_of(address.value_type).is_none() && builder.types.optional_payload_of(address.value_type).is_none() &&
            builder.types.outcome_of(address.value_type).is_none() &&
            builder.types.text_backing_of(address.value_type).is_none() && builder.types.mutable_bytes_of(address.value_type).is_none() &&
            builder.types.tracked_slice_of(address.value_type).is_none() && builder.types.region_product_of(address.value_type).is_none() &&
            builder.types.exclusive_byte_descriptor_of(address.value_type).is_none(),
            let DataType.Store(_) = address.value_type {
            address = try address_value(mut builder, checked, address, span)
        } else {
            throw LoweringError.Inconsistent(span)
        }
    }
    while let present((owner, member, value, at)) = steps.pop() {
        if is_union(builder.types, owner) {
            address = try union_place(mut builder, checked, owner, member, address, writable, at)
            continue
        }
        let field_ft = checked[owner.module_index].products[owner.index].fields[member].field_type
        var base_val = builder.types.stored_type(value).or(value)
        // A region product stored by value in a region-product owner is addressed as its stored data.
        if let present((nested, _)) = builder.types.region_product_of(base_val),
            builder.types.field_region_product_of(field_ft).is_none(),
            let present(stored) = builder.types.product_of(DataType.Store(field_ft.id())), stored.is(nested) {
            base_val = builder.types.product_data(nested)
        }
        if let present((target, 0usize, PointerAccess.Mut)) = builder.types.field_region_product_of(field_ft) {
            let result = if builder.types.is_read_place(address.value_type) { builder.types.place(Pointee.Product(target), PointerAccess.Read) } else { builder.types.place(Pointee.Product(target), PointerAccess.Mut) }
            builder.emit_value(Operation.LoadField(owner, member, address.slot), result, at)
            address = try builder.pop_value(at)
            continue
        }
        if let present((target, 0usize, PointerAccess.Read)) = builder.types.field_region_product_of(field_ft) {
            let result = builder.types.place(Pointee.Product(target), PointerAccess.Read)
            builder.emit_value(Operation.LoadField(owner, member, address.slot), result, at)
            address = try builder.pop_value(at)
            continue
        }
        if let present(fpt) = builder.types.field_pointer_of(field_ft), let Pointee.Product(p) = fpt.pointee,
            !(if let present(_) = builder.types.pointer_of(base_val) { true } else { false }) {
            let ptr_dt = try field_data_type(mut builder.types, field_ft, at)
            builder.emit_value(Operation.LoadField(owner, member, address.slot), ptr_dt, at)
            let loaded_ptr = try builder.pop_value(at)
            let target_place = if writable { builder.types.place(Pointee.Product(p), PointerAccess.Mut) } else { builder.types.place(Pointee.Product(p), PointerAccess.Read) }
            builder.emit_value(Operation.Ext(ExtOp.make(3u8, target_place, loaded_ptr.slot)), target_place, at)
            address = try builder.pop_value(at)
            continue
        }
        if let present(pt) = builder.types.pointer_of(base_val), let Pointee.Product(p) = pt.pointee, !steps.is_empty() {
            builder.emit_value(Operation.LoadField(owner, member, address.slot), base_val, at)
            let loaded_ptr = try builder.pop_value(at)
            let target_place = if writable { builder.types.place(Pointee.Product(p), PointerAccess.Mut) } else { builder.types.place(Pointee.Product(p), PointerAccess.Read) }
            builder.emit_value(Operation.Ext(ExtOp.make(3u8, target_place, loaded_ptr.slot)), target_place, at)
            address = try builder.pop_value(at)
            continue
        }
        if !writable && steps.is_empty(),
            let present(nylon_types.CopyPayload.Product(payload)) = builder.types.optional_payload_of(base_val),
            owns_value(checked, builder.types, builder.types.product_data(payload)) {
            let view = builder.types.optional_cell(payload, PointerAccess.Mut)
            builder.emit_value(Operation.ProjectStorage(owner, member, address.slot), view, at)
            address = try builder.pop_value(at)
            continue
        }
        let projected = if builder.types.is_read_place(address.value_type) { builder.types.as_read_place(base_val) } else { builder.types.as_place(base_val) }
        if let present(place) = projected {
            builder.emit_value(Operation.ProjectStorage(owner, member, address.slot), place, at)
            address = try builder.pop_value(at)
        } else {
            builder.emit_value(Operation.LoadField(owner, member, address.slot), base_val, at)
            address = try builder.pop_value(at)
        }
    }
    address
}


// Collects compiler-synthesized core.cell.{RefCell, Ref, RefMut} products by module
// identity and synthetic Module declaration so user structs with the same name never match.
pub parent fn collect_cell_products(read sources: List<SourceModule>, read checked: List<CheckedModule>): Set<(usize, usize)> {
    var out = Set<(usize, usize)>()
    for m in 0usize..sources.len() {
        if sources[m].parent.is_present() { continue }
        let present(cell_link) = sources[m].modules.get(b"cell".to_vec()) else { continue }
        let core_parsed = read source_file(sources, m).syntax
        if m < checked.len() {
            for p in 0usize..checked[m].products.len() {
                let prod = read checked[m].products[p]
                let decl_idx = prod.declaration.index as usize
                if prod.fields.len() == 2usize && prod.name.as_slice() == b"core.cell.RefCell" &&
                    decl_idx < core_parsed.nodes.len() && core_parsed.nodes[decl_idx].kind.is(NodeKind.Module) {
                    let _ = out.insert((m, p))
                }
            }
        }
        let cm = (*cell_link).index
        if cm < sources.len() && cm < checked.len() {
            let cell_parsed = read source_file(sources, cm).syntax
            for p in 0usize..checked[cm].products.len() {
                let prod = read checked[cm].products[p]
                let name = prod.name.as_slice()
                let decl_idx = prod.declaration.index as usize
                if prod.fields.len() == 2usize &&
                    (name == b"RefCell" || name == b"RefMut" || name == b"Ref") &&
                    decl_idx < cell_parsed.nodes.len() && cell_parsed.nodes[decl_idx].kind.is(NodeKind.Module) {
                    let _ = out.insert((cm, p))
                }
            }
        }
    }
    take out
}

// The native lowering keeps `RefCell`, `RefMut` and `Ref` as the cell itself: `borrow_mut` and
// `borrow` alias the cell, and `get_mut`/`get_ref` reach its payload (field 1). The cell lends its
// payload mutably even through a read place, so the payload place is always writable.
pub parent fn cell_like<region r>(read builder: Builder<region r>, product: ProductId): bool {
    builder.cell_products.contains((product.module_index, product.index))
}

pub parent fn cell_payload_place<region r>(mut builder: Builder<region r>, read checked: List<CheckedModule>, place: Value,
    result: DataType?, at: Span): Value throws LoweringError {
    let present((cell, _)) = builder.types.product_place(place.value_type) else { return place }
    if !cell_like(builder, cell) { return place }
    if let present(found) = result {
        let inner = builder.types.stored_type(found).or(found)
        if let present(guard) = builder.types.product_or_place(inner), cell_like(builder, guard) { return place }
    }
    let fdt = try field_data_type(mut builder.types, checked[cell.module_index].products[cell.index].fields[1usize].field_type, at)
    let present(payload) = builder.types.as_place(fdt) else { return place }
    let base = if builder.types.is_read_place(place.value_type) {
        let writable = builder.types.place(Pointee.Product(cell), PointerAccess.Mut)
        builder.emit_value(Operation.Ext(ExtOp.make(3u8, writable, place.slot)), writable, at)
        try builder.pop_value(at)
    } else { place }
    builder.emit_value(Operation.ProjectStorage(cell, 1usize, base.slot), payload, at)
    try builder.pop_value(at)
}

// The bounds-checked writable place of a tracked-slice element (`mut xs: [T]`, `list.as_mut_slice()`),
// for an element with a place that the slice does not own; none leaves the caller's unchecked
// byte-pointer addressing for other elements.
fn writable_slice_element<region r>(mut builder: Builder<region r>, read checked: List<CheckedModule>, slice: Value,
    index: Value, element: DataType, span: Span): Value? throws LoweringError {
    if builder.types.tracked_slice_of(slice.value_type).is_none() { return none }
    if owns_value(checked, builder.types, element) { return none }
    let present(place) = builder.types.as_place(element) else { return none }
    builder.emit_value(Operation.SliceIndex(slice.slot, index.slot, try index.scalar(span), element, true), place, span)
    present(try builder.pop_value(span))
}

pub parent fn lower_read_slice_element<region r>(mut builder: Builder<region r>, read checked: List<CheckedModule>, base: Value,
    index: Value, element: DataType, span: Span): Unit throws LoweringError {
    if owns_value(checked, builder.types, element) {
        if let present(product) = builder.types.product_of(element) {
            builder.emit_value(Operation.Ext(ExtOp(21u8, 0u8, 1u8, Scalar.Unit, product.module_index, product.index,
                base.slot, index.slot, 0usize)), builder.types.place(Pointee.Product(product), PointerAccess.Read), span)
            return
        }
        if let present(enumeration) = builder.types.enumeration_of(element) {
            let pointer = builder.types.thin_pointer(nylon_types.ThinPointer(nylon_types.PointerAccess.Read, Pointee.Enumeration(enumeration)))
            builder.emit_value(Operation.Ext(ExtOp.make(25u8, pointer, base.slot)), pointer, span)
            let start = try builder.pop_value(span)
            builder.emit_value(Operation.Ext(ExtOp.make(4u8, element, start.slot, index.slot)), pointer, span)
            let address = try builder.pop_value(span)
            let view = builder.types.place(Pointee.Enumeration(enumeration), PointerAccess.Read)
            builder.emit_value(Operation.Ext(ExtOp.make(3u8, view, address.slot)), view, span)
            return
        }
        if let present(cp) = builder.types.optional_payload_of(element) {
            match cp {
                nylon_types.CopyPayload.Product(product) => {
                    builder.emit_value(Operation.Ext(ExtOp(21u8, 1u8, 1u8, Scalar.Unit, product.module_index, product.index,
                        base.slot, index.slot, 0usize)), builder.types.optional_cell(product, PointerAccess.Mut), span)
                    return
                },
                nylon_types.CopyPayload.Store(id) => {
                    let pointer = builder.types.ensure_thin_pointer(nylon_types.ThinPointer(nylon_types.PointerAccess.Read, Pointee.Optional(nylon_types.CopyPayload.Store(id))))
                    builder.emit_value(Operation.Ext(ExtOp.make(25u8, pointer, base.slot)), pointer, span)
                    let start = try builder.pop_value(span)
                    builder.emit_value(Operation.Ext(ExtOp.make(4u8, element, start.slot, index.slot)), pointer, span)
                    let address = try builder.pop_value(span)
                    builder.emit_value(Operation.Ext(ExtOp.make(5u8, element, address.slot)), element, span)
                    return
                },
                _ => {}
            }
        } else if builder.types.array_of(element).is_none() && builder.types.outcome_of(element).is_none() &&
            builder.types.text_backing_of(element).is_none() && builder.types.mutable_bytes_of(element).is_none() &&
            builder.types.tracked_slice_of(element).is_none() && builder.types.region_product_of(element).is_none() &&
            builder.types.exclusive_byte_descriptor_of(element).is_none(),
            let DataType.Store(id) = element {
            let pointer = builder.types.ensure_thin_pointer(nylon_types.ThinPointer(nylon_types.PointerAccess.Read, Pointee.Store(id)))
            builder.emit_value(Operation.Ext(ExtOp.make(25u8, pointer, base.slot)), pointer, span)
            let start = try builder.pop_value(span)
            builder.emit_value(Operation.Ext(ExtOp.make(4u8, element, start.slot, index.slot)), pointer, span)
            let address = try builder.pop_value(span)
            builder.emit_value(Operation.Ext(ExtOp.make(5u8, element, address.slot)), element, span)
            return
        }
    }
    builder.emit_value(Operation.SliceIndex(base.slot, index.slot, try index.scalar(span), element, false), element, span)
}

pub parent fn lower_place_work<region r>(mut builder: Builder<region r>, task: Work, read source: SourceFile,
    read parsed: Parsed, read expressions: BodyFacts, read checked: List<CheckedModule>,
    read signature: frontend.Function, read arrays: Map<usize, usize>): Unit throws LoweringError {
    match task {
        Work.Project(id) => {
            let span = parsed.nodes[id.index as usize].span
            let present(fact) = expressions.expression(id) else { throw LoweringError.Inconsistent(span) }
            let present(Binding.Project(product, member) | Binding.ProjectPlace(product, member)) = fact.binding else {
                throw LoweringError.Inconsistent(span)
            }
            let present(result) = value_type(mut builder.types, fact) else { throw LoweringError.Inconsistent(span) }
            let input = try builder.pop_value(span)
            let field = checked[product.module_index].products[product.index].fields[member].field_type
            if is_union(builder.types, product) {
                let base = try builder.read_value(input, span)
                if builder.types.stored_type(base.value_type).is_none() { try builder.address(base, span); let place = try builder.pop_value(span); let field = try union_load(mut builder, checked, product, member, place, span); builder.values.push(field) }
                else { let field = try union_load(mut builder, checked, product, member, base, span); builder.values.push(field) }
                return
            }
            var owner_node = child(parsed, parsed.nodes[id.index as usize], 0usize)
            while parsed.nodes[owner_node.index as usize].kind.is(NodeKind.Group) {
                owner_node = child(parsed, parsed.nodes[owner_node.index as usize], 0usize)
            }
            let named = if let present(owner) = expressions.expression(owner_node),
                let present(Binding.Local(_) | Binding.Parameter(_)) = owner.binding { true } else { false }
            if let present(root) = input.root, !named {
                if builder.types.region_product_of(input.value_type).is_present() {} else {
                    if checked[product.module_index].products[product.index].destructor.is_present() {
                        let ty = try field_data_type(mut builder.types, field, span)
                        if owns_value(checked, builder.types, ty) { throw LoweringError.Unsupported(span) }
                        let base = try builder.read_value(input, span)
                        builder.emit_value(Operation.LoadField(product, member, base.slot), result, span)
                        let selected = try builder.pop_value(span)
                        builder.drop_value(input, span)
                        builder.values.push(selected)
                        return
                    }
                    let parts = try split_owned_product(mut builder, checked, product, root, span)
                    for index in 0usize..parts.len() {
                        if index != member { builder.drop_value(parts[index], span) }
                    }
                    let selected = parts[member]
                    builder.values.push(selected)
                    return
                }
            }
            let base = try builder.read_value(input, span)
            if let present(rbp) = builder.types.read_byte_product_of(base.value_type), rbp.is(product) {
                let anon_bytes = builder.types.tracked_slice(SliceElement.Byte, SliceBacking.Anonymous)
                if member != 0usize || !result.is(anon_bytes) { throw LoweringError.Inconsistent(span) }
                builder.emit_value(Operation.ProjectByteTail(product, base.slot), result, span)
            } else if let present(pt) = builder.types.pointer_of(base.value_type), let Pointee.Product(p) = pt.pointee {
                let is_mut_ptr = if let nylon_types.PointerAccess.Mut = pt.access { true } else { false }
                let place_p = if is_mut_ptr { builder.types.place(Pointee.Product(p), PointerAccess.Mut) } else { builder.types.place(Pointee.Product(p), PointerAccess.Read) }
                builder.emit_value(Operation.Ext(ExtOp.make(3u8, place_p, base.slot)), place_p, span)
                let deref_base = try builder.pop_value(span)
                let base_res = if let present(st) = builder.types.stored_type(result) { st } else { result }
                let proj_opt = if is_mut_ptr { builder.types.as_place(base_res) } else { builder.types.as_read_place(base_res) }
                if let present(place) = proj_opt {
                    builder.emit_value(Operation.ProjectStorage(product, member, deref_base.slot), place, span)
                    let address = try builder.pop_value(span)
                    let loaded = if builder.types.stored_type(result).is_present() || owns_value(checked, builder.types, base_res) {
                        address
                    } else { try builder.load(address, span) }
                    builder.values.push(loaded)
                } else {
                    builder.emit_value(Operation.LoadField(product, member, deref_base.slot), base_res, span)
                }
            } else if builder.types.is_read_place(base.value_type) || base.value_type.is(builder.types.place(Pointee.Product(product), PointerAccess.Mut)) {
                let ftid = field.id()
                if let present(nylon_types.CopyPayload.Product(payload)) = builder.types.optional_payload_of(DataType.Store(ftid)),
                    owns_value(checked, builder.types, builder.types.product_data(payload)) {
                    let view = builder.types.optional_cell(payload, PointerAccess.Mut)
                    builder.emit_value(Operation.ProjectStorage(product, member, base.slot), view, span)
                    return
                }
                if let present((_, _, PointerAccess.Read)) = builder.types.field_region_product_of(field) {
                    builder.emit_value(Operation.LoadField(product, member, base.slot), result, span)
                    return
                }
                let base_res = if let present(st) = builder.types.stored_type(result) { st } else { result }
                let projection = if builder.types.is_read_place(base.value_type) { builder.types.as_read_place(base_res) } else { builder.types.as_place(base_res) }
                if let present(place) = projection {
                    builder.emit_value(Operation.ProjectStorage(product, member, base.slot), place, span)
                    let address = try builder.pop_value(span)
                    let loaded = if builder.types.stored_type(result).is_present() || owns_value(checked, builder.types, base_res) {
                        address
                    } else { try builder.load(address, span) }
                    builder.values.push(loaded)
                } else {
                    builder.emit_value(Operation.LoadField(product, member, base.slot), base_res, span)
                }
            } else if let present(array_ty) = (if let present(st) = builder.types.stored_type(result) { present(st) } else { present(result) }),
                builder.types.array_of(array_ty).is_present(), builder.types.as_place(base.value_type).is_present() {
                // An array field cannot be projected out of a value: spill the value and
                // address the field in storage.
                try builder.address(base, span)
                let spilled = try builder.pop_value(span)
                let present(place) = builder.types.as_read_place(array_ty) else { throw LoweringError.Inconsistent(span) }
                let read_base = builder.types.place(Pointee.Product(product), PointerAccess.Read)
                builder.emit_value(Operation.Ext(ExtOp.make(3u8, read_base, spilled.slot)), read_base, span)
                let read_spill = try builder.pop_value(span)
                builder.emit_value(Operation.ProjectStorage(product, member, read_spill.slot), place, span)
                if builder.types.stored_type(result).is_none() {
                    let address = try builder.pop_value(span)
                    let loaded = try builder.load(address, span)
                    builder.values.push(loaded)
                }
            } else if let present((nested, _)) = builder.types.region_product_of(result),
                builder.types.field_region_product_of(field).is_none(),
                let present(stored) = builder.types.product_of(DataType.Store(field.id())), stored.is(nested) {
                // A region product stored by value in a region-product owner (`self.inner` of
                // `Holder<Src<region r>>`) projects as its stored data; a use as the owner's view
                // (a return) coerces it to the region product.
                builder.emit_value(Operation.Project(product, member, base.slot), builder.types.product_data(nested), span)
            } else { builder.emit_value(Operation.Project(product, member, base.slot), result, span) }
        },
        Work.SliceLength(span, empty) => {
            let operand = try builder.pop_value(span)
            builder.emit(Operation.SliceLength(operand.slot), Scalar.Usize, span)
            if empty {
                let length = try builder.pop_value(span)
                builder.emit(Operation.Integer(Scalar.Usize, 0u128), Scalar.Usize, span)
                let zero = try builder.pop_value(span)
                builder.emit(Operation.Compare(Comparison.Equal, Scalar.Usize, length.slot, zero.slot), Scalar.Bool, span)
            }
        },
        Work.SliceIndex(span, writable) => {
            let index = try builder.pop_value(span)
            let base = try builder.pop_value(span)
            // A slice binding initialized by borrowing an array still holds the array place: index it in place.
            if !writable, let present((array, access)) = builder.types.array_place(base.value_type) {
                let place = builder.types.place(Pointee.Scalar(array.element), access)
                builder.emit_value(Operation.IndexArray(array, base.slot, index.slot, try index.scalar(span)), place, span)
                let address = try builder.pop_value(span)
                let value = try builder.load(address, span)
                builder.values.push(value)
                return
            }
            // Reading such a binding by name loads the array value: spill it and index the copy.
            if !writable, let present(array) = builder.types.array_of(base.value_type) {
                try builder.address(base, span)
                let spilled = try builder.pop_value(span)
                let place = builder.types.place(Pointee.Scalar(array.element), PointerAccess.Mut)
                builder.emit_value(Operation.IndexArray(array, spilled.slot, index.slot, try index.scalar(span)), place, span)
                let address = try builder.pop_value(span)
                let value = try builder.load(address, span)
                builder.values.push(value)
                return
            }
            let element = if let present(el) = builder.types.slice_element_of(base.value_type) { el }
                else if builder.types.byte_slice_pointer_of(base.value_type).is_present() { DataType.from_scalar(Scalar.U8) }
                else { throw LoweringError.Inconsistent(span) }
            if !writable {
                if owns_value(checked, builder.types, element),
                    builder.types.product_of(element).is_none() && builder.types.enumeration_of(element).is_none(),
                    (if let present(nylon_types.CopyPayload.Store(_)) = builder.types.optional_payload_of(element) { true }
                     else if builder.types.array_of(element).is_none() && builder.types.optional_payload_of(element).is_none() && builder.types.outcome_of(element).is_none() &&
                         builder.types.text_backing_of(element).is_none() && builder.types.mutable_bytes_of(element).is_none() &&
                         builder.types.tracked_slice_of(element).is_none() && builder.types.region_product_of(element).is_none() &&
                         builder.types.exclusive_byte_descriptor_of(element).is_none(), let DataType.Store(_) = element { true }
                     else { false }) {
                    try lower_read_slice_element(mut builder, checked, base, index, element, span)
                    return
                }
                let result = if owns_value(checked, builder.types, element) { builder.types.borrowed_field(element) } else { element }
                builder.emit_value(Operation.SliceIndex(base.slot, index.slot, try index.scalar(span), result, false), result, span)
                return
            }
            if !element.is_scalar(Scalar.U8) {
                if let present(checked_place) = try writable_slice_element(mut builder, checked, base, index, element, span) {
                    builder.values.push(checked_place)
                    return
                }
                let ptr_ty = builder.types.thin_pointer(nylon_types.ThinPointer(nylon_types.PointerAccess.Mut, Pointee.Scalar(Scalar.U8)))
                builder.emit_value(Operation.Ext(ExtOp.make(25u8, ptr_ty, base.slot)), ptr_ty, span)
                let base_ptr = try builder.pop_value(span)
                builder.emit_value(Operation.Ext(ExtOp.make(4u8, element, base_ptr.slot, index.slot)), ptr_ty, span)
                return
            }
            builder.emit_value(Operation.SliceIndex(base.slot, index.slot, try index.scalar(span), element, true), builder.types.place(Pointee.Scalar(Scalar.U8), PointerAccess.Mut), span)
        },
        Work.StaticArrayIndex(id, target) => {
            let at = parsed.nodes[id.index as usize].span
            let index = try builder.pop_value(at)
            let present(fact) = expressions.expression(id) else { throw LoweringError.Inconsistent(at) }
            let present(element) = fact.scalar else { throw LoweringError.Inconsistent(at) }
            let present(array) = arrays.get(target) else { throw LoweringError.Inconsistent(at) }
            builder.emit(Operation.StaticArrayIndex(*array, index.slot, try index.scalar(at)), element, at)
        },
        Work.StaticArrayView(target, span) => {
            let present(array) = arrays.get(target) else { throw LoweringError.Inconsistent(span) }
            let el = checked[0usize].constant_arrays[*array].element
            let view_ty = if el.is(Scalar.U8) { builder.types.tracked_slice(SliceElement.Byte, SliceBacking.Static) }
                else { builder.types.tracked_slice(SliceElement.Scalar(el), SliceBacking.Static) }
            builder.emit_value(Operation.StaticArrayView(*array), view_ty, span)
        },
        Work.ArrayIndex(id, load) => {
            let item = parsed.nodes[id.index as usize]
            let at = item.span
            let subscript = try builder.pop_value(at)
            let operand = child(parsed, item, 0usize)
            let base = if load { try builder.pop_value(at) }
                else { try storage_place(mut builder, source, parsed, checked, expressions, signature, operand, true) }
            if let present(st_arr) = builder.types.stored_type(base.value_type),
                let present(array) = builder.types.array_of(st_arr) {
                let place = if builder.types.is_read_place(base.value_type) { builder.types.place(Pointee.Scalar(array.element), PointerAccess.Read) }
                    else { builder.types.place(Pointee.Scalar(array.element), PointerAccess.Mut) }
                builder.emit_value(Operation.IndexArray(array, base.slot, subscript.slot, try subscript.scalar(at)), place, at)
                if load {
                    let address = try builder.pop_value(at)
                    let value = try builder.load(address, at)
                    builder.values.push(value)
                }
                return
            }
            let slice_base = if builder.types.slice_element_of(base.value_type).is_present() { base }
                else { try builder.load(base, at) }
            let present(elem_ty) = builder.types.slice_element_of(slice_base.value_type) else { throw LoweringError.Inconsistent(at) }
            if load {
                if owns_value(checked, builder.types, elem_ty),
                    (builder.types.product_of(elem_ty).is_none() && builder.types.enumeration_of(elem_ty).is_none()) {
                    try lower_read_slice_element(mut builder, checked, slice_base, subscript, elem_ty, at)
                    return
                }
                let result = if owns_value(checked, builder.types, elem_ty) { builder.types.borrowed_field(elem_ty) } else { elem_ty }
                builder.emit_value(Operation.SliceIndex(slice_base.slot, subscript.slot, try subscript.scalar(at), result, false), result, at)
            } else if let present(checked_place) = try writable_slice_element(mut builder, checked, slice_base, subscript, elem_ty, at) {
                builder.values.push(checked_place)
            } else {
                let ptr_ty = builder.types.thin_pointer(nylon_types.ThinPointer(nylon_types.PointerAccess.Mut, Pointee.Scalar(Scalar.U8)))
                builder.emit_value(Operation.Ext(ExtOp.make(25u8, ptr_ty, slice_base.slot)), ptr_ty, at)
                let base_ptr = try builder.pop_value(at)
                builder.emit_value(Operation.Ext(ExtOp.make(4u8, elem_ty, base_ptr.slot, subscript.slot)), ptr_ty, at)
            }
        },
        Work.ListIndex(product, id, base_id, is_place, span) => {
            try lower_list_index(mut builder, source, parsed, checked, expressions, signature, product, id, base_id, is_place, span)
        },
        Work.Assembly(id) => {
            let item = parsed.nodes[id.index as usize]
            let at = item.span
            let success(spec) = take capture frontend.assembly.describe(source, item) else {
                throw LoweringError.Inconsistent(at)
            }
            var outputs = with_capacity<(Scalar, AssemblyRegister)>(spec.outputs.len())
            var destinations = with_capacity<(usize, Scalar)>(spec.outputs.len())
            for (id, register) in spec.outputs.as_slice() {
                let present(fact) = expressions.expression(id) else { throw LoweringError.Inconsistent(at) }
                let present(Binding.Local(slot)) = fact.binding else { throw LoweringError.Inconsistent(at) }
                let present(scalar) = fact.scalar else { throw LoweringError.Inconsistent(at) }
                let position = try builder.local_position(slot, at)
                outputs.push((scalar, register))
                destinations.push((position, scalar))
                if expressions.local_is_taken(slot) { builder.blocks[builder.current].locals.push(LocalEvent.Initialize(slot)) }
            }
            var inputs = with_capacity<(usize, Scalar, AssemblyRegister, usize?)>(spec.inputs.len())
            var input = spec.inputs.len()
            while input > 0usize {
                input -= 1usize
                let value = try builder.pop_value(at)
                inputs.push((value.slot, try value.scalar(at), spec.inputs[input].1, spec.inputs[input].2))
            }
            inputs.reverse()
            builder.emit(Operation.InlineAssembly(Assembly(take spec.template, take inputs, take outputs, spec.options)),
                Scalar.Unit, at)
            let emitted = builder.values.last().or_panic().slot
            for output in 0usize..destinations.len() {
                let scalar = destinations[output].1
                builder.emit(Operation.AssemblyOutput(emitted, output), scalar, at)
            }
            var output = destinations.len()
            while output > 0usize {
                output -= 1usize
                let value = try builder.pop_value(at)
                let position = destinations[output].0
                let destination = builder.locals[position].value
                if let present(st) = builder.types.stored_type(destination.value_type) {
                    if owns_value(checked, builder.types, st) {
                        var raw = try builder.take_value(value, at)
                        if let present(rst) = builder.types.stored_type(raw.value_type) {
                            builder.emit_value(Operation.Ext(ExtOp.make(5u8, rst, raw.slot)), rst, at)
                            raw = try builder.pop_value(at)
                        }
                        builder.emit(Operation.Ext(ExtOp.make(6u8, raw.value_type, destination.slot, raw.slot)), Scalar.Unit, at)
                        let _ = try builder.pop_value(at)
                    } else { try builder.store(destination, value, at) }
                } else { builder.locals[position].value = value }
            }
        },
        Work.BytePointer(id) => {
            let span = parsed.nodes[id.index as usize].span
            let present(fact) = expressions.expression(id) else { throw LoweringError.Inconsistent(span) }
            if let present(Binding.OptionalClone(operand, clone_fn)) = fact.binding {
                let present(opt_ty) = value_type(mut builder.types, fact) else { throw LoweringError.Inconsistent(span) }
                let present(payload) = builder.types.optional_payload_of(opt_ty) else { throw LoweringError.Inconsistent(span) }
                let nylon_types.CopyPayload.Product(prod) = payload else { throw LoweringError.Inconsistent(span) }
                var target = operand
                while parsed.nodes[target.index as usize].kind.is(NodeKind.Group) {
                    target = child(parsed, parsed.nodes[target.index as usize], 0usize)
                }
                let rn = parsed.nodes[target.index as usize]
                let joined = builder.continuation(present(opt_ty), span)
                let missed = builder.continuation(none, span)
                let matched = builder.continuation(none, span, false, alloc.vec.from_array([builder.types.place(Pointee.Product(prod), PointerAccess.Read)]))
                let cell = if rn.kind.is(NodeKind.Field),
                    let present(rf) = expressions.expression(target),
                    let present(Binding.Project(_, member) | Binding.ProjectPlace(_, member) | Binding.LoadField(_, member)) = rf.binding {
                    let base_place = try storage_place(mut builder, source, parsed, checked, expressions, signature, child(parsed, rn, 0usize))
                    let present(st_base) = builder.types.stored_type(base_place.value_type) else { throw LoweringError.Inconsistent(span) }
                    let present(owner_prod) = builder.types.product_of(st_base) else { throw LoweringError.Inconsistent(span) }
                    builder.emit_value(Operation.ProjectOptionalField(prod, owner_prod, member, base_place.slot), builder.types.optional_cell(prod, PointerAccess.Mut), span)
                    try builder.pop_value(span)
                } else {
                    let raw_in = try builder.pop_value(span)
                    if let present((_, PointerAccess.Mut)) = builder.types.optional_cell_of(raw_in.value_type) {
                        raw_in
                    } else if raw_in.root.is_present() {
                        try builder.borrow_owned_optional(raw_in, span)
                        try builder.pop_value(span)
                    } else {
                        let tmp = builder.new_root(raw_in.value_type)
                        let present(tmp_root) = tmp.root else { throw LoweringError.Inconsistent(span) }
                        builder.blocks[builder.current].instructions.push(Instruction(Operation.InitOwned(tmp_root, raw_in.slot), span))
                        try builder.borrow_owned_optional(tmp, span)
                        try builder.pop_value(span)
                    }
                }
                let taken = builder.edge(matched)
                let skipped = builder.edge(missed)
                builder.close(Terminator.BranchOptionalCell(prod, cell.slot, take taken, take skipped))
                builder.enter(matched, 1usize)
                let view = try builder.pop_value(span)
                builder.emit_value(Operation.Call(FunctionId(clone_fn.module_index, clone_fn.index), alloc.vec.from_array([view.slot])), builder.types.product_data(prod), span)
                let cloned = try builder.pop_value(span)
                builder.emit_value(Operation.ConstructOptional(payload, present(cloned.slot)), opt_ty, span)
                let yes = builder.edge(joined)
                builder.close(Terminator.Jump(take yes))
                builder.enter(missed)
                builder.emit_value(Operation.ConstructOptional(payload, none), opt_ty, span)
                let no = builder.edge(joined)
                builder.close(Terminator.Jump(take no))
                builder.enter(joined)
                return
            }
            if let present(Binding.OptionalCheck(_, want_present)) = fact.binding {
                let raw_in = try builder.pop_value(span)
                let joined = builder.continuation(present(DataType.from_scalar(Scalar.Bool)), span)
                let missed = builder.continuation(none, span)
                if let present((product, acc)) = builder.types.optional_cell_of(raw_in.value_type), let PointerAccess.Mut = acc {
                    let matched = builder.continuation(none, span, false, alloc.vec.from_array([builder.types.place(Pointee.Product(product), PointerAccess.Read)]))
                    let taken = builder.edge(matched)
                    let skipped = builder.edge(missed)
                    builder.close(Terminator.BranchOptionalCell(product, raw_in.slot, take taken, take skipped))
                    builder.enter(matched, 1usize)
                    let _ = try builder.pop_value(span)
                } else if let present(r) = raw_in.root {
                    builder.emit(Operation.OwnedOptionalPresent(r), Scalar.Bool, span)
                    let present_tag = try builder.pop_value(span)
                    let matched = builder.continuation(none, span)
                    builder.branch(present_tag.slot, matched, missed)
                    builder.enter(matched)
                } else {
                    let present(payload) = builder.types.optional_payload_of(raw_in.value_type) else { throw LoweringError.Inconsistent(span) }
                    let matched = builder.continuation(present(builder.types.copy_value_type(payload)), span)
                    let taken = builder.edge(matched)
                    let skipped = builder.edge(missed)
                    builder.close(Terminator.SwitchOptional(payload, raw_in.slot, take taken, take skipped))
                    builder.enter(matched)
                    let _ = try builder.pop_value(span)
                }
                builder.emit(Operation.Boolean(want_present), Scalar.Bool, span)
                let yes = builder.edge(joined)
                builder.close(Terminator.Jump(take yes))
                builder.enter(missed)
                builder.emit(Operation.Boolean(!want_present), Scalar.Bool, span)
                let no = builder.edge(joined)
                builder.close(Terminator.Jump(take no))
                builder.enter(joined)
                return
            }
            if let present(Binding.OptionalUnwrap(_)) = fact.binding {
                let input = try builder.pop_value(span)
                if let present((prod, acc)) = builder.types.optional_cell_of(input.value_type), let PointerAccess.Mut = acc {
                    let matched = builder.continuation(none, span, false, alloc.vec.from_array([builder.types.place(Pointee.Product(prod), PointerAccess.Read)]))
                    let missed = builder.continuation(none, span)
                    let taken = builder.edge(matched)
                    let skipped = builder.edge(missed)
                    builder.close(Terminator.BranchOptionalCell(prod, input.slot, take taken, take skipped))
                    builder.enter(missed)
                    builder.close(Terminator.Abort)
                    builder.enter(matched, 1usize)
                    return
                }
                let present(payload) = builder.types.optional_payload_of(input.value_type) else { throw LoweringError.Inconsistent(span) }
                if let present(src_root) = input.root {
                    let dest_val = builder.new_root(builder.types.copy_value_type(payload))
                    let present(dest_root) = dest_val.root else { throw LoweringError.Inconsistent(span) }
                    let matched = builder.continuation(none, span)
                    let missed = builder.continuation(none, span)
                    let taken = builder.edge(matched)
                    let skipped = builder.edge(missed)
                    builder.close(Terminator.SwitchOwnedOptional(payload, src_root, dest_root, take taken, take skipped))
                    builder.enter(missed)
                    builder.close(Terminator.Abort)
                    builder.enter(matched)
                    builder.values.push(dest_val)
                    return
                }
                let matched = builder.continuation(present(builder.types.copy_value_type(payload)), span)
                let missed = builder.continuation(none, span)
                let taken = builder.edge(matched)
                let skipped = builder.edge(missed)
                builder.close(Terminator.SwitchOptional(payload, input.slot, take taken, take skipped))
                builder.enter(missed)
                builder.close(Terminator.Abort)
                builder.enter(matched)
                return
            }
            if let present(Binding.OutcomeCheck(_, want_ok)) = fact.binding {
                let raw_in = try builder.pop_value(span)
                let present(outcome) = builder.types.outcome_of(raw_in.value_type) else { throw LoweringError.Inconsistent(span) }
                let joined = builder.continuation(present(DataType.from_scalar(Scalar.Bool)), span)
                let ok_ty = builder.types.effect_value_type(outcome.ok)
                let err_ty = builder.types.effect_value_type(outcome.err)
                if let present(r) = raw_in.root {
                    let ok_root = if owns_value(checked, builder.types, ok_ty) { builder.new_root(ok_ty).root } else { none }
                    let err_root = if owns_value(checked, builder.types, err_ty) { builder.new_root(err_ty).root } else { none }
                    let ok_blk = builder.continuation(if ok_root.is_present() { none } else { present(ok_ty) }, span)
                    let err_blk = builder.continuation(if err_root.is_present() { none } else { present(err_ty) }, span)
                    let ok_edge = builder.edge(ok_blk)
                    let err_edge = builder.edge(err_blk)
                    builder.close(Terminator.SwitchOwnedOutcome(outcome, r, ok_root, err_root, take ok_edge, take err_edge))
                    builder.enter(ok_blk)
                    let ok_v = if let present(oroot) = ok_root {
                        builder.emit_value(Operation.MoveOwned(oroot), ok_ty, span)
                        try builder.pop_value(span)
                    } else { try builder.pop_value(span) }
                    builder.emit_value(Operation.ConstructOutcome(outcome, false, ok_v.slot), raw_in.value_type, span)
                    let ok_rebuilt = try builder.pop_value(span)
                    builder.blocks[builder.current].instructions.push(Instruction(Operation.InitOwned(r, ok_rebuilt.slot), span))
                    builder.emit(Operation.Boolean(want_ok), Scalar.Bool, span)
                    let yes = builder.edge(joined)
                    builder.close(Terminator.Jump(take yes))
                    builder.enter(err_blk)
                    let err_v = if let present(eroot) = err_root {
                        builder.emit_value(Operation.MoveOwned(eroot), err_ty, span)
                        try builder.pop_value(span)
                    } else { try builder.pop_value(span) }
                    builder.emit_value(Operation.ConstructOutcome(outcome, true, err_v.slot), raw_in.value_type, span)
                    let err_rebuilt = try builder.pop_value(span)
                    builder.blocks[builder.current].instructions.push(Instruction(Operation.InitOwned(r, err_rebuilt.slot), span))
                    builder.emit(Operation.Boolean(!want_ok), Scalar.Bool, span)
                    let no = builder.edge(joined)
                    builder.close(Terminator.Jump(take no))
                    builder.enter(joined)
                    return
                }
                let ok_blk = builder.continuation(present(ok_ty), span)
                let err_blk = builder.continuation(present(err_ty), span)
                let ok_edge = builder.edge(ok_blk)
                let err_edge = builder.edge(err_blk)
                builder.close(Terminator.SwitchOutcome(outcome, raw_in.slot, take ok_edge, take err_edge))
                builder.enter(ok_blk)
                let _ = try builder.pop_value(span)
                builder.emit(Operation.Boolean(want_ok), Scalar.Bool, span)
                let yes = builder.edge(joined)
                builder.close(Terminator.Jump(take yes))
                builder.enter(err_blk)
                let _ = try builder.pop_value(span)
                builder.emit(Operation.Boolean(!want_ok), Scalar.Bool, span)
                let no = builder.edge(joined)
                builder.close(Terminator.Jump(take no))
                builder.enter(joined)
                return
            }
            if let present(Binding.OutcomeUnwrap(_)) = fact.binding {
                let input = try builder.pop_value(span)
                let present(outcome) = builder.types.outcome_of(input.value_type) else { throw LoweringError.Inconsistent(span) }
                let ok_blk = builder.continuation(present(builder.types.effect_value_type(outcome.ok)), span)
                let err_blk = builder.continuation(present(builder.types.effect_value_type(outcome.err)), span)
                let ok_edge = builder.edge(ok_blk)
                let err_edge = builder.edge(err_blk)
                builder.close(Terminator.SwitchOutcome(outcome, input.slot, take ok_edge, take err_edge))
                builder.enter(err_blk)
                builder.close(Terminator.Abort)
                builder.enter(ok_blk)
                return
            }
            let present(result) = value_type(mut builder.types, fact) else { throw LoweringError.Inconsistent(span) }
            let operand = (try builder.pop_value(span)).slot
            let operation = match fact.binding {
                present(Binding.TextBytes(_)) => Operation.TextBytes(operand),
                present(Binding.ByteFromRef(_)) => Operation.ByteFromRef(operand),
                present(Binding.ByteTransmute(_, product)) => Operation.ByteTransmute(product, operand),
                present(Binding.ByteParts(_, product)) => Operation.ByteParts(product, operand),
                present(Binding.ByteReborrow(_, product, _)) => Operation.ByteReborrow(product, operand),
                present(Binding.ByteSliceToRaw(_, access)) => Operation.ByteSliceToRaw(access, operand),
                present(Binding.RawToByteSlice(_)) => Operation.RawToByteSlice(operand),
                _ => { throw LoweringError.Inconsistent(span) }
            }
            builder.emit_value(operation, result, span)
        },
        Work.SliceRange(has_lower, has_upper, inclusive, base_last, span) => {
            let trailing_base = if base_last { present(try builder.pop_value(span)) } else { none }
            let upper = if has_upper { present((try builder.pop_value(span)).slot) } else { none }
            if !has_lower { builder.emit(Operation.Integer(Scalar.Usize, 0u128), Scalar.Usize, span) }
            let lower = try builder.pop_value(span)
            var base = if let present(value) = trailing_base { value } else { try builder.pop_value(span) }
            let is_text_base = builder.types.is_text_data(base.value_type)
            if is_text_base {
                let anon_bytes = builder.types.tracked_slice(SliceElement.Byte, SliceBacking.Anonymous)
                let static_text = builder.types.text_data(SliceBacking.Static)
                let anon_text = builder.types.text_data(SliceBacking.Anonymous)
                builder.emit_value(Operation.TextBytes(base.slot), anon_bytes, span)
                var bytes_v = try builder.pop_value(span)
                builder.emit(Operation.SliceLength(bytes_v.slot), Scalar.Usize, span)
                var len_v = try builder.pop_value(span)
                var lo_v = lower
                let end_v = if let present(up_slot) = upper {
                    if inclusive {
                        builder.emit(Operation.Compare(Comparison.Less, Scalar.Usize, up_slot, len_v.slot), Scalar.Bool, span)
                        let in_b = try builder.pop_value(span)
                        let base_vals = builder.values.len()
                        builder.values.push(bytes_v)
                        builder.values.push(len_v)
                        builder.values.push(lo_v)
                        builder.values.push(Value(up_slot, DataType.from_scalar(Scalar.Usize), none))
                        let ok_b = builder.continuation(none, span)
                        let bad_b = builder.continuation(none, span)
                        let j_ok = builder.edge(ok_b)
                        let j_bad = builder.edge(bad_b)
                        builder.close(Terminator.Branch(in_b.slot, take j_ok, take j_bad))
                        builder.enter(bad_b)
                        builder.emit_value(Operation.StaticView(b"range index out of bounds".to_vec(), true), static_text, span)
                        let msg = try builder.pop_value(span)
                        builder.close(Terminator.Panic(msg.slot))
                        builder.enter(ok_b)
                        bytes_v = Value(builder.values[base_vals].slot, anon_bytes, none)
                        len_v = Value(builder.values[base_vals + 1usize].slot, DataType.from_scalar(Scalar.Usize), none)
                        lo_v = Value(builder.values[base_vals + 2usize].slot, DataType.from_scalar(Scalar.Usize), none)
                        let s_up_slot = builder.values[base_vals + 3usize].slot
                        builder.values.truncate(base_vals)
                        builder.emit(Operation.Integer(Scalar.Usize, 1u128), Scalar.Usize, span)
                        let one_v = try builder.pop_value(span)
                        builder.emit(Operation.Arithmetic(Arithmetic.Add, Scalar.Usize, s_up_slot, one_v.slot), Scalar.Usize, span)
                        try builder.pop_value(span)
                    } else {
                        Value(up_slot, DataType.from_scalar(Scalar.Usize), none)
                    }
                } else {
                    Value(len_v.slot, DataType.from_scalar(Scalar.Usize), none)
                }
                builder.emit(Operation.Compare(Comparison.Greater, Scalar.Usize, end_v.slot, len_v.slot), Scalar.Bool, span)
                let hi_bad = try builder.pop_value(span)
                builder.emit(Operation.Compare(Comparison.Greater, Scalar.Usize, lo_v.slot, end_v.slot), Scalar.Bool, span)
                let lo_bad = try builder.pop_value(span)
                builder.emit(Operation.Bitwise(Bitwise.Or, Scalar.Bool, hi_bad.slot, lo_bad.slot), Scalar.Bool, span)
                let oob = try builder.pop_value(span)
                let base_v1 = builder.values.len()
                builder.values.push(bytes_v)
                builder.values.push(len_v)
                builder.values.push(lo_v)
                builder.values.push(end_v)
                let b_bad1 = builder.continuation(none, span)
                let b_ok1 = builder.continuation(none, span)
                let j_b1 = builder.edge(b_bad1)
                let j_o1 = builder.edge(b_ok1)
                builder.close(Terminator.Branch(oob.slot, take j_b1, take j_o1))
                builder.enter(b_bad1)
                builder.emit_value(Operation.StaticView(b"range index out of bounds".to_vec(), true), static_text, span)
                let msg1 = try builder.pop_value(span)
                builder.close(Terminator.Panic(msg1.slot))
                builder.enter(b_ok1)
                let sb1 = Value(builder.values[base_v1].slot, anon_bytes, none)
                let sl1 = Value(builder.values[base_v1 + 1usize].slot, DataType.from_scalar(Scalar.Usize), none)
                let slo1 = Value(builder.values[base_v1 + 2usize].slot, DataType.from_scalar(Scalar.Usize), none)
                let send1 = Value(builder.values[base_v1 + 3usize].slot, DataType.from_scalar(Scalar.Usize), none)
                builder.values.truncate(base_v1)
                builder.emit(Operation.Compare(Comparison.Less, Scalar.Usize, slo1.slot, sl1.slot), Scalar.Bool, span)
                let lo_lt = try builder.pop_value(span)
                let base_v2 = builder.values.len()
                builder.values.push(sb1)
                builder.values.push(sl1)
                builder.values.push(slo1)
                builder.values.push(send1)
                let chk_lo = builder.continuation(none, span)
                let after_lo = builder.continuation(none, span)
                let j_cl = builder.edge(chk_lo)
                let j_al = builder.edge(after_lo)
                builder.close(Terminator.Branch(lo_lt.slot, take j_cl, take j_al))
                builder.enter(chk_lo)
                let cb_lo_s = builder.values[base_v2].slot
                let clo_lo_s = builder.values[base_v2 + 2usize].slot
                builder.emit_value(Operation.SliceIndex(cb_lo_s, clo_lo_s, Scalar.Usize, DataType.from_scalar(Scalar.U8), false), DataType.from_scalar(Scalar.U8), span)
                let b_lo = try builder.pop_value(span)
                builder.emit(Operation.Integer(Scalar.U8, 0xC0u128), Scalar.U8, span)
                let m_lo = try builder.pop_value(span)
                builder.emit(Operation.Bitwise(Bitwise.And, Scalar.U8, b_lo.slot, m_lo.slot), Scalar.U8, span)
                let r_lo = try builder.pop_value(span)
                builder.emit(Operation.Integer(Scalar.U8, 0x80u128), Scalar.U8, span)
                let c_lo = try builder.pop_value(span)
                builder.emit(Operation.Compare(Comparison.Equal, Scalar.U8, r_lo.slot, c_lo.slot), Scalar.Bool, span)
                let is_cont_lo = try builder.pop_value(span)
                let bad_lo = builder.continuation(none, span)
                let j_bad_lo = builder.edge(bad_lo)
                let j_ok_lo = builder.edge(after_lo)
                builder.close(Terminator.Branch(is_cont_lo.slot, take j_bad_lo, take j_ok_lo))
                builder.enter(bad_lo)
                builder.emit_value(Operation.StaticView(b"byte index is not a char boundary".to_vec(), true), static_text, span)
                let msg2 = try builder.pop_value(span)
                builder.close(Terminator.Panic(msg2.slot))
                builder.enter(after_lo)
                let sb2 = Value(builder.values[base_v2].slot, anon_bytes, none)
                let sl2 = Value(builder.values[base_v2 + 1usize].slot, DataType.from_scalar(Scalar.Usize), none)
                let slo2 = Value(builder.values[base_v2 + 2usize].slot, DataType.from_scalar(Scalar.Usize), none)
                let send2 = Value(builder.values[base_v2 + 3usize].slot, DataType.from_scalar(Scalar.Usize), none)
                builder.values.truncate(base_v2)
                builder.emit(Operation.Compare(Comparison.Less, Scalar.Usize, send2.slot, sl2.slot), Scalar.Bool, span)
                let end_lt = try builder.pop_value(span)
                let base_v3 = builder.values.len()
                builder.values.push(sb2)
                builder.values.push(sl2)
                builder.values.push(slo2)
                builder.values.push(send2)
                let chk_hi = builder.continuation(none, span)
                let after_hi = builder.continuation(none, span)
                let j_ch = builder.edge(chk_hi)
                let j_ah = builder.edge(after_hi)
                builder.close(Terminator.Branch(end_lt.slot, take j_ch, take j_ah))
                builder.enter(chk_hi)
                let cb_hi_s = builder.values[base_v3].slot
                let chi_hi_s = builder.values[base_v3 + 3usize].slot
                builder.emit_value(Operation.SliceIndex(cb_hi_s, chi_hi_s, Scalar.Usize, DataType.from_scalar(Scalar.U8), false), DataType.from_scalar(Scalar.U8), span)
                let b_hi = try builder.pop_value(span)
                builder.emit(Operation.Integer(Scalar.U8, 0xC0u128), Scalar.U8, span)
                let m_hi = try builder.pop_value(span)
                builder.emit(Operation.Bitwise(Bitwise.And, Scalar.U8, b_hi.slot, m_hi.slot), Scalar.U8, span)
                let r_hi = try builder.pop_value(span)
                builder.emit(Operation.Integer(Scalar.U8, 0x80u128), Scalar.U8, span)
                let c_hi = try builder.pop_value(span)
                builder.emit(Operation.Compare(Comparison.Equal, Scalar.U8, r_hi.slot, c_hi.slot), Scalar.Bool, span)
                let is_cont_hi = try builder.pop_value(span)
                let bad_hi = builder.continuation(none, span)
                let j_bad_hi = builder.edge(bad_hi)
                let j_ok_hi = builder.edge(after_hi)
                builder.close(Terminator.Branch(is_cont_hi.slot, take j_bad_hi, take j_ok_hi))
                builder.enter(bad_hi)
                builder.emit_value(Operation.StaticView(b"byte index is not a char boundary".to_vec(), true), static_text, span)
                let msg3 = try builder.pop_value(span)
                builder.close(Terminator.Panic(msg3.slot))
                builder.enter(after_hi)
                let sb3_s = builder.values[base_v3].slot
                let slo3_s = builder.values[base_v3 + 2usize].slot
                let send3_s = builder.values[base_v3 + 3usize].slot
                builder.values.truncate(base_v3)
                builder.emit_value(Operation.SliceRange(sb3_s, slo3_s, present(send3_s), false, DataType.from_scalar(Scalar.U8)), anon_bytes, span)
                let sub_bytes = try builder.pop_value(span)
                builder.emit_value(Operation.Ext(ExtOp.make(3u8, anon_text, sub_bytes.slot)), anon_text, span)
                return
            }
            if builder.types.slice_element_of(base.value_type).is_none() {
                let array_opt = if let present((arr, place_access)) = builder.types.array_place(base.value_type), let PointerAccess.Mut = place_access { present((arr, true, true)) }
                    else if let present((arr, place_access)) = builder.types.array_place(base.value_type), let PointerAccess.Read = place_access { present((arr, true, false)) }
                    else if let present(arr) = builder.types.array_of(base.value_type) { present((arr, false, false)) }
                    else { none }
                if let present((arr, is_place, writable)) = array_opt {
                    let addr = if is_place { base } else {
                        try builder.address(base, span)
                        try builder.pop_value(span)
                    }
                    if arr.element.is(Scalar.U8) {
                        let ptr_ty = builder.types.thin_pointer(nylon_types.ThinPointer(if writable { nylon_types.PointerAccess.Mut } else { nylon_types.PointerAccess.Read }, Pointee.Scalar(Scalar.U8)))
                        let view_ty = builder.types.backing_byte_view(SliceBacking.Anonymous, writable)
                        builder.emit_value(Operation.Ext(ExtOp.make(3u8, ptr_ty, addr.slot)), ptr_ty, span)
                        let p_v = try builder.pop_value(span)
                        builder.emit(Operation.Integer(Scalar.Usize, arr.count as u128), Scalar.Usize, span)
                        let l_v = try builder.pop_value(span)
                        builder.emit_value(Operation.Ext(ExtOp.make(8u8, view_ty, p_v.slot, l_v.slot)), view_ty, span)
                        base = try builder.pop_value(span)
                    } else {
                        let ptr_ty = builder.types.thin_pointer(nylon_types.ThinPointer(nylon_types.PointerAccess.Read, Pointee.Scalar(arr.element)))
                        let slice_ty = builder.types.backing_view(SliceBacking.Anonymous, SliceElement.Scalar(arr.element))
                        builder.emit_value(Operation.Ext(ExtOp.make(3u8, ptr_ty, addr.slot)), ptr_ty, span)
                        let p_v = try builder.pop_value(span)
                        builder.emit(Operation.Integer(Scalar.Usize, arr.count as u128), Scalar.Usize, span)
                        let l_v = try builder.pop_value(span)
                        builder.emit_value(Operation.Ext(ExtOp.make(8u8, slice_ty, p_v.slot, l_v.slot)), slice_ty, span)
                        base = try builder.pop_value(span)
                    }
                } else if let present(acc) = builder.types.byte_slice_pointer_of(base.value_type) {
                    let writable_acc = if let nylon_types.PointerAccess.Mut = acc { true } else { false }
                    let view_ty = builder.types.backing_byte_view(SliceBacking.Anonymous, writable_acc)
                    builder.emit_value(Operation.Ext(ExtOp.make(3u8, view_ty, base.slot)), view_ty, span)
                    base = try builder.pop_value(span)
                } else if let present(list_id) = builder.types.product_or_place(base.value_type) {
                    let list_prod = read checked[list_id.module_index].products[list_id.index]
                    let fields = read list_prod.fields
                    if list_prod.name.as_slice() == b"List" && fields.len() == 4usize &&
                        fields[0usize].name.as_slice() == b"ptr" && fields[1usize].name.as_slice() == b"len" &&
                        fields[2usize].name.as_slice() == b"cap" && fields[3usize].name.as_slice() == b"a",
                        let present(fpt) = builder.types.field_pointer_of(fields[0usize].field_type),
                        let present(se) = SliceElement.from_pointee(fpt.pointee) {
                        let ptr_dt = try field_data_type(mut builder.types, fields[0usize].field_type, span)
                        let slice_ty = builder.types.backing_view(SliceBacking.Anonymous, se)
                        if builder.types.stored_type(base.value_type).is_present() {
                            builder.emit_value(Operation.LoadField(list_id, 0usize, base.slot), ptr_dt, span)
                            let p_v = try builder.pop_value(span)
                            builder.emit_value(Operation.LoadField(list_id, 1usize, base.slot), DataType.from_scalar(Scalar.Usize), span)
                            let l_v = try builder.pop_value(span)
                            builder.emit_value(Operation.Ext(ExtOp.make(8u8, slice_ty, p_v.slot, l_v.slot)), slice_ty, span)
                            base = try builder.pop_value(span)
                        } else if let present(r) = base.root {
                            let bp = try builder.read_value(base, span, false)
                            builder.emit_value(Operation.LoadField(list_id, 0usize, bp.slot), ptr_dt, span)
                            let p_v = try builder.pop_value(span)
                            builder.emit_value(Operation.LoadField(list_id, 1usize, bp.slot), DataType.from_scalar(Scalar.Usize), span)
                            let l_v = try builder.pop_value(span)
                            builder.emit_value(Operation.Ext(ExtOp.make(8u8, slice_ty, p_v.slot, l_v.slot)), slice_ty, span)
                            base = try builder.pop_value(span)
                        }
                    }
                }
            }
            let present(element) = builder.types.slice_element_of(base.value_type) else { throw LoweringError.Inconsistent(span) }
            builder.emit_value(Operation.SliceRange(base.slot, lower.slot, upper, inclusive, element), base.value_type, span)
        },
        _ => { throw LoweringError.Inconsistent(Span(0, 0, 0)) }
    }
}
