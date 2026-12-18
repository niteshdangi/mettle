import alloc.vec.{ List, with_capacity }
import nylon_foundation.Span
import nylon_types.{ DataType, EnumId, ObjectLayout, Pointee, PointerAccess, ProductId, ProductLayout, Scalar, SliceBacking }
import super.{ InvalidIr, Program, Violation, enumeration, is_owned, nominal_product, product }
import super.verification.operands.{ exclusive_byte_descriptor, has_byte_tail, lookup, verify_outcome, verify_payload }
import super.verification.call_verification.{ verify_callable }

pub parent fn verify_thin_pointer(read program: Program, pointer: nylon_types.ThinPointer, span: Span): Unit throws InvalidIr {
    match pointer.pointee {
        nylon_types.Pointee.Scalar(_) | nylon_types.Pointee.Array(_) => {},
        nylon_types.Pointee.Product(id) => {
            if nominal_product(program, id).is_none() { throw InvalidIr(Violation.Product, span) }
        },
        nylon_types.Pointee.Enumeration(id) => {
            if enumeration(program, id).is_none() { throw InvalidIr(Violation.Enumeration, span) }
        },
        nylon_types.Pointee.Store(id) => {
            if !program.types.contains(id) { throw InvalidIr(Violation.Operand, span) }
        },
        other => try verify_payload(program, other.optional_payload().or_panic(), span, true)
    }
}

