import nylon_foundation.Span
import alloc.hash_map.{ Map, Set }
import alloc.vec.{ List }
import nylon_types.{ CopyPayload, DataType, EffectPayload, EnumId, OutcomeType, Pointee, PointerAccess, ProductId, Scalar, ScalarArray, SliceBacking, SliceElement, TypeIdentity }
import super.super.super.{ ArrayArgument, Block, Function, FunctionId, InvalidIr, Operation, Product, Program, Terminator, Violation, enumeration, is_owned, nominal_product, product }
import super.super.super.layout.{ LayoutFacts }
import super.super.call_verification.{ verify_call, verify_callable, verify_indirect }
import super.super.ext_ops.{ product_view }
import super.super.operands.{ compatible_operand, has_byte_tail, has_implementation, is_destructor, lookup, owned_root, read_backing, scoped_byte_view, verify_integer_operands, verify_outcome }
import super.super.pointer_types.{ supported_atomic_scalar }

pub parent fn verify_op_type_identity(read program: Program, id: FunctionId, span: Span, identity: TypeIdentity): DataType throws InvalidIr {
    let tid = identity.id()
    let valid = if !tid.is_unknown() && !program.types.contains(tid) {
        false
    } else if let present(id) = program.types.product_of(DataType.Store(tid)) {
        nominal_product(program, id).is_present()
    } else if let present(id) = program.types.enumeration_of(DataType.Store(tid)) {
        enumeration(program, id).is_present()
    } else if program.types.is_slice(tid) {
        let elem = DataType.Store(program.types.slice(tid).element)
        if let present(id) = program.types.product_of(elem) {
            nominal_product(program, id).is_present() && !has_byte_tail(program, id)
        } else if let present(id) = program.types.enumeration_of(elem) {
            enumeration(program, id).is_present()
        } else { true }
    } else { true }
    if !valid { throw InvalidIr(Violation.Operand, span) }
    DataType.from_scalar(Scalar.U64)
}

pub parent fn verify_op_enum_variant(read program: Program, span: Span, id: EnumId, bits: u128): DataType throws InvalidIr {
    let present(item) = enumeration(program, id) else { throw InvalidIr(Violation.Enumeration, span) }
    if item.variants.is_empty() {
        if !item.tags.contains(bits) { throw InvalidIr(Violation.Operand, span) }
    } else {
        if bits >= (item.variants.len() as u128) || !item.variants[bits as usize].types.is_empty() {
            throw InvalidIr(Violation.Operand, span)
        }
    }
    program.types.enumeration_data(id)
}

pub parent fn verify_op_construct_variant(read program: Program, read values: List<DataType>, span: Span, id: EnumId, variant: usize, read arguments: List<usize>): DataType throws InvalidIr {
    let present(item) = enumeration(program, id) else { throw InvalidIr(Violation.Enumeration, span) }
    if variant >= item.variants.len() { throw InvalidIr(Violation.Enumeration, span) }
    let fields = read item.variants[variant].types
    if arguments.len() != fields.len() { throw InvalidIr(Violation.ArgumentCount, span) }
    for index in 0usize..fields.len() {
        let argument = arguments[index]
        if argument >= values.len() || !compatible_operand(program, fields[index], values[argument]) {
            throw InvalidIr(Violation.Operand, span)
        }
    }
    program.types.enumeration_data(id)
}

pub parent fn verify_op_enum_test(read program: Program, read values: List<DataType>, span: Span, id: EnumId, bits: u128, operand: usize): DataType throws InvalidIr {
    let present(item) = enumeration(program, id) else { throw InvalidIr(Violation.Enumeration, span) }
    let tag_ok = if item.variants.is_empty() { item.tags.contains(bits) }
        else { item.tags.contains(bits) || bits < (item.variants.len() as u128) }
    if operand >= values.len() || !tag_ok ||
        !(values[operand].is(program.types.place(Pointee.Enumeration(id), PointerAccess.Read)) || compatible_operand(program, program.types.enumeration_data(id), values[operand])) {
        throw InvalidIr(Violation.Operand, span)
    }
    DataType.from_scalar(Scalar.Bool)
}

pub parent fn verify_op_static_array_view(read program: Program, span: Span, array: usize): DataType throws InvalidIr {
    if array >= program.static_arrays.len() || !program.static_arrays[array].static_storage {
        throw InvalidIr(Violation.Operand, span)
    }
    let el = program.static_arrays[array].element
    let element = if el.is(Scalar.U8) { SliceElement.Byte } else { SliceElement.Scalar(el) }
    let present(ty) = program.types.find_tracked_slice(element, SliceBacking.Static) else {
        throw InvalidIr(Violation.Operand, span)
    }
    ty
}

pub parent fn verify_op_slice_length(read program: Program, id: FunctionId, read values: List<DataType>, span: Span, operand: usize): DataType throws InvalidIr {
    if operand >= values.len() || program.types.temporary_site_of(values[operand]).is_present() {
        throw InvalidIr(Violation.Operand, span)
    }
    let ok = program.types.slice_element_of(values[operand]).is_present() || program.types.is_text_data(values[operand]) ||
        program.types.array_place(values[operand]).is_present() ||
        program.types.byte_slice_pointer_of(values[operand]).is_present() ||
        program.types.read_byte_product_of(values[operand]).is_present() ||
        (if let present(id) = product_view(program, values[operand]) { has_byte_tail(program, id) } else { false }) ||
        program.types.array_of(values[operand]).is_present()
    if !ok { throw InvalidIr(Violation.Operand, span) }
    DataType.from_scalar(Scalar.Usize)
}

pub parent fn verify_op_text_bytes(read program: Program, read values: List<DataType>, span: Span, operand: usize): DataType throws InvalidIr {
    if operand >= values.len() { throw InvalidIr(Violation.Operand, span) }
    if let present(backing) = program.types.text_backing_of(values[operand]) {
        let present(ty) = program.types.find_backing_view(backing, SliceElement.Byte) else {
            throw InvalidIr(Violation.Operand, span)
        }
        ty
    } else {
        let is_bytes = if let present((SliceElement.Byte, backing)) = program.types.tracked_slice_of(values[operand]) {
            match backing { SliceBacking.Anonymous | SliceBacking.Static => true, _ => false }
        } else { false }
        if program.types.read_byte_product_of(values[operand]).is_present() || is_bytes {
            let present(ty) = program.types.find_tracked_slice(SliceElement.Byte, SliceBacking.Anonymous) else {
                throw InvalidIr(Violation.Operand, span)
            }
            ty
        } else {
            throw InvalidIr(Violation.Operand, span)
        }
    }
}

