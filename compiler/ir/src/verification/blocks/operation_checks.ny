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