pub parent fn verify_product_fields(read program: Program): Unit throws InvalidIr {
    for module_index in 0usize..program.modules.len() {
        for index in 0usize..program.modules[module_index].products.len() {
            let root = ProductId(module_index, index)
            let present(root_item) = nominal_product(program, root) else { continue }
            if exclusive_byte_descriptor(program.types, root_item) { continue }
            if root_item.byte_tail && (!root_item.copyable || root_item.destructor.is_present()) {
                throw InvalidIr(Violation.Ownership, root_item.span)
            }
            if let present(index) = root_item.region_field {
                if root_item.byte_tail || index >= root_item.fields.len() {
                    throw InvalidIr(Violation.Product, root_item.span)
                }
                if root_item.regional_slice(program.types, index).is_none() && !root_item.regional_text(program.types, index) {
                    let rfield = root_item.fields[index]
                    if let present((_, access)) = program.types.product_place(rfield) {
                        if let PointerAccess.Mut = access, root_item.copyable { throw InvalidIr(Violation.Ownership, root_item.span) }
                    } else if let present((_, access)) = program.types.scalar_place(rfield) {
                        if let PointerAccess.Mut = access, root_item.copyable { throw InvalidIr(Violation.Ownership, root_item.span) }
                    } else if program.types.pointer_of(rfield).is_present() || program.types.place_of(rfield).is_present() ||
                        program.types.byte_slice_pointer_of(rfield).is_present() || program.types.optional_payload_of(rfield).is_present() ||
                        program.types.erased_of(rfield).is_present() || program.types.region_product_of(rfield).is_present() ||
                        program.types.mutable_bytes_of(rfield).is_present() {
                    } else if let present(nested) = program.types.product_of(rfield) {
                        let present(inner) = nominal_product(program, nested) else {
                            throw InvalidIr(Violation.Product, root_item.span)
                        }
                        let erased_writer = !inner.copyable && !inner.byte_tail && inner.destructor.is_none() &&
                            inner.region_field.is_none() && inner.fields.len() == 2usize &&
                            (if let present(pointer) = program.types.pointer_of(inner.fields[0usize]) { pointer.is(nylon_types.ThinPointer(nylon_types.PointerAccess.Mut, nylon_types.Pointee.Scalar(Scalar.U8))) } else { false }) &&
                            program.types.callable_of(inner.fields[1usize]).is_present()
                        if inner.region_field.is_none() && (!erased_writer || root_item.copyable) {
                            throw InvalidIr(Violation.Product, root_item.span)
                        }
                    } else {
                        throw InvalidIr(Violation.Product, root_item.span)
                    }
                }
            }
            if root_item.byte_tail {
                if !root_item.fields.is_empty() { throw InvalidIr(Violation.Product, root_item.span) }
                continue
            }
            if let present(destructor) = root_item.destructor {
                let present(destructor_fn) = lookup(program, destructor) else { throw InvalidIr(Violation.Ownership, root_item.span) }
                if destructor_fn.blocks.is_empty() || root_item.copyable || destructor_fn.c_symbol.is_present() || destructor_fn.track_caller || destructor_fn.result_source.is_present() || destructor_fn.unsafe_call ||
                    destructor_fn.error.is_present() || !destructor_fn.result.is_scalar(Scalar.Unit) || destructor_fn.parameters.len() != 1usize ||
                    !(if let present(id) = program.types.mut_product_place(destructor_fn.parameters[0usize]) { id.is(root) } else { false }) {
                    throw InvalidIr(Violation.Ownership, root_item.span)
                }
            }
            var mutable_regional = false
            for index in 0usize..root_item.fields.len() {
                if let present(id) = program.types.mut_product_place(root_item.fields[index]), root_item.region_field.is_present() {
                    if root_item.copyable || has_byte_tail(program, id) { throw InvalidIr(Violation.Ownership, root_item.span) }
                    mutable_regional = true
                }
                if let present(element) = root_item.regional_slice(program.types, index) {
                    if let nylon_types.SliceElement.Product(id) = element, product(program, id).is_none() {
                        throw InvalidIr(Violation.Product, root_item.span)
                    }
                    continue
                }
                let field = root_item.fields[index]
                if root_item.copyable && is_owned(program, field) { throw InvalidIr(Violation.Ownership, root_item.span) }
                if let present((pointee, access)) = program.types.place_of(field) {
                    match pointee {
                        Pointee.Scalar(_) => {},
                        Pointee.Enumeration(id) => {
                            if let PointerAccess.Mut = access { throw InvalidIr(Violation.Product, root_item.span) }
                            if enumeration(program, id).is_none() { throw InvalidIr(Violation.Enumeration, root_item.span) }
                        },
                        Pointee.Product(target) => {
                            if nominal_product(program, target).is_none() { throw InvalidIr(Violation.Product, root_item.span) }
                        },
                        _ => { throw InvalidIr(Violation.Product, root_item.span) }
                    }
                    continue
                }
                if let present(pointer) = program.types.pointer_of(field) {
                    if module_index == 0usize { try verify_thin_pointer(program, pointer, root_item.span) }
                    continue
                }
                if field.is_scalar(Scalar.Never) { throw InvalidIr(Violation.Product, root_item.span) }
                if program.types.is_ordering(field) || program.types.read_atomic_of(field).is_present() {
                    throw InvalidIr(Violation.Product, root_item.span)
                }
                if program.types.byte_slice_pointer_of(field).is_present() { continue }
                if let present(id) = program.types.enumeration_of(field) {
                    if enumeration(program, id).is_none() { throw InvalidIr(Violation.Enumeration, root_item.span) }
                } else if let present(target) = program.types.product_of(field) {
                    let present(inner) = nominal_product(program, target) else {
                        throw InvalidIr(Violation.Product, root_item.span)
                    }
                    if inner.byte_tail || (inner.region_field.is_present() && root_item.region_field.is_none()) {
                        throw InvalidIr(Violation.Product, root_item.span)
                    }
                    if root_item.copyable && !inner.copyable { throw InvalidIr(Violation.Ownership, root_item.span) }
                } else if program.types.is_raw_byte_pointer(field) || program.types.optional_cell_of(field).is_present() {
                    throw InvalidIr(Violation.Product, root_item.span)
                } else if let present(target) = program.types.read_byte_product_of(field) {
                    if !has_byte_tail(program, target) { throw InvalidIr(Violation.Product, root_item.span) }
                } else if let present(id) = program.types.callable_of(field) {
                    try verify_callable(program, id, root_item.span)
                } else if let present(shape) = program.types.erased_of(field) {
                    if shape >= program.erased.len() { throw InvalidIr(Violation.Product, root_item.span) }
                } else if program.types.array_of(field).is_present() {
                } else if let present(payload) = program.types.optional_payload_of(field) {
                    try verify_payload(program, payload, root_item.span, !root_item.copyable)
                } else if let present(outcome) = program.types.outcome_of(field) {
                    try verify_outcome(program, outcome, root_item.span)
                } else if let present(backing) = program.types.text_backing_of(field) {
                    if let SliceBacking.Temporary(_) = backing { throw InvalidIr(Violation.Product, root_item.span) }
                } else if program.types.tracked_slice_of(field).is_present() || program.types.mutable_bytes_of(field).is_present() {
                } else if let present((target, _)) = program.types.region_product_of(field) {
                    if nominal_product(program, target).is_none() { throw InvalidIr(Violation.Product, root_item.span) }
                } else if program.types.exclusive_byte_descriptor_of(field).is_present() {
                    throw InvalidIr(Violation.Product, root_item.span)
                } else if let DataType.Store(id) = field {
                    if !program.types.contains(id) { throw InvalidIr(Violation.Product, root_item.span) }
                    if nylon_types.store.layout.object_layout(program.types, id).is_none() {
                        throw InvalidIr(Violation.Product, root_item.span)
                    }
                    if root_item.copyable && !program.types.is_copy(id) {
                        throw InvalidIr(Violation.Ownership, root_item.span)
                    }
                } else {
                    throw InvalidIr(Violation.Product, root_item.span)
                }
            }
            if root_item.region_field.is_present() && root_item.destructor.is_present() && !mutable_regional {
                throw InvalidIr(Violation.Ownership, root_item.span)
            }
        }
    }
}