pub parent fn verify_op_byte_parts(read program: Program, read values: List<DataType>, span: Span, id: ProductId, operand: usize): DataType throws InvalidIr {
    let present(item) = product(program, id) else { throw InvalidIr(Violation.Product, span) }
    if !item.copyable || operand >= values.len() || item.fields.len() != 2usize || !item.fields[1usize].is_scalar(Scalar.Usize) {
        throw InvalidIr(Violation.Operand, span)
    }
    let present(pointer) = program.types.pointer_of(item.fields[0usize]) else { throw InvalidIr(Violation.Operand, span) }
    let bsp_access = program.types.byte_slice_pointer_of(values[operand])
    let is_plain_bytes = if let present((SliceElement.Byte, backing)) = program.types.tracked_slice_of(values[operand]) {
        match backing { SliceBacking.Anonymous | SliceBacking.Static => true, _ => false }
    } else { false }
    let valid = match pointer.access {
        nylon_types.PointerAccess.Mut =>
            (if let present(acc) = bsp_access { if let PointerAccess.Mut = acc { true } else { false } } else { false }) ||
            program.types.mutable_bytes_of(values[operand]).is_present(),
        nylon_types.PointerAccess.Read =>
            bsp_access.is_present() ||
            (program.types.is_raw_byte_pointer(values[operand]) && program.types.raw_byte_pointer_product(values[operand]).is_none()) ||
            program.types.mutable_bytes_of(values[operand]).is_present() || is_plain_bytes
    }
    if !pointer.is_scalar_pointee(Scalar.U8) || !valid || program.types.temporary_site_of(values[operand]).is_present() {
        throw InvalidIr(Violation.Operand, span)
    }
    program.types.product_data(id)
}

pub parent fn verify_op_slice_index(read program: Program, id: FunctionId, read values: List<DataType>, span: Span, base: usize, index: usize, scalar: Scalar, element: DataType, writable: bool): DataType throws InvalidIr {
    if base >= values.len() || program.types.temporary_site_of(values[base]).is_present() ||
        index >= values.len() || !values[index].is_scalar(scalar) ||
        !(scalar.is(Scalar.I32) || scalar.is(Scalar.Usize)) {
        throw InvalidIr(Violation.Operand, span)
    }
    let expected = if let present(el) = program.types.slice_element_of(values[base]) { el }
        else if let present(id) = product_view(program, values[base]) {
            if !has_byte_tail(program, id) { throw InvalidIr(Violation.Operand, span) }
            DataType.from_scalar(Scalar.U8)
        }
        else if let present((arr, _)) = program.types.array_place(values[base]) { DataType.from_scalar(arr.element) }
        else if program.types.byte_slice_pointer_of(values[base]).is_present() { DataType.from_scalar(Scalar.U8) }
        else if program.types.read_byte_product_of(values[base]).is_present() { DataType.from_scalar(Scalar.U8) }
        else if let present(arr) = program.types.array_of(values[base]) { DataType.from_scalar(arr.element) }
        else { throw InvalidIr(Violation.Operand, span) }
    if !expected.is(element) {
        if writable || !program.types.borrowed_field(expected).is(element) { throw InvalidIr(Violation.Operand, span) }
        element
    } else if is_owned(program, expected) {
        throw InvalidIr(Violation.Ownership, span)
    } else if writable {
        if let present((arr, access)) = program.types.array_place(values[base]), let PointerAccess.Mut = access {
            program.types.place(Pointee.Scalar(arr.element), PointerAccess.Mut)
        } else if let present(acc) = program.types.byte_slice_pointer_of(values[base]), let PointerAccess.Mut = acc {
            program.types.place(Pointee.Scalar(Scalar.U8), PointerAccess.Mut)
        } else if program.types.mutable_bytes_of(values[base]).is_present() {
            program.types.place(Pointee.Scalar(Scalar.U8), PointerAccess.Mut)
        } else if program.types.tracked_slice_of(values[base]).is_present(), let present(place) = program.types.as_place(element) {
            // A writable element of a `mut [T]` slice (`mut xs: [T]`, `list.as_mut_slice()`).
            place
        } else { throw InvalidIr(Violation.Operand, span) }
    } else { expected }
}

pub parent fn verify_op_slice_range(read program: Program, id: FunctionId, read values: List<DataType>, mut live: Map<u32, usize>, span: Span, base: usize, lower: usize, upper: usize?, inclusive: bool, element: DataType): DataType throws InvalidIr {
    if base >= values.len() || lower >= values.len() || !values[lower].is_scalar(Scalar.Usize) ||
        (inclusive && upper.is_none()) {
        throw InvalidIr(Violation.Operand, span)
    }
    if let present(bound) = upper, bound >= values.len() || !values[bound].is_scalar(Scalar.Usize) {
        throw InvalidIr(Violation.Operand, span)
    }
    var arr_result: DataType? = none
    let expected = if let present(el) = program.types.slice_element_of(values[base]) { el }
        else if program.types.is_text_data(values[base]) { DataType.from_scalar(Scalar.U8) }
        else if let present(id) = product_view(program, values[base]) {
            if !has_byte_tail(program, id) { throw InvalidIr(Violation.Operand, span) }
            let present(anon_bytes) = program.types.find_tracked_slice(SliceElement.Byte, SliceBacking.Anonymous) else {
                throw InvalidIr(Violation.Operand, span)
            }
            arr_result = present(anon_bytes)
            DataType.from_scalar(Scalar.U8)
        }
        else if let present((arr, _)) = program.types.array_place(values[base]) {
            let el = if arr.element.is(Scalar.U8) { SliceElement.Byte } else { SliceElement.Scalar(arr.element) }
            let present(slice_ty) = program.types.find_tracked_slice(el, SliceBacking.Anonymous) else {
                throw InvalidIr(Violation.Operand, span)
            }
            arr_result = present(slice_ty)
            DataType.from_scalar(arr.element)
        }
        else if program.types.byte_slice_pointer_of(values[base]).is_present() { DataType.from_scalar(Scalar.U8) }
        else if program.types.read_byte_product_of(values[base]).is_present() { DataType.from_scalar(Scalar.U8) }
        else if let present(arr) = program.types.array_of(values[base]) {
            let el = if arr.element.is(Scalar.U8) { SliceElement.Byte } else { SliceElement.Scalar(arr.element) }
            let present(slice_ty) = program.types.find_tracked_slice(el, SliceBacking.Anonymous) else {
                throw InvalidIr(Violation.Operand, span)
            }
            arr_result = present(slice_ty)
            DataType.from_scalar(arr.element)
        }
        else { throw InvalidIr(Violation.Operand, span) }
    if !expected.is(element) { throw InvalidIr(Violation.Operand, span) }
    if let present(site) = program.types.temporary_site_of(values[base]) {
        if !element.is_scalar(Scalar.U8) { throw InvalidIr(Violation.Operand, span) }
        let present(slot) = live.remove(site) else { throw InvalidIr(Violation.Operand, span) }
        if slot != base { throw InvalidIr(Violation.Operand, span) }
    }
    let bv = values[base]
    arr_result.or(bv)
}

