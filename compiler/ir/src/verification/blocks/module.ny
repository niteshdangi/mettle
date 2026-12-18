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
import operation_checks.{ verify_op_arithmetic, verify_op_assembly_output, verify_op_atomic_compare_exchange, verify_op_atomic_load, verify_op_bitwise, verify_op_black_box, verify_op_borrow_optional_field, verify_op_borrow_owned, verify_op_byte_array_view, verify_op_byte_parts, verify_op_byte_reborrow, verify_op_byte_slice_to_raw, verify_op_call_with_arrays, verify_op_capture_call, verify_op_cast, verify_op_construct, verify_op_construct_array, verify_op_construct_storage, verify_op_construct_variant, verify_op_enum_test, verify_op_enum_variant, verify_op_finish_result, verify_op_function_address, verify_op_indirect_call, verify_op_init_owned, verify_op_integer_big_endian_bytes, verify_op_load_field, verify_op_project, verify_op_project_byte_tail, verify_op_project_storage, verify_op_raw_to_byte_slice, verify_op_replace_optional_cell, verify_op_slice_index, verify_op_slice_length, verify_op_slice_literal, verify_op_slice_range, verify_op_split_owned, verify_op_stack_slice, verify_op_static_array_view, verify_op_store_optional_field, verify_op_text_bytes, verify_op_type_identity }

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
            Operation.TypeIdentity(identity) => { try verify_op_type_identity(program, id, span, identity) },
            Operation.Boolean(_) => DataType.from_scalar(Scalar.Bool),
            Operation.EnumVariant(id, bits) => { try verify_op_enum_variant(program, span, id, bits) },
            Operation.ConstructVariant(id, variant, arguments) => { try verify_op_construct_variant(program, values, span, id, variant, arguments) },
            Operation.EnumTest(id, bits, operand) => { try verify_op_enum_test(program, values, span, id, bits, operand) },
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
            Operation.StaticArrayView(array) => { try verify_op_static_array_view(program, span, array) },
            Operation.SliceLength(operand) => { try verify_op_slice_length(program, id, values, span, operand) },
            Operation.TextBytes(operand) => { try verify_op_text_bytes(program, values, span, operand) },
            Operation.ByteParts(id, operand) => { try verify_op_byte_parts(program, values, span, id, operand) },
            Operation.SliceIndex(base, index, scalar, element, writable) => { try verify_op_slice_index(program, id, values, span, base, index, scalar, element, writable) },
            Operation.SliceRange(base, lower, upper, inclusive, element) => { try verify_op_slice_range(program, id, values, mut live, span, base, lower, upper, inclusive, element) },
            Operation.StackSlice(site, element, operands) => { try verify_op_stack_slice(program, layouts, mut array_sites, values, span, site, element, operands) },
            Operation.SliceLiteral(element, operands) => { try verify_op_slice_literal(program, values, span, element, operands) },
            Operation.Unit => DataType.from_scalar(Scalar.Unit),
            Operation.BlackBox(ty, operand) => { try verify_op_black_box(program, values, mut live, span, ty, operand) },
            Operation.Parameter(index) => {
                if index >= function.parameters.len() { throw InvalidIr(Violation.Parameter, span) }
                let parameter = function.parameters[index]
                if is_owned(program, parameter) { throw InvalidIr(Violation.Ownership, span) }
                parameter
            },
            Operation.InitOwned(root, value) => { try verify_op_init_owned(program, function, constructed, values, span, root, value) },
            Operation.MoveOwned(root) => try owned_root(function, root, span),
            Operation.OwnedOptionalPresent(root) => {
                if program.types.optional_payload_of(try owned_root(function, root, span)).is_none() { throw InvalidIr(Violation.Operand, span) }
                DataType.from_scalar(Scalar.Bool)
            },
            Operation.BorrowOwned(root, writable) => { try verify_op_borrow_owned(program, id, function, span, root, writable) },
            Operation.DropOwned(root) => {
                let _ = try owned_root(function, root, span)
                DataType.from_scalar(Scalar.Unit)
            },
            Operation.SplitOwned(id, source, fields) => { try verify_op_split_owned(program, function, span, id, source, fields) },
            Operation.StoreOptionalField(id, member, place, operand) => { try verify_op_store_optional_field(program, values, span, id, member, place, operand) },
            Operation.BorrowOptionalField(id, member, place) => { try verify_op_borrow_optional_field(program, values, span, id, member, place) },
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
            Operation.ConstructArray(array, operands) => { try verify_op_construct_array(program, values, span, array, operands) },
            Operation.IntegerBigEndianBytes(scalar, operand) => { try verify_op_integer_big_endian_bytes(program, values, span, scalar, operand) },
            Operation.RepeatArray(array, operand) => {
                if array.hosted_layout().is_none() || operand >= values.len() || !values[operand].is_scalar(array.element) {
                    throw InvalidIr(Violation.Operand, span)
                }
                let present(res) = program.types.find_array_data(array) else { throw InvalidIr(Violation.Operand, span) }
                res
            },
            Operation.ByteArrayView(site, count, operand, writable, descriptor) => { try verify_op_byte_array_view(program, values, span, site, count, operand, writable, descriptor) },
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
                    nylon_types.StaticInitializer.AtomicNull(scalar) => program.types.read_atomic_pointer(scalar),
                    nylon_types.StaticInitializer.EmptyOptionalCell(payload) => program.types.optional_cell(payload, PointerAccess.Read)
                }
            },
            Operation.ProjectOptionalCell(place) => {
                if place >= values.len() { throw InvalidIr(Violation.Operand, span) }
                let present((payload, access)) = program.types.optional_cell_of(values[place]) else { throw InvalidIr(Violation.Operand, span) }
                let PointerAccess.Read = access else { throw InvalidIr(Violation.Operand, span) }
                program.types.optional_cell(payload, PointerAccess.Mut)
            },
            Operation.ReplaceOptionalCell(payload, pointer, source) => { try verify_op_replace_optional_cell(program, function, values, span, payload, pointer, source) },
            Operation.AtomicOrder(_) => program.types.ordering_data(),
            Operation.AtomicLoad(address, order) => { try verify_op_atomic_load(program, values, span, address, order) },
            Operation.AtomicCompareExchange(address, expected, desired, success_order, failure_order) => { try verify_op_atomic_compare_exchange(program, values, span, address, expected, desired, success_order, failure_order) },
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
            Operation.ProjectByteTail(id, operand) => { try verify_op_project_byte_tail(program, values, span, id, operand) },
            Operation.ByteFromRef(operand) => {
                if operand >= values.len() { throw InvalidIr(Violation.Operand, span) }
                let ok = program.types.is_byte_view_data(values[operand]) || program.types.is_text_data(values[operand]) ||
                    program.types.byte_slice_pointer_of(values[operand]).is_present() ||
                    program.types.read_byte_product_of(values[operand]).is_present() ||
                    program.types.mutable_bytes_of(values[operand]).is_present()
                if !ok { throw InvalidIr(Violation.Operand, span) }
                program.types.raw_byte_pointer(none)
            },
            Operation.ByteSliceToRaw(access, operand) => { try verify_op_byte_slice_to_raw(program, values, span, access, operand) },
            Operation.RawToByteSlice(operand) => { try verify_op_raw_to_byte_slice(program, id, values, span, operand) },
            Operation.ByteTransmute(id, operand) => {
                if !has_byte_tail(program, id) || operand >= values.len() ||
                    !program.types.is_raw_byte_pointer(values[operand]) || program.types.raw_byte_pointer_product(values[operand]).is_present() {
                    throw InvalidIr(Violation.Operand, span)
                }
                program.types.raw_byte_pointer(present(id))
            },
            Operation.ByteReborrow(id, operand) => { try verify_op_byte_reborrow(program, values, span, id, operand) },
            Operation.ProjectStorage(id, member, operand) => { try verify_op_project_storage(program, values, span, id, member, operand) },
            Operation.ProjectOptionalField(payload_prod, owner_prod, member, base) => {
                let present(owner_item) = nominal_product(program, owner_prod) else { throw InvalidIr(Violation.Product, span) }
                if nominal_product(program, payload_prod).is_none() { throw InvalidIr(Violation.Product, span) }
                if base >= values.len() || member >= owner_item.fields.len() || !is_pointer_like(program, values[base]) {
                    throw InvalidIr(Violation.Operand, span)
                }
                program.types.optional_cell(payload_prod, PointerAccess.Mut)
            },
            Operation.LoadField(id, member, operand) => { try verify_op_load_field(program, values, span, id, member, operand) },
            Operation.Arithmetic(_, scalar, left, right) => { try verify_op_arithmetic(values, span, scalar, left, right) },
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
            Operation.Bitwise(_, scalar, left, right) => { try verify_op_bitwise(values, span, scalar, left, right) },
            Operation.Shift(_, scalar, count, left, right) =>
                try verify_integer_operands(values, scalar, count, left, right, span),
            Operation.Cast(source, target, operand) => { try verify_op_cast(program, id, values, span, source, target, operand) },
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
            Operation.FunctionAddress(target, contract) => { try verify_op_function_address(program, span, target, contract) },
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
            Operation.IndirectCall(target, contract, arguments, capturing) => { try verify_op_indirect_call(program, values, span, target, contract, arguments, capturing) },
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
            Operation.CallWithArrays(target, arguments, arrays) => { try verify_op_call_with_arrays(program, layouts, id, block, values, mut live, span, target, arguments, arrays) },
            Operation.CaptureCall(target, arguments) => { try verify_op_capture_call(program, block, values, mut live, span, target, arguments) },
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
            Operation.InlineAssembly(assembly) => try verify_assembly(values, assembly, span),
            Operation.AssemblyOutput(source, output) => { try verify_op_assembly_output(block, values, span, source, output) },
            Operation.CallerLocation(id) => {
                let present(item) = product(program, id) else { throw InvalidIr(Violation.Product, span) }
                if !item.copyable || item.fields.len() != 3usize || !program.types.is_static_bytes_data(item.fields[0usize]) ||
                    !item.fields[1usize].is(DataType.from_scalar(Scalar.U64)) || !item.fields[2usize].is(DataType.from_scalar(Scalar.U64)) {
                    throw InvalidIr(Violation.Product, span)
                }
                program.types.product_data(id)
            },
            Operation.ConstructStorage(id, arguments) => { try verify_op_construct_storage(program, layouts, values, span, id, arguments) },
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
            Operation.FinishResult() => { try verify_op_finish_result(program, block, constructed, values, span) },
            Operation.Construct(id, arguments) => { try verify_op_construct(program, block, values, span, id, arguments) },
            Operation.Project(id, member, operand) => { try verify_op_project(program, values, span, id, member, operand) }
        }
        try verify_value_storage(program, layouts, result, span)
        if let present(site) = program.types.temporary_site_of(result), live.insert(site, values.len()).is_present() {
            throw InvalidIr(Violation.Operand, span)
        }
        values.push(result)
    }
    try verify_terminator(program, function, block, values, mut live, constructed)
}