fn layout_node(read program: Program, field: DataType): (usize, usize)? {
    let payload = if let present(payload) = program.types.optional_payload_of(field) { program.types.copy_value_type(payload) } else { field }
    if let present(id) = program.types.product_of(payload) {
        return if id.module_index < program.modules.len() && id.index < program.modules[id.module_index].products.len() {
            present((id.module_index, id.index))
        } else { none }
    }
    if let present(id) = program.types.enumeration_of(payload) {
        return if id.module_index >= program.modules.len() || id.index >= program.modules[id.module_index].enumerations.len() {
            none
        } else { present((id.module_index, program.modules[id.module_index].products.len() + id.index)) }
    }
    if let present((id, _)) = program.types.region_product_of(payload) {
        return if id.module_index < program.modules.len() && id.index < program.modules[id.module_index].products.len() {
            present((id.module_index, id.index))
        } else { none }
    }
    if let present((id, _)) = program.types.exclusive_byte_descriptor_of(payload) {
        return if id.module_index < program.modules.len() && id.index < program.modules[id.module_index].products.len() {
            present((id.module_index, id.index))
        } else { none }
    }
    none
}

pub parent copy type LayoutFacts {
    pub parent object: ObjectLayout
    pub parent address_only: bool
    plain_storage: bool
}

pub parent fn verify_value_storage(read program: Program, read layouts: List<List<LayoutFacts?>>,
    value: DataType, span: Span): Unit throws InvalidIr {
    if let present((id, access)) = program.types.optional_cell_of(value) {
        if nominal_product(program, id).is_none() { throw InvalidIr(Violation.Product, span) }
        if let PointerAccess.Read = access, !is_owned(program, program.types.product_data(id)) {
            throw InvalidIr(Violation.Ownership, span)
        }
        if has_byte_tail(program, id) { return }
        let present(layout) = layouts[id.module_index][id.index] else { throw InvalidIr(Violation.Product, span) }
        if layout.address_only || layout.object.tagged_optional().is_none() { throw InvalidIr(Violation.Product, span) }
        return
    }
    if let present(outcome) = program.types.outcome_of(value) {
        try verify_value_storage(program, layouts, program.types.effect_value_type(outcome.ok), span)
        try verify_value_storage(program, layouts, program.types.effect_value_type(outcome.err), span)
        return
    }
    if let present((owner, slot)) = layout_node(program, value),
        let present(layout) = layouts[owner][slot], layout.address_only {
        if program.types.product_of(value).is_present() || program.types.enumeration_of(value).is_present() ||
            program.types.region_product_of(value).is_present() ||
            program.types.optional_payload_of(value).is_present(), layout.plain_storage { return }
        throw InvalidIr(Violation.Product, span)
    }
}