pub parent fn verify_op_stack_slice(read program: Program, read layouts: List<List<LayoutFacts?>>, mut array_sites: Set<u32>, read values: List<DataType>, span: Span, site: u32, element: ProductId, read operands: List<usize>): DataType throws InvalidIr {
    if let present(el_tid) = program.types.product_id_type(element) {
        if is_owned(program, DataType.Store(el_tid)) { throw InvalidIr(Violation.Ownership, span) }
    }
    let slot_site = site
    if !array_sites.insert(slot_site) || operands.is_empty() || product(program, element).is_none() {
        throw InvalidIr(Violation.Product, span)
    }
    let present(layout) = layouts[element.module_index][element.index] else { throw InvalidIr(Violation.Product, span) }
    if layout.address_only || !layout.object.array_fits(operands.len()) { throw InvalidIr(Violation.Product, span) }
    let elem_ty = program.types.product_data(element)
    for operand in operands.as_slice() {
        if operand >= values.len() || !values[operand].is(elem_ty) {
            throw InvalidIr(Violation.ArgumentType, span)
        }
    }
    let present(ty) = program.types.find_tracked_slice(SliceElement.Product(element), SliceBacking.Temporary(site)) else {
        throw InvalidIr(Violation.Product, span)
    }
    ty
}

pub parent fn verify_op_slice_literal(read program: Program, read values: List<DataType>, span: Span, element: SliceElement, read operands: List<usize>): DataType throws InvalidIr {
    let expected = program.types.slice_element_value_type(element)
    var seen_owned = Set<usize>()
    for operand in operands.as_slice() {
        if operand >= values.len() || !compatible_operand(program, expected, values[operand]) {
            throw InvalidIr(Violation.Operand, span)
        }
        if is_owned(program, values[operand]) {
            let copied0 = operand
            if !seen_owned.insert(copied0) { throw InvalidIr(Violation.Ownership, span) }
        }
    }
    let present(ty) = program.types.find_backing_view(SliceBacking.Anonymous, element) else {
        throw InvalidIr(Violation.Operand, span)
    }
    ty
}

pub parent fn verify_op_black_box(read program: Program, read values: List<DataType>, mut live: Map<u32, usize>, span: Span, ty: DataType, operand: usize): DataType throws InvalidIr {
    if operand >= values.len() || !values[operand].is(ty) {
        throw InvalidIr(Violation.Operand, span)
    }
    if ty.is_scalar(Scalar.Never) { throw InvalidIr(Violation.Operand, span) }
    if program.types.is_raw_byte_pointer(ty) || program.types.optional_cell_of(ty).is_present() {
        throw InvalidIr(Violation.Operand, span)
    }
    if let present(site) = program.types.temporary_site_of(ty), live.remove(site) != present(operand) {
        throw InvalidIr(Violation.Operand, span)
    }
    ty
}

pub parent fn verify_op_init_owned(read program: Program, read function: Function, constructed: ProductId?, read values: List<DataType>, span: Span, root: usize, value: usize): DataType throws InvalidIr {
    let ty = try owned_root(function, root, span)
    if value >= values.len() || !(compatible_operand(program, ty, values[value]) ||
        // A region struct's slot is declared as the struct; its constructed value also names the backing.
        if let present((built, _)) = program.types.region_product_of(values[value]),
            let present(declared) = program.types.product_of(ty) { declared.is(built) }
        else if let present((rebuilt, _)) = program.types.region_product_of(values[value]),
            let present((rooted, _)) = program.types.region_product_of(ty) { rooted.is(rebuilt) } else { false }) {
        throw InvalidIr(Violation.Ownership, span)
    }
    DataType.from_scalar(Scalar.Unit)
}

pub parent fn verify_op_borrow_owned(read program: Program, id: FunctionId, read function: Function, span: Span, root: usize, writable: bool): DataType throws InvalidIr {
    let ty = try owned_root(function, root, span)
    let place = if writable {
        if let present(p) = program.types.as_place(ty) { present(p) }
        else if let present((id, _)) = program.types.region_product_of(ty) { present(program.types.place(Pointee.Product(id), PointerAccess.Mut)) }
        else if program.types.product_of(ty).is_present() || program.types.enumeration_of(ty).is_present() || program.types.is_ordering(ty) || program.types.read_atomic_of(ty).is_present() || program.types.callable_of(ty).is_present() || program.types.erased_of(ty).is_present() || program.types.optional_cell_of(ty).is_present() || program.types.is_raw_byte_pointer(ty) || program.types.read_byte_product_of(ty).is_present() || program.types.is_text_data(ty) || program.types.tracked_slice_of(ty).is_present() || program.types.exclusive_byte_descriptor_of(ty).is_present() { none }
        else if let present(acc) = program.types.byte_slice_pointer_of(ty) {
            if let PointerAccess.Mut = acc { present(ty) } else { none }
        }
        else if program.types.optional_payload_of(ty).is_present() || program.types.outcome_of(ty).is_present() || program.types.mutable_bytes_of(ty).is_present() { present(ty) }
        else if let DataType.Store(_) = ty { present(ty) }
        else { none }
    } else {
        if let present(p) = program.types.as_read_place(ty) { present(p) }
        else if let present((id, _)) = program.types.region_product_of(ty) { present(program.types.place(Pointee.Product(id), PointerAccess.Read)) }
        else if program.types.product_of(ty).is_present() || program.types.enumeration_of(ty).is_present() || program.types.is_ordering(ty) || program.types.read_atomic_of(ty).is_present() || program.types.callable_of(ty).is_present() || program.types.erased_of(ty).is_present() || program.types.optional_cell_of(ty).is_present() || program.types.is_raw_byte_pointer(ty) || program.types.exclusive_byte_descriptor_of(ty).is_present() { none }
        else if program.types.byte_slice_pointer_of(ty).is_present() || program.types.is_text_data(ty) || program.types.is_byte_view_data(ty) || program.types.slice_of(ty).is_present() || program.types.is_receiver_borrow(ty) || program.types.optional_payload_of(ty).is_present() || program.types.outcome_of(ty).is_present() || program.types.mutable_bytes_of(ty).is_present() || (if let DataType.Store(_) = ty { true } else { false }) { present(ty) }
        else { none }
    }
    let present(result) = place else { throw InvalidIr(Violation.Ownership, span) }
    result
}

