import alloc.vec.{ List, with_capacity }
import alloc.hash_map.{ Map, Set }
import nylon_foundation.Span
import nylon_frontend.{ Binding, BodyFacts, CheckedModule, SourceFile, SourceModule, source_file }
import nylon_frontend as frontend
import nylon_ir.{ Assembly, ExtOp, Operation, StaticId }
import nylon_syntax.{ NodeId, NodeKind, Parsed }
import nylon_types.{ DataType, Pointee, PointerAccess, ProductId, Scalar }
import super.{ Builder, LocalEvent, LoweringError, Operator, UnsupportedReason, Value, Work, address_value, child, eval_simple_index, optional_operator, owns_value, parameter_value, value_type }
import super.patterns.{ field_data_type }
import super.unions.{ is_union, union_place }
import place_projection.{ place_work_project }
import raw_places.{ place_work_assembly, place_work_byte_pointer }
import slice_places.{ place_work_slice_index, place_work_slice_range }
import nylon_ir.{ Comparison }
import nylon_types.{ SliceBacking, SliceElement }
import super.{ lower_list_index }

internal module place_projection;
internal module slice_places;
internal module raw_places;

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
            if item.kind.is(NodeKind.Unary) && is_base, let present(Operator.Mut) = optional_operator(source, item) {
                return false
            }
        } else if item.kind.is(NodeKind.Field) && is_base, let present(fact) = expressions.expression(NodeId(parent as u32)),
            let present(Binding.Project(_, _) | Binding.ProjectPlace(_, _) | Binding.LoadField(_, _) | Binding.TakeProductField(_, _, _, _)) = fact.binding {
            projected = true
        } else if item.kind.is(NodeKind.PatternTuple) || item.kind.is(NodeKind.PatternVariant) ||
            item.kind.is(NodeKind.PatternProduct) || item.kind.is(NodeKind.PatternField) {
            previous = parent
            parent = parents[previous - first]
            continue
        } else if item.kind.is(NodeKind.Binding) && is_base, let present(op) = optional_operator(source, item) {
            return op.is(Operator.Let)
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
                    let present((_, member, _, _)) = steps.pop() else { throw LoweringError.Unsupported(item.span, UnsupportedReason.StoragePlaceSteps) }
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
                    let present((_, member, _, _)) = steps.pop() else { throw LoweringError.Unsupported(item.span, UnsupportedReason.StoragePlaceSteps) }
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
                    let present((_, member, _, _)) = steps.pop() else { throw LoweringError.Unsupported(item.span, UnsupportedReason.StoragePlaceSteps) }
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
            present(Binding.StaticAggregate(index)) => {
                let present(value) = value_type(mut builder.types, fact) else { throw LoweringError.Inconsistent(item.span) }
                let present(place) = if writable { builder.types.as_place(value) } else { builder.types.as_read_place(value) } else { throw LoweringError.Inconsistent(item.span) }
                builder.emit_value(Operation.StaticAddress(StaticId(index)), place, item.span)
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
                if let present((element, count)) = super.indexing.stored_array_parts(builder.types, base_place.value_type) {
                    break try super.indexing.stored_array_index(mut builder, checked, base_place, idx_val, element, count, writable, item.span)
                }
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
        Work.Project(id) => { try place_work_project(mut builder, parsed, expressions, checked, id) },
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
        Work.SliceIndex(span, writable) => { try place_work_slice_index(mut builder, checked, span, writable) },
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
            if let present((element, count)) = super.indexing.stored_array_parts(builder.types, base.value_type) {
                let place = try super.indexing.stored_array_index(mut builder, checked, base, subscript, element, count, !load, at)
                if load {
                    let value = try builder.load(place, at)
                    builder.values.push(value)
                } else { builder.values.push(place) }
                return
            }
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
        Work.Assembly(id) => { try place_work_assembly(mut builder, source, parsed, expressions, checked, id) },
        Work.BytePointer(id) => { try place_work_byte_pointer(mut builder, source, parsed, expressions, checked, signature, id) },
        Work.SliceRange(has_lower, has_upper, inclusive, base_last, span) => { try place_work_slice_range(mut builder, checked, has_lower, has_upper, inclusive, base_last, span) },
        _ => { throw LoweringError.Inconsistent(builder.current_span()) }
    }
}