fn field_object_layout(read program: Program, read layouts: List<List<LayoutFacts?>>,
    field: DataType, span: Span): (ObjectLayout, bool) throws InvalidIr {
    if let present(outcome) = program.types.outcome_of(field) {
        let (ok, ok_addr) = try field_object_layout(program, layouts, program.types.effect_value_type(outcome.ok), span)
        let (err, err_addr) = try field_object_layout(program, layouts, program.types.effect_value_type(outcome.err), span)
        let present(storage) = ok.tagged_outcome(err) else { throw InvalidIr(Violation.Product, span) }
        return (storage, ok_addr || err_addr)
    }
    let opt_payload = program.types.optional_payload_of(field)
    let payload = if let present(p) = opt_payload { program.types.copy_value_type(p) } else { field }
    var address_only = false
    let place_layout = if let present((pointee, _)) = program.types.place_of(payload) {
        let tail = if let Pointee.Product(id) = pointee { has_byte_tail(program, id) } else { false }
        present(if tail { ObjectLayout(16u64, 8u64) } else { ObjectLayout(8u64, 8u64) })
    } else if program.types.is_thin_pointer(payload) { present(ObjectLayout(8u64, 8u64)) } else { none }
    let layout = if let present(found) = place_layout { found } else if let present(scalar) = payload.scalar() { scalar.hosted_layout() } else if let present(id) = program.types.product_of(payload) {
        if has_byte_tail(program, id) { ObjectLayout(16u64, 8u64) }
        else {
            let present((owner, slot)) = layout_node(program, payload) else { throw InvalidIr(Violation.Product, span) }
            let present(layout) = layouts[owner][slot] else { throw InvalidIr(Violation.Product, span) }
            address_only = layout.address_only
            layout.object
        }
    } else if program.types.enumeration_of(payload).is_present() {
        let present((owner, slot)) = layout_node(program, payload) else { throw InvalidIr(Violation.Product, span) }
        let present(layout) = layouts[owner][slot] else { throw InvalidIr(Violation.Product, span) }
        address_only = layout.address_only
        layout.object
    } else if let present(array) = program.types.array_of(payload) {
        let present(layout) = array.hosted_layout() else { throw InvalidIr(Violation.Product, span) }
        address_only = true
        layout
    } else if program.types.text_backing_of(payload).is_present() || program.types.tracked_slice_of(payload).is_present() || program.types.mutable_bytes_of(payload).is_present() {
        ObjectLayout(16u64, 8u64)
    } else if let present((id, _)) = program.types.region_product_of(payload) {
        if has_byte_tail(program, id) { ObjectLayout(16u64, 8u64) }
        else {
            let present((owner, slot)) = layout_node(program, payload) else { throw InvalidIr(Violation.Product, span) }
            let present(layout) = layouts[owner][slot] else { throw InvalidIr(Violation.Product, span) }
            address_only = layout.address_only
            layout.object
        }
    } else if let present((id, _)) = program.types.exclusive_byte_descriptor_of(payload) {
        if has_byte_tail(program, id) { ObjectLayout(16u64, 8u64) }
        else {
            let present((owner, slot)) = layout_node(program, payload) else { throw InvalidIr(Violation.Product, span) }
            let present(layout) = layouts[owner][slot] else { throw InvalidIr(Violation.Product, span) }
            address_only = layout.address_only
            layout.object
        }
    } else if let DataType.Store(id) = payload {
        let present(stored) = nylon_types.store.layout.object_layout(program.types, id) else {
            throw InvalidIr(Violation.Product, span)
        }
        ObjectLayout(stored.size, stored.alignment)
    } else {
        let present((owner, slot)) = layout_node(program, payload) else { throw InvalidIr(Violation.Product, span) }
        let present(layout) = layouts[owner][slot] else { throw InvalidIr(Violation.Product, span) }
        address_only = layout.address_only
        layout.object
    }
    let present(storage) = (if opt_payload.is_present() { layout.tagged_optional() } else { present(layout) }) else {
        throw InvalidIr(Violation.Product, span)
    }
    (storage, address_only)
}