pub parent fn verify_op_split_owned(read program: Program, read function: Function, span: Span, id: ProductId, source: usize, read fields: List<usize?>): DataType throws InvalidIr {
    let present(item) = nominal_product(program, id) else { throw InvalidIr(Violation.Product, span) }
    if item.copyable || item.byte_tail || item.destructor.is_present() {
        throw InvalidIr(Violation.Ownership, span)
    }
    let source_type = try owned_root(function, source, span)
    let valid_source = if item.region_field.is_present() {
        if let present((product, _)) = program.types.region_product_of(source_type) { product.is(id) } else { false }
    } else { source_type.is(program.types.product_data(id)) }
    if !valid_source {
        throw InvalidIr(Violation.Ownership, span)
    }
    if fields.len() != item.fields.len() { throw InvalidIr(Violation.ArgumentCount, span) }
    var used = Set<usize>()
    let _ = used.insert(source)
    for index in 0usize..fields.len() {
        let field = item.fields[index]
        if is_owned(program, field) {
            let present(destination) = fields[index] else { throw InvalidIr(Violation.Ownership, span) }
            let seen_root = destination
            if !used.insert(seen_root) { throw InvalidIr(Violation.Ownership, span) }
            if !(try owned_root(function, destination, span)).is(field) {
                throw InvalidIr(Violation.Ownership, span)
            }
        } else if fields[index].is_present() { throw InvalidIr(Violation.Ownership, span) }
    }
    DataType.from_scalar(Scalar.Unit)
}

pub parent fn verify_op_store_optional_field(read program: Program, read values: List<DataType>, span: Span, id: ProductId, member: usize, place: usize, operand: usize?): DataType throws InvalidIr {
    let present(item) = product(program, id) else { throw InvalidIr(Violation.Product, span) }
    if place >= values.len() || member >= item.fields.len() || !values[place].is(program.types.place(Pointee.Product(id), PointerAccess.Mut)) {
        throw InvalidIr(Violation.Operand, span)
    }
    let present(payload) = program.types.optional_payload_of(item.fields[member]) else { throw InvalidIr(Violation.Operand, span) }
    if let present(value) = operand {
        if value >= values.len() || !values[value].is(program.types.copy_value_type(payload)) {
            throw InvalidIr(Violation.Operand, span)
        }
    }
    DataType.from_scalar(Scalar.Unit)
}

pub parent fn verify_op_borrow_optional_field(read program: Program, read values: List<DataType>, span: Span, id: ProductId, member: usize, place: usize): DataType throws InvalidIr {
    let present(item) = product(program, id) else { throw InvalidIr(Violation.Product, span) }
    if place >= values.len() || member >= item.fields.len() || !values[place].is(program.types.place(Pointee.Product(id), PointerAccess.Mut)) {
        throw InvalidIr(Violation.Operand, span)
    }
    let present(CopyPayload.Product(target)) = program.types.optional_payload_of(item.fields[member]) else {
        throw InvalidIr(Violation.Operand, span)
    }
    program.types.place(Pointee.Product(target), PointerAccess.Mut)
}

pub parent fn verify_op_construct_array(read program: Program, read values: List<DataType>, span: Span, array: ScalarArray, read operands: List<usize>): DataType throws InvalidIr {
    if array.hosted_layout().is_none() || operands.len() != array.count {
        throw InvalidIr(Violation.Operand, span)
    }
    for operand in operands.as_slice() {
        if operand >= values.len() || !values[operand].is_scalar(array.element) {
            throw InvalidIr(Violation.Operand, span)
        }
    }
    let present(res) = program.types.find_array_data(array) else { throw InvalidIr(Violation.Operand, span) }
    res
}

pub parent fn verify_op_integer_big_endian_bytes(read program: Program, read values: List<DataType>, span: Span, scalar: Scalar, operand: usize): DataType throws InvalidIr {
    let width = scalar.integer_width()
    if width == 0u32 || operand >= values.len() || !values[operand].is_scalar(scalar) {
        throw InvalidIr(Violation.Operand, span)
    }
    let present(res) = program.types.find_array_data(ScalarArray(Scalar.U8, (width / 8u32) as usize)) else {
        throw InvalidIr(Violation.Operand, span)
    }
    res
}

pub parent fn verify_op_byte_array_view(read program: Program, read values: List<DataType>, span: Span, site: u32, count: usize, operand: usize, writable: bool, descriptor: ProductId?): DataType throws InvalidIr {
    if operand >= values.len() { throw InvalidIr(Violation.Operand, span) }
    let present(stored) = program.types.stored_type(values[operand]) else {
        throw InvalidIr(Violation.Operand, span)
    }
    let present(array) = program.types.array_of(stored) else {
        throw InvalidIr(Violation.Operand, span)
    }
    if !array.element.is(Scalar.U8) || array.count != count { throw InvalidIr(Violation.Operand, span) }
    if writable && !values[operand].is(program.types.place(Pointee.Array(array), PointerAccess.Mut)) { throw InvalidIr(Violation.Operand, span) }
    try scoped_byte_view(program, descriptor, site, writable, span)
}

