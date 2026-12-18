import alloc.vec.{ List }
import alloc.hash_map.{ Map }
import nylon_foundation.Span
import nylon_frontend.{ Binding, BodyFacts, CheckedModule, SourceFile }
import nylon_frontend as frontend
import nylon_ir.{ ExtOp, Operation }
import nylon_syntax.{ NodeId, NodeKind, Parsed }
import nylon_types.{ DataType, Pointee, PointerAccess, ProductId, Scalar, SliceBacking, SliceElement }
import super.super.{ Builder, LoweringError, child, owns_value, value_type }
import super.super.lower_list_index
import super.super.patterns.{ field_data_type, split_owned_product }
import super.super.unions.{ is_union, union_load }
import super.{ lower_read_slice_element, storage_place, writable_slice_element }

pub parent fn place_work_project<region r>(mut builder: Builder<region r>, read parsed: Parsed, read expressions: BodyFacts, read checked: List<CheckedModule>, id: NodeId): Unit throws LoweringError {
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
}

pub parent fn place_work_static_array_index<region r>(mut builder: Builder<region r>, read parsed: Parsed, read expressions: BodyFacts, read arrays: Map<usize, usize>, id: NodeId, target: usize): Unit throws LoweringError {
    let at = parsed.nodes[id.index as usize].span
    let index = try builder.pop_value(at)
    let present(fact) = expressions.expression(id) else { throw LoweringError.Inconsistent(at) }
    let present(element) = fact.scalar else { throw LoweringError.Inconsistent(at) }
    let present(array) = arrays.get(target) else { throw LoweringError.Inconsistent(at) }
    builder.emit(Operation.StaticArrayIndex(*array, index.slot, try index.scalar(at)), element, at)
}

pub parent fn place_work_static_array_view<region r>(mut builder: Builder<region r>, read checked: List<CheckedModule>, read arrays: Map<usize, usize>, target: usize, span: Span): Unit throws LoweringError {
    let present(array) = arrays.get(target) else { throw LoweringError.Inconsistent(span) }
    let el = checked[0usize].constant_arrays[*array].element
    let view_ty = if el.is(Scalar.U8) { builder.types.tracked_slice(SliceElement.Byte, SliceBacking.Static) }
        else { builder.types.tracked_slice(SliceElement.Scalar(el), SliceBacking.Static) }
    builder.emit_value(Operation.StaticArrayView(*array), view_ty, span)
}

pub parent fn place_work_array_index<region r>(mut builder: Builder<region r>, read source: SourceFile, read parsed: Parsed, read expressions: BodyFacts, read checked: List<CheckedModule>, read signature: frontend.Function, id: NodeId, load: bool): Unit throws LoweringError {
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
}

pub parent fn place_work_list_index<region r>(mut builder: Builder<region r>, read source: SourceFile, read parsed: Parsed, read expressions: BodyFacts, read checked: List<CheckedModule>, read signature: frontend.Function, product: ProductId, id: NodeId, base_id: NodeId, is_place: bool, span: Span): Unit throws LoweringError {
    try lower_list_index(mut builder, source, parsed, checked, expressions, signature, product, id, base_id, is_place, span)
}
