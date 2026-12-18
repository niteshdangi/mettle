import alloc.hash_map.{ Map, Set }
import alloc.vec.{ List, with_capacity }
import nylon_foundation.{ invalid_utf8 }
import nylon_types.{ DataType, Pointee, PointerAccess, ProductId, Scalar, SliceBacking, SliceElement, TypeIdentity }
import super.super.{ ArrayArgument, Block, Function, FunctionId, InvalidIr, Operation, Product, Program, Violation, enumeration, is_owned, nominal_product, product }
import super.super.control_flow.verify_terminator
import super.super.layout.{ LayoutFacts, valid_character, verify_thin_pointer, verify_value_storage }
import super.call_verification.{ verify_assembly, verify_call, verify_callable, verify_erased_call }
import super.ext_ops.{ verify_ext_op, verify_view_parameter }
import super.functions.{ erasable_place, result_field, verify_erased_subject, verify_erased_table }
import super.operands.{ compatible_operand, has_byte_tail, is_destructor, owned_root, region_product, scoped_byte_view, verify_integer_operands, verify_outcome, verify_payload, verify_place }
import super.pointer_types.{ is_pointer_like }
import operation_checks.{ verify_op_construct, verify_op_slice_range }
import nylon_types.{ CopyPayload, EffectPayload, EnumId, OutcomeType, ScalarArray }
import super.super.{ Terminator }
import super.call_verification.{ verify_indirect }
import super.ext_ops.{ product_view }
import super.operands.{ has_implementation, lookup }
import super.pointer_types.{ supported_atomic_scalar }

internal module operation_checks;