pub parent fn verify_op_replace_optional_cell(read program: Program, read function: Function, read values: List<DataType>, span: Span, payload: ProductId, pointer: usize, source: usize): DataType throws InvalidIr {
    if pointer >= values.len() || !values[pointer].is(program.types.optional_cell(payload, PointerAccess.Mut)) {
        throw InvalidIr(Violation.Operand, span)
    }
    let present(optional) = program.types.find_optional_data(CopyPayload.Product(payload)) else {
        throw InvalidIr(Violation.Ownership, span)
    }
    if !(try owned_root(function, source, span)).is(optional) { throw InvalidIr(Violation.Ownership, span) }
    DataType.from_scalar(Scalar.Unit)
}

pub parent fn verify_op_atomic_load(read program: Program, read values: List<DataType>, span: Span, address: usize, order: usize): DataType throws InvalidIr {
    if address >= values.len() || order >= values.len() || !program.types.is_ordering(values[order]) {
        throw InvalidIr(Violation.Operand, span)
    }
    if let present((sc, _)) = program.types.scalar_place(values[address]) {
        if !supported_atomic_scalar(sc) { throw InvalidIr(Violation.Operand, span) }
        DataType.from_scalar(sc)
    } else if let present(pointee) = program.types.read_atomic_of(values[address]) {
        program.types.thin_pointer(nylon_types.ThinPointer(nylon_types.PointerAccess.Mut, Pointee.Scalar(pointee)))
    } else { throw InvalidIr(Violation.Operand, span) }
}

pub parent fn verify_op_atomic_compare_exchange(read program: Program, read values: List<DataType>, span: Span, address: usize, expected: usize, desired: usize, success_order: usize, failure_order: usize): DataType throws InvalidIr {
    if address >= values.len() || expected >= values.len() || desired >= values.len() ||
        success_order >= values.len() || failure_order >= values.len() {
        throw InvalidIr(Violation.Operand, span)
    }
    if !program.types.is_ordering(values[success_order]) || !program.types.is_ordering(values[failure_order]) {
        throw InvalidIr(Violation.Operand, span)
    }
    if let present((sc, _)) = program.types.scalar_place(values[address]) {
            if !supported_atomic_scalar(sc) ||
                !values[expected].is_scalar(sc) || !values[desired].is_scalar(sc) {
                throw InvalidIr(Violation.Operand, span)
            }
            let payload = EffectPayload.Value(CopyPayload.Scalar(sc))
            let present(res) = program.types.find_outcome_data(OutcomeType(payload, payload)) else {
                throw InvalidIr(Violation.Operand, span)
            }
            res
        } else if let present(pointee) = program.types.read_atomic_of(values[address]) {
            let pointer = nylon_types.ThinPointer(nylon_types.PointerAccess.Mut, Pointee.Scalar(pointee))
            let ty = program.types.thin_pointer(pointer)
            if !values[expected].is(ty) || !values[desired].is(ty) {
                throw InvalidIr(Violation.Operand, span)
            }
            let payload = program.types.effect_thin_pointer(pointer)
            let present(res) = program.types.find_outcome_data(OutcomeType(payload, payload)) else {
                throw InvalidIr(Violation.Operand, span)
            }
            res
        } else { throw InvalidIr(Violation.Operand, span) }
}

pub parent fn verify_op_project_byte_tail(read program: Program, read values: List<DataType>, span: Span, id: ProductId, operand: usize): DataType throws InvalidIr {
    if !has_byte_tail(program, id) || operand >= values.len() {
        throw InvalidIr(Violation.Operand, span)
    }
    let ok = (if let present(found) = program.types.read_byte_product_of(values[operand]) { found.is(id) } else { false }) || program.types.is_byte_view_data(values[operand]) || program.types.is_text_data(values[operand]) ||
        program.types.byte_slice_pointer_of(values[operand]).is_present() ||
        if let present((p, _)) = program.types.product_place(values[operand]) { p.is(id) }
        else if let present(p) = program.types.product_of(values[operand]) { p.is(id) }
        else { program.types.mutable_bytes_of(values[operand]).is_present() }
    if !ok { throw InvalidIr(Violation.Operand, span) }
    let present(res) = program.types.find_tracked_slice(SliceElement.Byte, SliceBacking.Anonymous) else {
        throw InvalidIr(Violation.Operand, span)
    }
    res
}

pub parent fn verify_op_byte_slice_to_raw(read program: Program, read values: List<DataType>, span: Span, access: nylon_types.PointerAccess, operand: usize): DataType throws InvalidIr {
    if operand >= values.len() { throw InvalidIr(Violation.Operand, span) }
    let bsp = program.types.byte_slice_pointer_of(values[operand])
    let mut_bsp = if let present(acc) = bsp, let PointerAccess.Mut = acc { true } else { false }
    let allowed = if mut_bsp { true } else if bsp.is_present() {
        access as u32 == nylon_types.PointerAccess.Read as u32
    } else if program.types.mutable_bytes_of(values[operand]).is_present() {
        true
    } else {
        let other = values[operand]
        access as u32 == nylon_types.PointerAccess.Read as u32 &&
            (program.types.is_byte_view_data(other) || program.types.is_text_data(other) ||
                program.types.slice_of(other).is_present() || program.types.read_byte_product_of(other).is_present() ||
                program.types.is_raw_byte_pointer(other))
    }
    if !allowed { throw InvalidIr(Violation.Operand, span) }
    program.types.byte_slice_pointer(access)
}

pub parent fn verify_op_raw_to_byte_slice(read program: Program, id: FunctionId, read values: List<DataType>, span: Span, operand: usize): DataType throws InvalidIr {
    if operand >= values.len() { throw InvalidIr(Violation.Operand, span) }
    let ok = if program.types.byte_slice_pointer_of(values[operand]).is_present() { true }
        else if let present(id) = program.types.product_of(values[operand]) {
        if let present(item) = nominal_product(program, id) {
            item.copyable && item.fields.len() == 2usize &&
                (if let present(pointer) = program.types.pointer_of(item.fields[0usize]) { pointer.is_scalar_pointee(Scalar.U8) } else { false }) &&
                item.fields[1usize].is_scalar(Scalar.Usize)
        } else { false }
    } else { program.types.is_raw_byte_pointer(values[operand]) }
    if !ok { throw InvalidIr(Violation.Operand, span) }
    let present(res) = program.types.find_tracked_slice(SliceElement.Byte, SliceBacking.Anonymous) else {
        throw InvalidIr(Violation.Operand, span)
    }
    res
}