fn append_field_layout(read program: Program, read layouts: List<List<LayoutFacts?>>, mut result: ProductLayout,
    field: DataType, span: Span): bool throws InvalidIr {
    let (storage, address_only) = try field_object_layout(program, layouts, field, span)
    let present(_) = result.append(storage) else { throw InvalidIr(Violation.Product, span) }
    address_only
}

pub parent fn verify_layouts(read program: Program): List<List<LayoutFacts?>> throws InvalidIr {
    var status = List<List<u8>>()
    var layouts = List<List<LayoutFacts?>>()
    for module_ir in program.modules.as_slice() {
        let count = module_ir.products.len() + module_ir.enumerations.len()
        var entries = List<u8>()
        entries.resize(count, 0u8)
        status.push(take entries)
        var sizes = with_capacity<LayoutFacts?>(count)
        for _ in 0usize..count { sizes.push(none) }
        layouts.push(take sizes)
    }
    var work = List<(usize, usize, bool)>()
    for owner in 0usize..program.modules.len() {
        let count = status[owner].len()
        for slot in 0usize..count {
            work.push((owner, slot, false))
            while let present((module_index, index, finish)) = work.pop() {
                if status[module_index][index] == 2u8 { continue }
                let products = program.modules[module_index].products.len()
                if index < products {
                    let present(item) = nominal_product(program, ProductId(module_index, index)) else {
                        status[module_index][index] = 2u8
                        continue
                    }
                    if item.byte_tail {
                        status[module_index][index] = 2u8
                        continue
                    }
                    if finish {
                        var result = ProductLayout.new()
                        var address_only = false
                        var plain_storage = true
                        for field in item.fields.as_slice() {
                            address_only = (try append_field_layout(program, layouts, mut result, field, item.span)) || address_only
                            if plain_storage {
                                plain_storage = if field.scalar().is_present() { true }
                                    else if let present(child) = program.types.product_of(field) {
                                        if let present(layout) = layouts[child.module_index][child.index] {
                                            layout.plain_storage
                                        } else { false }
                                    } else { plain_field(program, layouts, field) }
                            }
                        }
                        layouts[module_index][index] = present(LayoutFacts(result.finish(), address_only, plain_storage))
                    } else {
                        if status[module_index][index] == 1u8 { throw InvalidIr(Violation.Product, item.span) }
                        status[module_index][index] = 1u8
                        work.push((module_index, index, true))
                        for field in item.fields.as_slice() {
                            if let present(outcome) = program.types.outcome_of(field) {
                                if let present((child, field_slot)) = layout_node(program, program.types.effect_value_type(outcome.ok)) { work.push((child, field_slot, false)) }
                                if let present((child, field_slot)) = layout_node(program, program.types.effect_value_type(outcome.err)) { work.push((child, field_slot, false)) }
                            } else if let present((child, field_slot)) = layout_node(program, field) { work.push((child, field_slot, false)) }
                        }
                        continue
                    }
                } else {
                    let present(item) = enumeration(program, EnumId(module_index, index - products)) else {
                        status[module_index][index] = 2u8
                        continue
                    }
                    if item.variants.is_empty() {
                        layouts[module_index][index] = present(LayoutFacts(item.representation.hosted_layout(), false, false))
                    } else if finish {
                        var payload_size = 0u64
                        var payload_align = 1u64
                        var address_only = false
                        var plain_storage = true
                        for variant in item.variants.as_slice() {
                            var variant_layout = ProductLayout.new()
                            for field in variant.types.as_slice() {
                                address_only = (try append_field_layout(program, layouts, mut variant_layout, field, item.span)) || address_only
                                plain_storage = plain_storage && (field.scalar().is_present() || plain_field(program, layouts, field))
                            }
                            let finished = variant_layout.finish()
                            if finished.size > payload_size { payload_size = finished.size }
                            if finished.alignment > payload_align { payload_align = finished.alignment }
                        }
                        var result = ProductLayout.new()
                        let present(_) = result.append(item.representation.hosted_layout()) else { throw InvalidIr(Violation.Product, item.span) }
                        let present(_) = result.append(ObjectLayout(payload_size, payload_align)) else { throw InvalidIr(Violation.Product, item.span) }
                        layouts[module_index][index] = present(LayoutFacts(result.finish(), address_only, plain_storage))
                    } else {
                        if status[module_index][index] == 1u8 { throw InvalidIr(Violation.Enumeration, item.span) }
                        status[module_index][index] = 1u8
                        work.push((module_index, index, true))
                        for variant in item.variants.as_slice() {
                            for field in variant.types.as_slice() {
                                if let present(outcome) = program.types.outcome_of(field) {
                                    if let present((child, field_slot)) = layout_node(program, program.types.effect_value_type(outcome.ok)) { work.push((child, field_slot, false)) }
                                    if let present((child, field_slot)) = layout_node(program, program.types.effect_value_type(outcome.err)) { work.push((child, field_slot, false)) }
                                } else if let present((child, field_slot)) = layout_node(program, field) { work.push((child, field_slot, false)) }
                            }
                        }
                        continue
                    }
                }
                status[module_index][index] = 2u8
            }
        }
    }
    take layouts
}