pub parent fn verify_block(read program: Program, read layouts: List<List<LayoutFacts?>>, id: FunctionId,
    read function: Function, read block: Block, constructed: ProductId?, mut array_sites: Set<u32>): Unit throws InvalidIr {
    var values = with_capacity<DataType>(block.parameters.len() + block.instructions.len())
    var live = Map<u32, usize>()
    for parameter in block.parameters.as_slice() {
        try verify_value_storage(program, layouts, parameter, block.span)
        if let present(id) = program.types.callable_of(parameter) { try verify_callable(program, id, block.span) }
        let view = try verify_view_parameter(program, parameter, block.span)
        if !view {
            if parameter.is_scalar(Scalar.Never) { throw InvalidIr(Violation.Parameter, block.span) }
            if let present(scalar) = program.types.read_atomic_of(parameter) {
                if !scalar.has_scalar_storage() { throw InvalidIr(Violation.Parameter, block.span) }
            } else if program.types.is_ordering(parameter) || program.types.byte_slice_pointer_of(parameter).is_present() {
            } else if let present(id) = program.types.product_of(parameter) {
                if nominal_product(program, id).is_none() { throw InvalidIr(Violation.Product, block.span) }
            } else if let present(id) = program.types.enumeration_of(parameter) {
                if enumeration(program, id).is_none() { throw InvalidIr(Violation.Enumeration, block.span) }
            } else if program.types.is_raw_byte_pointer(parameter) {
                throw InvalidIr(Violation.Parameter, block.span)
            } else if let present((_, access)) = program.types.optional_cell_of(parameter) {
                if let PointerAccess.Read = access { throw InvalidIr(Violation.Parameter, block.span) }
            } else if let present(id) = program.types.read_byte_product_of(parameter) {
                if !has_byte_tail(program, id) { throw InvalidIr(Violation.Product, block.span) }
            } else if let present(array) = program.types.array_of(parameter) {
                if array.hosted_layout().is_none() { throw InvalidIr(Violation.Parameter, block.span) }
            } else if let present(outcome) = program.types.outcome_of(parameter) {
                try verify_outcome(program, outcome, block.span)
            } else if let present(payload) = program.types.optional_payload_of(parameter) {
                try verify_payload(program, payload, block.span, true)
            } else if let present((element, _)) = program.types.tracked_slice_of(parameter) {
                match element {
                    SliceElement.Product(id) => {
                        if nominal_product(program, id).is_none() { throw InvalidIr(Violation.Product, block.span) }
                    },
                    SliceElement.Enumeration(id) => {
                        if enumeration(program, id).is_none() { throw InvalidIr(Violation.Enumeration, block.span) }
                    },
                    SliceElement.Optional(payload) => try verify_payload(program, payload, block.span, true),
                    _ => {}
                }
            } else if let present((id, _)) = program.types.region_product_of(parameter) {
                if region_product(program, id).is_none() { throw InvalidIr(Violation.Product, block.span) }
            } else if program.types.exclusive_byte_descriptor_of(parameter).is_present() {
                throw InvalidIr(Violation.Parameter, block.span)
            }
        }
        if let present(site) = program.types.temporary_site_of(parameter), live.insert(site, values.len()).is_present() {
            throw InvalidIr(Violation.Parameter, block.span)
        }
        values.push(parameter)
    }
    for instruction in block.instructions.as_slice() {
        let span = instruction.span
        let result = match read instruction.operation {
            Operation.Integer(scalar, bits) => {
                if scalar.is(Scalar.Char) {
                    if !valid_character(bits) { throw InvalidIr(Violation.Operand, span) }
                } else if scalar.integer_width() == 0u32 || bits > scalar.integer_mask() {
                    throw InvalidIr(Violation.Operand, span)
                }
                DataType.from_scalar(scalar)
            },
            Operation.Float(scalar, bits) => {
                if !scalar.is_float() || (scalar.is(Scalar.F32) && bits > 0xffffffffu64) {
                    throw InvalidIr(Violation.Operand, span)
                }
                DataType.from_scalar(scalar)
            },
            Operation.Negate(scalar, operand) => {
                if !scalar.is_float() || operand >= values.len() || !values[operand].is_scalar(scalar) {
                    throw InvalidIr(Violation.Operand, span)
                }
                DataType.from_scalar(scalar)
            },
            Operation.TypeIdentity(identity) => {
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
            },
            Operation.Boolean(_) => DataType.from_scalar(Scalar.Bool),
            Operation.EnumVariant(id, bits) => {
                let present(item) = enumeration(program, id) else { throw InvalidIr(Violation.Enumeration, span) }
                if item.variants.is_empty() {
                    if !item.tags.contains(bits) { throw InvalidIr(Violation.Operand, span) }
                } else {
                    if bits >= (item.variants.len() as u128) || !item.variants[bits as usize].types.is_empty() {
                        throw InvalidIr(Violation.Operand, span)
                    }
                }
                program.types.enumeration_data(id)
            },
            Operation.ConstructVariant(id, variant, arguments) => {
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
            },
            Operation.EnumTest(id, bits, operand) => {
                let present(item) = enumeration(program, id) else { throw InvalidIr(Violation.Enumeration, span) }
                let tag_ok = if item.variants.is_empty() { item.tags.contains(bits) }
                    else { item.tags.contains(bits) || bits < (item.variants.len() as u128) }
                if operand >= values.len() || !tag_ok ||
                    !(values[operand].is(program.types.place(Pointee.Enumeration(id), PointerAccess.Read)) || compatible_operand(program, program.types.enumeration_data(id), values[operand])) {
                    throw InvalidIr(Violation.Operand, span)
                }
                DataType.from_scalar(Scalar.Bool)
            },
            Operation.StaticView(bytes, text) => {
                if text && invalid_utf8(bytes.as_slice()).is_present() { throw InvalidIr(Violation.Operand, span) }
                let res = if text { program.types.find_text_data(SliceBacking.Static) } else { program.types.find_tracked_slice(SliceElement.Byte, SliceBacking.Static) }
                let present(ty) = res else { throw InvalidIr(Violation.Operand, span) }
                ty
            },
            Operation.StaticArrayIndex(array, index, offset) => {
                if array >= program.static_arrays.len() || index >= values.len() || !values[index].is_scalar(offset) ||
                    !(offset.is(Scalar.I32) || offset.is(Scalar.Usize)) {
                    throw InvalidIr(Violation.Operand, span)
                }
                DataType.from_scalar(program.static_arrays[array].element)
            },
            Operation.StaticArrayView(array) => {
                if array >= program.static_arrays.len() || !program.static_arrays[array].static_storage {
                    throw InvalidIr(Violation.Operand, span)
                }
                let el = program.static_arrays[array].element
                let element = if el.is(Scalar.U8) { SliceElement.Byte } else { SliceElement.Scalar(el) }
                let present(ty) = program.types.find_tracked_slice(element, SliceBacking.Static) else {
                    throw InvalidIr(Violation.Operand, span)
                }
                ty
            },
            Operation.SliceLength(operand) => {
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
            },
            Operation.TextBytes(operand) => {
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
            },
            Operation.ByteParts(id, operand) => {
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
            },
            Operation.SliceIndex(base, index, scalar, element, writable) => {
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
            },
            Operation.SliceRange(base, lower, upper, inclusive, element) => { try verify_op_slice_range(program, id, values, mut live, span, base, lower, upper, inclusive, element) },
            Operation.StackSlice(site, element, operands) => {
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
            },
            Operation.SliceLiteral(element, operands) => {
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
            },
            Operation.Unit => DataType.from_scalar(Scalar.Unit),
            Operation.BlackBox(ty, operand) => {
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
            },
            Operation.Parameter(index) => {
                if index >= function.parameters.len() { throw InvalidIr(Violation.Parameter, span) }
                let parameter = function.parameters[index]
                if is_owned(program, parameter) { throw InvalidIr(Violation.Ownership, span) }
                parameter
            },
            Operation.InitOwned(root, value) => {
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
            },
            Operation.MoveOwned(root) => try owned_root(function, root, span),
            Operation.OwnedOptionalPresent(root) => {
                if program.types.optional_payload_of(try owned_root(function, root, span)).is_none() { throw InvalidIr(Violation.Operand, span) }
                DataType.from_scalar(Scalar.Bool)
            },
            Operation.BorrowOwned(root, writable) => {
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
            },
            Operation.DropOwned(root) => {
                let _ = try owned_root(function, root, span)
                DataType.from_scalar(Scalar.Unit)
            },
            Operation.SplitOwned(id, source, fields) => {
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
            },
            Operation.StoreOptionalField(id, member, place, operand) => {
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
            },
            Operation.BorrowOptionalField(id, member, place) => {
                let present(item) = product(program, id) else { throw InvalidIr(Violation.Product, span) }
                if place >= values.len() || member >= item.fields.len() || !values[place].is(program.types.place(Pointee.Product(id), PointerAccess.Mut)) {
                    throw InvalidIr(Violation.Operand, span)
                }
                let present(CopyPayload.Product(target)) = program.types.optional_payload_of(item.fields[member]) else {
                    throw InvalidIr(Violation.Operand, span)
                }
                program.types.place(Pointee.Product(target), PointerAccess.Mut)
            },
            Operation.DropOptionalField(id, member, place) => {
                let present(item) = product(program, id) else { throw InvalidIr(Violation.Product, span) }
                if place >= values.len() || member >= item.fields.len() || !values[place].is(program.types.place(Pointee.Product(id), PointerAccess.Mut)) {
                    throw InvalidIr(Violation.Operand, span)
                }
                if program.types.optional_payload_of(item.fields[member]).is_none() { throw InvalidIr(Violation.Operand, span) }
                DataType.from_scalar(Scalar.Unit)
            },
            Operation.LocalStorage(value, initial) => {
                let present(place) = program.types.as_place(value) else { throw InvalidIr(Violation.Operand, span) }
                if initial >= values.len() || !compatible_operand(program, value, values[initial]) {
                    throw InvalidIr(Violation.Operand, span)
                }
                place
            },
            Operation.ConstructArray(array, operands) => {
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
            },
            Operation.IntegerBigEndianBytes(scalar, operand) => {
                let width = scalar.integer_width()
                if width == 0u32 || operand >= values.len() || !values[operand].is_scalar(scalar) {
                    throw InvalidIr(Violation.Operand, span)
                }
                let present(res) = program.types.find_array_data(ScalarArray(Scalar.U8, (width / 8u32) as usize)) else {
                    throw InvalidIr(Violation.Operand, span)
                }
                res
            },
            Operation.RepeatArray(array, operand) => {
                if array.hosted_layout().is_none() || operand >= values.len() || !values[operand].is_scalar(array.element) {
                    throw InvalidIr(Violation.Operand, span)
                }
                let present(res) = program.types.find_array_data(array) else { throw InvalidIr(Violation.Operand, span) }
                res
            },
            Operation.ByteArrayView(site, count, operand, writable, descriptor) => {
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
            },
            Operation.ByteSliceReborrow(site, operand, writable, descriptor) => {
                if operand >= values.len() { throw InvalidIr(Violation.Operand, span) }
                let mut_bsp = if let present(acc) = program.types.byte_slice_pointer_of(values[operand]), let PointerAccess.Mut = acc { true } else { false }
                if !mut_bsp && program.types.mutable_bytes_of(values[operand]).is_none() &&
                    program.types.exclusive_byte_descriptor_of(values[operand]).is_none() {
                    throw InvalidIr(Violation.Operand, span)
                }
                try scoped_byte_view(program, descriptor, site, writable, span)
            },
            Operation.IndexArray(array, base, index, offset) => {
                if array.hosted_layout().is_none() || base >= values.len() || index >= values.len() || !values[index].is_scalar(offset) ||
                    !(offset.is(Scalar.I32) || offset.is(Scalar.Usize)) {
                    throw InvalidIr(Violation.Operand, span)
                }
                let present((found, access)) = program.types.array_place(values[base]) else { throw InvalidIr(Violation.Operand, span) }
                if !array.is(found) { throw InvalidIr(Violation.Operand, span) }
                program.types.place(Pointee.Scalar(array.element), access)
            },
            Operation.StaticAddress(id) => {
                if id.index >= program.statics.len() { throw InvalidIr(Violation.Operand, span) }
                match program.statics[id.index].initializer {
                    nylon_types.StaticInitializer.Scalar(scalar, _) => program.types.place(Pointee.Scalar(scalar), PointerAccess.Read),
                    nylon_types.StaticInitializer.MutableScalar(scalar, _) => program.types.place(Pointee.Scalar(scalar), PointerAccess.Mut),
                    nylon_types.StaticInitializer.AtomicNull(scalar) | nylon_types.StaticInitializer.AtomicAddress(scalar, _) | nylon_types.StaticInitializer.AtomicRelocation(scalar, _) => program.types.read_atomic_pointer(scalar),
                    nylon_types.StaticInitializer.EmptyOptionalCell(payload) => program.types.optional_cell(payload, PointerAccess.Read),
                    nylon_types.StaticInitializer.Aggregate(ty) => program.types.as_place(ty).or(ty)
                }
            },
            Operation.ProjectOptionalCell(place) => {
                if place >= values.len() { throw InvalidIr(Violation.Operand, span) }
                let present((payload, access)) = program.types.optional_cell_of(values[place]) else { throw InvalidIr(Violation.Operand, span) }
                let PointerAccess.Read = access else { throw InvalidIr(Violation.Operand, span) }
                program.types.optional_cell(payload, PointerAccess.Mut)
            },
            Operation.ReplaceOptionalCell(payload, pointer, source) => {
                if pointer >= values.len() || !values[pointer].is(program.types.optional_cell(payload, PointerAccess.Mut)) {
                    throw InvalidIr(Violation.Operand, span)
                }
                let present(optional) = program.types.find_optional_data(CopyPayload.Product(payload)) else {
                    throw InvalidIr(Violation.Ownership, span)
                }
                if !(try owned_root(function, source, span)).is(optional) { throw InvalidIr(Violation.Ownership, span) }
                DataType.from_scalar(Scalar.Unit)
            },
            Operation.AtomicOrder(_) => program.types.ordering_data(),
            Operation.AtomicLoad(address, order) => {
                if address >= values.len() || order >= values.len() || !program.types.is_ordering(values[order]) {
                    throw InvalidIr(Violation.Operand, span)
                }
                if let present((sc, _)) = program.types.scalar_place(values[address]) {
                    if !supported_atomic_scalar(sc) { throw InvalidIr(Violation.Operand, span) }
                    DataType.from_scalar(sc)
                } else if let present(pointee) = program.types.read_atomic_of(values[address]) {
                    program.types.thin_pointer(nylon_types.ThinPointer(nylon_types.PointerAccess.Mut, Pointee.Scalar(pointee)))
                } else { throw InvalidIr(Violation.Operand, span) }
            },
            Operation.AtomicCompareExchange(address, expected, desired, success_order, failure_order) => {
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
            },
            Operation.LoadStorage(place) => {
                let value = try verify_place(program, values, place, span)
                if is_owned(program, value) { throw InvalidIr(Violation.Ownership, span) }
                value
            },
            Operation.StoreStorage(place, operand) => {
                let stored = try verify_place(program, values, place, span)
                if is_owned(program, stored) { throw InvalidIr(Violation.Ownership, span) }
                if program.types.is_read_place(values[place]) || operand >= values.len() || !stored.is(values[operand]) {
                    throw InvalidIr(Violation.Operand, span)
                }
                DataType.from_scalar(Scalar.Unit)
            },
            Operation.ProjectByteTail(id, operand) => {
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
            },
            Operation.ByteFromRef(operand) => {
                if operand >= values.len() { throw InvalidIr(Violation.Operand, span) }
                let ok = program.types.is_byte_view_data(values[operand]) || program.types.is_text_data(values[operand]) ||
                    program.types.byte_slice_pointer_of(values[operand]).is_present() ||
                    program.types.read_byte_product_of(values[operand]).is_present() ||
                    program.types.mutable_bytes_of(values[operand]).is_present()
                if !ok { throw InvalidIr(Violation.Operand, span) }
                program.types.raw_byte_pointer(none)
            },
            Operation.ByteSliceToRaw(access, operand) => {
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
            },
            Operation.RawToByteSlice(operand) => {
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
            },
            Operation.ByteTransmute(id, operand) => {
                if !has_byte_tail(program, id) || operand >= values.len() ||
                    !program.types.is_raw_byte_pointer(values[operand]) || program.types.raw_byte_pointer_product(values[operand]).is_present() {
                    throw InvalidIr(Violation.Operand, span)
                }
                program.types.raw_byte_pointer(present(id))
            },
            Operation.ByteReborrow(id, operand) => {
                if !has_byte_tail(program, id) || operand >= values.len() {
                    throw InvalidIr(Violation.Operand, span)
                }
                let present(found) = program.types.raw_byte_pointer_product(values[operand]) else {
                    throw InvalidIr(Violation.Operand, span)
                }
                if !found.is(id) { throw InvalidIr(Violation.Operand, span) }
                program.types.read_byte_product(id)
            },
            Operation.ProjectStorage(id, member, operand) => {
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
            },
            Operation.ProjectOptionalField(payload_prod, owner_prod, member, base) => {
                let present(owner_item) = nominal_product(program, owner_prod) else { throw InvalidIr(Violation.Product, span) }
                if nominal_product(program, payload_prod).is_none() { throw InvalidIr(Violation.Product, span) }
                if base >= values.len() || member >= owner_item.fields.len() || !is_pointer_like(program, values[base]) {
                    throw InvalidIr(Violation.Operand, span)
                }
                program.types.optional_cell(payload_prod, PointerAccess.Mut)
            },
            Operation.LoadField(id, member, operand) => {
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
            },
            Operation.Arithmetic(_, scalar, left, right) => {
                if scalar.is_float() {
                    if left >= values.len() || right >= values.len() ||
                        !values[left].is_scalar(scalar) || !values[right].is_scalar(scalar) {
                        throw InvalidIr(Violation.Operand, span)
                    }
                    DataType.from_scalar(scalar)
                } else {
                    try verify_integer_operands(values, scalar, scalar, left, right, span)
                }
            },
            Operation.WrappingSub(scalar, left, right) | Operation.WrappingAdd(scalar, left, right) | Operation.WrappingMul(scalar, left, right) =>
                try verify_integer_operands(values, scalar, scalar, left, right, span),
            Operation.RotateRight(scalar, left, right) =>
                try verify_integer_operands(values, scalar, Scalar.U32, left, right, span),
            Operation.TrailingZeros(scalar, operand) => {
                if operand >= values.len() || scalar.integer_width() == 0u32 || !values[operand].is_scalar(scalar) {
                    throw InvalidIr(Violation.Operand, span)
                }
                DataType.from_scalar(Scalar.U32)
            },
            Operation.Bitwise(_, scalar, left, right) => {
                if scalar.is(Scalar.Bool) {
                    if left >= values.len() || right >= values.len() ||
                        !values[left].is_scalar(Scalar.Bool) || !values[right].is_scalar(Scalar.Bool) {
                        throw InvalidIr(Violation.Operand, span)
                    }
                    DataType.from_scalar(Scalar.Bool)
                } else {
                    try verify_integer_operands(values, scalar, scalar, left, right, span)
                }
            },
            Operation.Shift(_, scalar, count, left, right) =>
                try verify_integer_operands(values, scalar, count, left, right, span),
            Operation.Cast(source, target, operand) => {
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
            },
            Operation.PointerAdd(scalar, base, offset) => {
                if offset >= values.len() || !values[offset].is_scalar(Scalar.Usize) || base >= values.len() {
                    throw InvalidIr(Violation.Operand, span)
                }
                let present(pointer) = program.types.pointer_of(values[base]) else { throw InvalidIr(Violation.Operand, span) }
                if !scalar.has_scalar_storage() || !pointer.is_scalar_pointee(scalar) { throw InvalidIr(Violation.Operand, span) }
                values[base]
            },
            Operation.NullPointer(pointer) => {
                try verify_thin_pointer(program, pointer, span)
                program.types.thin_pointer(pointer)
            },
            Operation.PointerEqual(_, left, right) => {
                if left >= values.len() || right >= values.len() { throw InvalidIr(Violation.Operand, span) }
                let present(_) = program.types.pointer_of(values[left]) else { throw InvalidIr(Violation.Operand, span) }
                let present(_) = program.types.pointer_of(values[right]) else { throw InvalidIr(Violation.Operand, span) }
                DataType.from_scalar(Scalar.Bool)
            },
            Operation.PointerCast(target, operand) => {
                if operand >= values.len() || !target.has_scalar_storage() { throw InvalidIr(Violation.Operand, span) }
                let access = if let present(pointer) = program.types.pointer_of(values[operand]) { pointer.access }
                    else if let present(access) = program.types.byte_slice_pointer_of(values[operand]) { access }
                    else if program.types.is_raw_byte_pointer(values[operand]) { nylon_types.PointerAccess.Read }
                    else { throw InvalidIr(Violation.Operand, span) }
                program.types.thin_pointer(nylon_types.ThinPointer(access, nylon_types.Pointee.Scalar(target)))
            },
            Operation.PointerReadUnaligned(scalar, operand) => {
                if operand >= values.len() { throw InvalidIr(Violation.Operand, span) }
                let present(pointer) = program.types.pointer_of(values[operand]) else { throw InvalidIr(Violation.Operand, span) }
                if !scalar.has_scalar_storage() || !pointer.is_scalar_pointee(scalar) { throw InvalidIr(Violation.Operand, span) }
                DataType.from_scalar(scalar)
            },
            Operation.Ext(ext) => try verify_ext_op(program, block, values, ext, span),
            Operation.Compare(_, scalar, left, right) => {
                if left >= values.len() || right >= values.len() ||
                    !values[left].is(DataType.from_scalar(scalar)) || !values[right].is(DataType.from_scalar(scalar)) {
                    throw InvalidIr(Violation.Operand, span)
                }
                DataType.from_scalar(Scalar.Bool)
            },
            Operation.FunctionAddress(target, contract) => {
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
            },
            Operation.EraseView(table, place) => {
                if place >= values.len() || !erasable_place(program, values[place]) { throw InvalidIr(Violation.Operand, span) }
                try verify_erased_table(program, table, span)
                program.types.erased_data(table.shape)
            },
            Operation.ErasedData(subject, pointer) => {
                try verify_erased_subject(program, values, subject, span)
                program.types.thin_pointer(pointer)
            },
            Operation.ErasedSize(subject) | Operation.ErasedAlign(subject) => {
                try verify_erased_subject(program, values, subject, span)
                DataType.from_scalar(Scalar.Usize)
            },
            Operation.ErasedDrop(subject) => {
                try verify_erased_subject(program, values, subject, span)
                DataType.from_scalar(Scalar.Unit)
            },
            Operation.ErasedCall(subject, method, arguments) => {
                let (result, error) = try verify_erased_call(program, values, subject, method, arguments, span)
                // A throwing slot is dispatched only by an invoke terminator.
                if error.is_present() { throw InvalidIr(Violation.Effect, span) }
                result
            },
            Operation.ErasedUpcast(subject, parent) => {
                if subject >= values.len() { throw InvalidIr(Violation.Operand, span) }
                let present(shape) = program.types.erased_of(values[subject]) else { throw InvalidIr(Violation.Operand, span) }
                if shape >= program.erased.len() || parent >= program.erased[shape].parents.len() {
                    throw InvalidIr(Violation.Operand, span)
                }
                program.types.erased_data(program.erased[shape].parents[parent])
            },
            Operation.IndirectCall(target, contract, arguments, capturing) => {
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
            },
            Operation.Call(target, arguments) => {
                let (result, error) = try verify_call(program, block, values, mut live, target, arguments, span)
                if error.is_present() || result.is_scalar(Scalar.Never) { throw InvalidIr(Violation.CallTarget, span) }
                result
            },
            Operation.CallVariadic(target, arguments, variadic) => {
                if variadic.is_empty() { throw InvalidIr(Violation.ArgumentCount, span) }
                let (result, error) = try verify_call(program, block, values, mut live, target, arguments, span, variadic: variadic)
                if error.is_present() || result.is_scalar(Scalar.Never) { throw InvalidIr(Violation.CallTarget, span) }
                result
            },
            Operation.RawWitnessCall(target, field, arguments) => {
                if !is_destructor(program, id, function) { throw InvalidIr(Violation.Ownership, span) }
                let present(owner) = program.types.mut_product_place(function.parameters[0usize]) else { throw InvalidIr(Violation.Ownership, span) }
                let item = product(program, owner).or_panic()
                if field >= item.fields.len() { throw InvalidIr(Violation.Operand, span) }
                let (result, _) = try verify_call(program, block, values, mut live, target, arguments, span,
                    List<ArrayArgument>(), present(item.fields[field]))
                result
            },
            Operation.CallWithArrays(target, arguments, arrays) => {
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
            },
            Operation.CaptureCall(target, arguments) => {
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
            },
            Operation.ConstructOutcome(outcome, failed, value) => {
                try verify_outcome(program, outcome, span)
                let payload = if failed { outcome.err } else { outcome.ok }
                if value >= values.len() || !compatible_operand(program, program.types.effect_value_type(payload), values[value]) {
                    throw InvalidIr(Violation.Operand, span)
                }
                let present(res) = program.types.find_outcome_data(outcome) else { throw InvalidIr(Violation.Operand, span) }
                res
            },
            Operation.ConstructOptional(payload, value) => {
                try verify_payload(program, payload, span, true)
                if let present(slot) = value, (slot >= values.len() || !compatible_operand(program, program.types.copy_value_type(payload), values[slot])) {
                    throw InvalidIr(Violation.Operand, span)
                }
                let present(res) = program.types.find_optional_data(payload) else { throw InvalidIr(Violation.Operand, span) }
                res
            },
            Operation.InlineAssembly(assembly) => try verify_assembly(program, values, assembly, span),
            Operation.AssemblyOutput(source, output) => {
                let start = block.parameters.len()
                if source < start || source >= values.len() { throw InvalidIr(Violation.Operand, span) }
                match read block.instructions[source - start].operation {
                    Operation.InlineAssembly(assembly) => {
                        if output >= assembly.outputs.len() { throw InvalidIr(Violation.Operand, span) }
                        DataType.from_scalar(assembly.outputs[output].0)
                    },
                    _ => { throw InvalidIr(Violation.Operand, span) }
                }
            },
            Operation.CallerLocation(id) => {
                let present(item) = product(program, id) else { throw InvalidIr(Violation.Product, span) }
                if !item.copyable || item.fields.len() != 3usize || !program.types.is_static_bytes_data(item.fields[0usize]) ||
                    !item.fields[1usize].is(DataType.from_scalar(Scalar.U64)) || !item.fields[2usize].is(DataType.from_scalar(Scalar.U64)) {
                    throw InvalidIr(Violation.Product, span)
                }
                program.types.product_data(id)
            },
            Operation.ConstructStorage(id, arguments) => {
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
            },
            Operation.InitializeResultField(id, member, operand) => {
                let field = try result_field(program, constructed, id, member, span)
                if operand >= values.len() || !values[operand].is(field) {
                    throw InvalidIr(Violation.ArgumentType, span)
                }
                DataType.from_scalar(Scalar.Unit)
            },
            Operation.ReadResultField(id, member) => {
                let field = try result_field(program, constructed, id, member, span)
                if let present(array) = program.types.array_of(field) { program.types.place(Pointee.Array(array), PointerAccess.Read) }
                else { field }
            },
            Operation.FinishResult() => {
                let present(result) = constructed else { throw InvalidIr(Violation.Return, span) }
                let returned = match read block.terminator {
                    Terminator.Return(slot) => slot,
                    _ => { throw InvalidIr(Violation.Return, span) }
                }
                if returned != values.len() || values.len() + 1usize != block.parameters.len() + block.instructions.len() {
                    throw InvalidIr(Violation.Return, span)
                }
                program.types.place(Pointee.Product(result), PointerAccess.Mut)
            },
            Operation.Construct(id, arguments) => { try verify_op_construct(program, block, values, span, id, arguments) },
            Operation.Project(id, member, operand) => {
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
        }
        try verify_value_storage(program, layouts, result, span)
        if let present(site) = program.types.temporary_site_of(result), live.insert(site, values.len()).is_present() {
            throw InvalidIr(Violation.Operand, span)
        }
        values.push(result)
    }
    try verify_terminator(program, function, block, values, mut live, constructed)
}