pub parent fn verify_op_byte_reborrow(read program: Program, read values: List<DataType>, span: Span, id: ProductId, operand: usize): DataType throws InvalidIr {
    if !has_byte_tail(program, id) || operand >= values.len() {
        throw InvalidIr(Violation.Operand, span)
    }
    let present(found) = program.types.raw_byte_pointer_product(values[operand]) else {
        throw InvalidIr(Violation.Operand, span)
    }
    if !found.is(id) { throw InvalidIr(Violation.Operand, span) }
    program.types.read_byte_product(id)
}

pub parent fn verify_op_project_storage(read program: Program, read values: List<DataType>, span: Span, id: ProductId, member: usize, operand: usize): DataType throws InvalidIr {
    let present(item) = nominal_product(program, id) else { throw InvalidIr(Violation.Product, span) }
    if operand >= values.len() || member >= item.fields.len() { throw InvalidIr(Violation.Operand, span) }
    let base = values[operand]
    let is_read = if let present(stored) = program.types.stored_type(base) {
        if !stored.is(program.types.product_data(id)) { throw InvalidIr(Violation.Operand, span) }
        program.types.is_read_place(base)
    } else if let present(pt) = program.types.pointer_of(base), let nylon_types.Pointee.Product(p) = pt.pointee, p.is(id) {
        if let nylon_types.PointerAccess.Read = pt.access { true } else { false }
    } else { throw InvalidIr(Violation.Operand, span) }
    let member_type = item.fields[member]
    let result = if is_read {
        if let present(place) = program.types.as_read_place(member_type) { present(place) }
        else if let present((p, _)) = program.types.region_product_of(member_type) { present(program.types.place(Pointee.Product(p), PointerAccess.Read)) }
        else if let present(CopyPayload.Product(p)) = program.types.optional_payload_of(member_type) { present(program.types.optional_cell(p, PointerAccess.Mut)) }
        else { none }
    } else {
        if let present(place) = program.types.as_place(member_type) { present(place) }
        else if let present((p, _)) = program.types.region_product_of(member_type) { present(program.types.place(Pointee.Product(p), PointerAccess.Mut)) }
        else if let present(CopyPayload.Product(p)) = program.types.optional_payload_of(member_type) { present(program.types.optional_cell(p, PointerAccess.Mut)) }
        else { none }
    }
    let present(place) = result else { throw InvalidIr(Violation.Operand, span) }
    place
}

pub parent fn verify_op_load_field(read program: Program, read values: List<DataType>, span: Span, id: ProductId, member: usize, operand: usize): DataType throws InvalidIr {
    let present(item) = nominal_product(program, id) else { throw InvalidIr(Violation.Product, span) }
    if operand >= values.len() || member >= item.fields.len() { throw InvalidIr(Violation.Operand, span) }
    let base_ok = if let present(stored) = program.types.stored_type(values[operand]) { stored.is(program.types.product_data(id)) }
        else if let present(pt) = program.types.pointer_of(values[operand]), let nylon_types.Pointee.Product(p) = pt.pointee { p.is(id) }
        else { false }
    if !base_ok { throw InvalidIr(Violation.Operand, span) }
    let field = item.fields[member]
    if let present(nested) = program.types.product_of(field),
        let present(inner) = nominal_product(program, nested), inner.region_field.is_present() {
        throw InvalidIr(Violation.Product, span)
    }
    if item.region_field.is_present(), let present(target) = program.types.mut_product_place(field) {
        if values[operand].is(program.types.place(Pointee.Product(id), PointerAccess.Mut)) { field }
        else { program.types.place(Pointee.Product(target), PointerAccess.Read) }
    } else if is_owned(program, field) {
        if let present(CopyPayload.Product(p)) = program.types.optional_payload_of(field) { program.types.optional_cell(p, PointerAccess.Mut) }
        else if let present(place) = program.types.as_place(field) { place }
        else { field }
    } else { field }
}

pub parent fn verify_op_arithmetic(read values: List<DataType>, span: Span, scalar: Scalar, left: usize, right: usize): DataType throws InvalidIr {
    if scalar.is_float() {
        if left >= values.len() || right >= values.len() ||
            !values[left].is_scalar(scalar) || !values[right].is_scalar(scalar) {
            throw InvalidIr(Violation.Operand, span)
        }
        DataType.from_scalar(scalar)
    } else {
        try verify_integer_operands(values, scalar, scalar, left, right, span)
    }
}

pub parent fn verify_op_bitwise(read values: List<DataType>, span: Span, scalar: Scalar, left: usize, right: usize): DataType throws InvalidIr {
    if scalar.is(Scalar.Bool) {
        if left >= values.len() || right >= values.len() ||
            !values[left].is_scalar(Scalar.Bool) || !values[right].is_scalar(Scalar.Bool) {
            throw InvalidIr(Violation.Operand, span)
        }
        DataType.from_scalar(Scalar.Bool)
    } else {
        try verify_integer_operands(values, scalar, scalar, left, right, span)
    }
}

pub parent fn verify_op_cast(read program: Program, id: FunctionId, read values: List<DataType>, span: Span, source: Scalar, target: Scalar, operand: usize): DataType throws InvalidIr {
    let enum_id: EnumId? = if operand < values.len() {
        program.types.enumeration_or_read_place(values[operand])
    } else { none }
    let valid_src = operand < values.len() && (values[operand].is(DataType.from_scalar(source)) ||
        (if let present(id) = enum_id, let present(item) = enumeration(program, id) {
            if item.variants.is_empty() {
                item.representation.tag().is_present() && item.representation.tag().or_panic().is(source)
            } else {
                source.integer_width() == 32u32
            }
        } else { false }))
    if !valid_src || !source.casts_to(target) {
        throw InvalidIr(Violation.Operand, span)
    }
    DataType.from_scalar(target)
}