// Arrays, and products or enumerations built only from scalars and such values, can live in SSA
// values even when their layout is address-only.
fn plain_field(read program: Program, read layouts: List<List<LayoutFacts?>>, field: DataType): bool {
    if let present(payload) = program.types.optional_payload_of(field) {
        return plain_field(program, layouts, program.types.copy_value_type(payload))
    }
    if let present(outcome) = program.types.outcome_of(field) {
        let ok = program.types.effect_value_type(outcome.ok)
        let err = program.types.effect_value_type(outcome.err)
        let ok_plain = ok.scalar().is_present() || plain_field(program, layouts, ok)
        let err_plain = err.scalar().is_present() || plain_field(program, layouts, err)
        return ok_plain && err_plain
    }
    if field.scalar().is_present() { return true }
    if program.types.array_of(field).is_present() { return true }
    // Borrowed views and raw pointers are plain bits: copying them copies no owner.
    if program.types.text_backing_of(field).is_present() || program.types.tracked_slice_of(field).is_present() { return true }
    if program.types.is_thin_pointer(field) || program.types.place_of(field).is_present() { return true }
    if let present((_, _)) = program.types.region_product_of(field), let present((owner, slot)) = layout_node(program, field) {
        return if let present(layout) = layouts[owner][slot] { layout.plain_storage } else { false }
    }
    if let present(child) = program.types.product_of(field) {
        return if let present(layout) = layouts[child.module_index][child.index] { layout.plain_storage } else { false }
    }
    if program.types.enumeration_of(field).is_present(), let present((owner, slot)) = layout_node(program, field) {
        return if let present(layout) = layouts[owner][slot] { layout.plain_storage } else { false }
    }
    false
}

pub parent fn valid_character(bits: u128): bool {
    bits <= 0x10ffffu128 && (bits < 0xd800u128 || bits > 0xdfffu128)
}