pub parent fn verify_op_function_address(read program: Program, span: Span, target: FunctionId, contract: usize): DataType throws InvalidIr {
    let present(callee) = lookup(program, target) else { throw InvalidIr(Violation.CallTarget, span) }
    if !has_implementation(callee) || contract >= program.callables.len() ||
        callee.track_caller || is_destructor(program, target, callee) {
        throw InvalidIr(Violation.CallTarget, span)
    }
    try verify_callable(program, contract, span)
    let signature = read program.callables[contract]
    if signature.c_abi != callee.c_symbol.is_present() { throw InvalidIr(Violation.CallTarget, span) }
    if let present(symbol) = callee.c_symbol.as_view(), signature.c_unwind != symbol.unwind {
        throw InvalidIr(Violation.CallTarget, span)
    }
    if let present(symbol) = callee.c_symbol.as_view(), symbol.variadic { throw InvalidIr(Violation.CallTarget, span) }
    if callee.unsafe_call && !signature.unsafe_call {
        throw InvalidIr(Violation.CallTarget, span)
    }
    let effect_matches = match (callee.error, signature.error) {
        (none, none) => true,
        (present(actual), present(error)) => actual.is(program.types.copy_value_type(error)),
        _ => false
    }
    let result_matches = if let present(o) = signature.outcome {
        if let present(o_ty) = program.types.find_outcome_data(o) { callee.result.is(o_ty) } else { false }
    } else { callee.result.is(signature.result) }
    if !effect_matches || !result_matches || callee.parameters.len() != signature.parameters.len() {
        throw InvalidIr(Violation.CallTarget, span)
    }
    for index in 0usize..signature.parameters.len() {
        if !callee.parameters[index].is(signature.parameters[index]) {
            throw InvalidIr(Violation.CallTarget, span)
        }
    }
    program.types.callable_data(contract)
}

pub parent fn verify_op_indirect_call(read program: Program, read values: List<DataType>, span: Span, target: usize, contract: usize, read arguments: List<usize>, capturing: bool): DataType throws InvalidIr {
    let (result, effect) = try verify_indirect(program, values, target, contract, arguments, span)
    if capturing, let present(error) = effect {
        let present(ok_p) = program.types.effect_payload(result) else { throw InvalidIr(Violation.Effect, span) }
        let present(res) = program.types.find_outcome_data(OutcomeType(ok_p, error.as_effect())) else {
            throw InvalidIr(Violation.Effect, span)
        }
        res
    } else {
        if capturing || effect.is_present() { throw InvalidIr(Violation.Effect, span) }
        result
    }
}

pub parent fn verify_op_call_with_arrays(read program: Program, read layouts: List<List<LayoutFacts?>>, id: FunctionId, read block: Block, read values: List<DataType>, mut live: Map<u32, usize>, span: Span, target: FunctionId, read arguments: List<usize>, read arrays: List<ArrayArgument>): DataType throws InvalidIr {
    if arrays.is_empty() { throw InvalidIr(Violation.ArgumentCount, span) }
    let (result, error) = try verify_call(program, block, values, mut live, target, arguments, span, arrays)
    if error.is_present() || result.is_scalar(Scalar.Never) {
        throw InvalidIr(Violation.CallTarget, span)
    }
    for array in arrays.as_slice() {
        let id = array.element
        if id.module_index >= layouts.len() || id.index >= layouts[id.module_index].len() {
            throw InvalidIr(Violation.Product, span)
        }
        let present(layout) = layouts[id.module_index][id.index] else { throw InvalidIr(Violation.Product, span) }
        if layout.address_only || !layout.object.array_fits(array.values.len()) { throw InvalidIr(Violation.Product, span) }
    }
    result
}

pub parent fn verify_op_capture_call(read program: Program, read block: Block, read values: List<DataType>, mut live: Map<u32, usize>, span: Span, target: FunctionId, read arguments: List<usize>): DataType throws InvalidIr {
    let (result, effect) = try verify_call(program, block, values, mut live, target, arguments, span)
    let present(error) = effect else { throw InvalidIr(Violation.Effect, span) }
    let ok = if let present(p) = program.types.effect_payload(result) { p }
        else if result.is_scalar(Scalar.Never) { EffectPayload.Value(CopyPayload.Scalar(Scalar.Unit)) }
        else if program.types.is_text_data(result) || program.types.is_byte_view_data(result) || program.types.slice_of(result).is_present() ||
            program.types.read_byte_product_of(result).is_present() ||
            program.types.mutable_bytes_of(result).is_present() {
            EffectPayload.Value(CopyPayload.Text)
        } else if program.types.stored_type(result).is_present() {
            program.types.effect_thin_pointer(nylon_types.ThinPointer(nylon_types.PointerAccess.Read, Pointee.Scalar(Scalar.U8)))
        } else { throw InvalidIr(Violation.Effect, span) }
    let present(err) = program.types.effect_payload(error) else { throw InvalidIr(Violation.Effect, span) }
    let outcome = OutcomeType(ok, err)
    try verify_outcome(program, outcome, span)
    let present(res) = program.types.find_outcome_data(outcome) else { throw InvalidIr(Violation.Effect, span) }
    res
}

pub parent fn verify_op_assembly_output(read block: Block, read values: List<DataType>, span: Span, source: usize, output: usize): DataType throws InvalidIr {
    let start = block.parameters.len()
    if source < start || source >= values.len() { throw InvalidIr(Violation.Operand, span) }
    match read block.instructions[source - start].operation {
        Operation.InlineAssembly(assembly) => {
            if output >= assembly.outputs.len() { throw InvalidIr(Violation.Operand, span) }
            DataType.from_scalar(assembly.outputs[output].0)
        },
        _ => { throw InvalidIr(Violation.Operand, span) }
    }
}

pub parent fn verify_op_construct_storage(read program: Program, read layouts: List<List<LayoutFacts?>>, read values: List<DataType>, span: Span, id: ProductId, read arguments: List<usize>): DataType throws InvalidIr {
    let present(item) = nominal_product(program, id) else { throw InvalidIr(Violation.Product, span) }
    if item.byte_tail || item.region_field.is_present() || item.destructor.is_present() {
        throw InvalidIr(Violation.Product, span)
    }
    let present(layout) = layouts[id.module_index][id.index] else { throw InvalidIr(Violation.Product, span) }
    if !layout.address_only { throw InvalidIr(Violation.Product, span) }
    if arguments.len() != item.fields.len() { throw InvalidIr(Violation.ArgumentCount, span) }
    for index in 0usize..arguments.len() {
        let field = item.fields[index]
        if let present(scalar) = field.scalar() {
            if !scalar.has_scalar_storage() { throw InvalidIr(Violation.Product, span) }
        } else if program.types.array_of(field).is_present() {} else {
            throw InvalidIr(Violation.Product, span)
        }
        let argument = arguments[index]
        if argument >= values.len() || !values[argument].is(field) {
            throw InvalidIr(Violation.ArgumentType, span)
        }
    }
    program.types.place(Pointee.Product(id), PointerAccess.Mut)
}

pub parent fn verify_op_finish_result(read program: Program, read block: Block, constructed: ProductId?, read values: List<DataType>, span: Span): DataType throws InvalidIr {
    let present(result) = constructed else { throw InvalidIr(Violation.Return, span) }
    let returned = match read block.terminator {
        Terminator.Return(slot) => slot,
        _ => { throw InvalidIr(Violation.Return, span) }
    }
    if returned != values.len() || values.len() + 1usize != block.parameters.len() + block.instructions.len() {
        throw InvalidIr(Violation.Return, span)
    }
    program.types.place(Pointee.Product(result), PointerAccess.Mut)
}

pub parent fn verify_op_construct(read program: Program, read block: Block, read values: List<DataType>, span: Span, id: ProductId, read arguments: List<usize>): DataType throws InvalidIr {
    let present(item) = nominal_product(program, id) else { throw InvalidIr(Violation.Product, span) }
    if item.byte_tail {
        throw InvalidIr(Violation.Product, span)
    }
    if arguments.len() != item.fields.len() { throw InvalidIr(Violation.ArgumentCount, span) }
    var backing = SliceBacking.Static
    for index in 0usize..arguments.len() {
        let argument = arguments[index]
        if argument >= values.len() { throw InvalidIr(Violation.ArgumentType, span) }
        let actual = values[argument]
        let regional_source = if item.regional_text(program.types, index) {
            let present(origin) = program.types.text_backing_of(actual) else { throw InvalidIr(Violation.ArgumentType, span) }
            present(origin)
        } else if item.regional_slice(program.types, index).is_present() {
            let present(origin) = program.types.call_backing_of(item.fields[index], actual) else { throw InvalidIr(Violation.ArgumentType, span) }
            present(origin)
        } else if item.region_field.is_present(), let present(_) = program.types.mut_product_place(item.fields[index]) {
            if !item.fields[index].is(actual) { throw InvalidIr(Violation.ArgumentType, span) }
            let backing = read_backing(program, block, values, argument)
            let SliceBacking.Parameter(_) = backing else { throw InvalidIr(Violation.ArgumentType, span) }
            present(backing)
        } else if item.region_field.is_present(), let present(_) = program.types.read_product_place(item.fields[index]),
            compatible_operand(program, item.fields[index], actual) {
            present(read_backing(program, block, values, argument))
        } else if let present(nested) = program.types.product_of(item.fields[index]),
            let present(inner) = nominal_product(program, nested), inner.region_field.is_present() {
            let present((found, origin)) = program.types.region_product_of(actual) else { throw InvalidIr(Violation.ArgumentType, span) }
            if !found.is(nested) { throw InvalidIr(Violation.ArgumentType, span) }
            present(origin)
        } else if item.region_field == present(index), let present(nested) = program.types.product_of(item.fields[index]),
            let present(inner) = nominal_product(program, nested),
            !inner.copyable && !inner.byte_tail && inner.destructor.is_none() && inner.region_field.is_none() &&
            inner.fields.len() == 2usize &&
            inner.fields[0usize].is(program.types.thin_pointer(nylon_types.ThinPointer(nylon_types.PointerAccess.Mut, nylon_types.Pointee.Scalar(Scalar.U8)))) &&
            program.types.callable_of(inner.fields[1usize]).is_present() {
            if !actual.is(program.types.product_data(nested)) || argument < block.parameters.len() {
                throw InvalidIr(Violation.ArgumentType, span)
            }
            let sink_source = match read block.instructions[argument - block.parameters.len()].operation {
                Operation.Construct(sink_prod, sink_args) => {
                    if !sink_prod.is(nested) || sink_args.len() != 2usize {
                        throw InvalidIr(Violation.ArgumentType, span)
                    }
                    sink_args[0usize]
                },
                _ => { throw InvalidIr(Violation.ArgumentType, span) }
            }
            let origin = read_backing(program, block, values, sink_source)
            let SliceBacking.Parameter(_) = origin else { throw InvalidIr(Violation.ArgumentType, span) }
            present(origin)
        } else { none }
        if let present(origin) = regional_source {
            if let SliceBacking.Temporary(_) = origin { throw InvalidIr(Violation.ArgumentType, span) }
            let present(common) = backing.common(origin) else { throw InvalidIr(Violation.ArgumentType, span) }
            backing = common
        } else if !compatible_operand(program, item.fields[index], actual) {
            throw InvalidIr(Violation.ArgumentType, span)
        }
    }
    if item.region_field.is_present() {
        let present(res) = program.types.find_region_product(id, backing) else { throw InvalidIr(Violation.Product, span) }
        res
    } else { program.types.product_data(id) }
}

pub parent fn verify_op_project(read program: Program, read values: List<DataType>, span: Span, id: ProductId, member: usize, operand: usize): DataType throws InvalidIr {
    let present(item) = nominal_product(program, id) else { throw InvalidIr(Violation.Product, span) }
    if member >= item.fields.len() || operand >= values.len() || item.byte_tail {
        throw InvalidIr(Violation.Operand, span)
    }
    if program.types.array_of(item.fields[member]).is_present() { throw InvalidIr(Violation.Operand, span) }
    if item.region_field.is_present() {
        if let present((actual, backing)) = program.types.region_product_of(values[operand]) {
            if !actual.is(id) { throw InvalidIr(Violation.Operand, span) }
            if let SliceBacking.Temporary(_) = backing { throw InvalidIr(Violation.Operand, span) }
            if item.regional_text(program.types, member) {
                let present(text) = program.types.find_backing_text_view(backing) else { throw InvalidIr(Violation.Operand, span) }
                text
            } else if let present(element) = item.regional_slice(program.types, member) {
                let present(view) = program.types.find_backing_view(backing, element) else { throw InvalidIr(Violation.Operand, span) }
                view
            } else if let present(target) = program.types.mut_product_place(item.fields[member]) {
                program.types.place(Pointee.Product(target), PointerAccess.Read)
            } else { item.fields[member] }
        } else if compatible_operand(program, program.types.product_data(id), values[operand]) {
            item.fields[member]
        } else { throw InvalidIr(Violation.Operand, span) }
    } else {
        if is_owned(program, item.fields[member]) { throw InvalidIr(Violation.Ownership, span) }
        if !compatible_operand(program, program.types.product_data(id), values[operand]) { throw InvalidIr(Violation.Operand, span) }
        item.fields[member]
    }
}
