import alloc.hash_map.{ Map }
import alloc.vec.{ List }
import nylon_foundation.{ Span }
import nylon_types.{ AssemblyOperand, AssemblyPiece, AssemblyRegister, CopyPayload, DataType, Pointee, PointerAccess, Scalar, SliceBacking, SliceElement }
import super.super.{ ArrayArgument, Assembly, Block, Function, FunctionId, InvalidIr, Product, Program, Violation, is_owned, product }
import super.operands.{ compatible_operand, has_implementation, is_destructor, lookup, read_backing, verify_payload }

internal fn verify_call(read program: Program, read block: Block, read values: List<DataType>, mut live: Map<u32, usize>, target: FunctionId,
    read arguments: List<usize>, span: Span, read arrays: List<ArrayArgument> = List<ArrayArgument>(),
    raw_receiver: DataType? = none, read variadic: List<DataType> = List<DataType>()): (DataType, DataType?) throws InvalidIr {
    let present(callee) = lookup(program, target) else { throw InvalidIr(Violation.CallTarget, span) }
    if !has_implementation(callee) { throw InvalidIr(Violation.CallTarget, span) }
    if is_destructor(program, target, callee) { throw InvalidIr(Violation.Ownership, span) }
    if raw_receiver.is_present() && (!callee.unsafe_call || callee.c_symbol.is_present() || callee.track_caller ||
        callee.error.is_present() || !callee.result.is_scalar(Scalar.Unit) || callee.parameters.is_empty()) {
        throw InvalidIr(Violation.CallTarget, span)
    }
    if variadic.len() > arguments.len() { throw InvalidIr(Violation.ArgumentCount, span) }
    let fixed = arguments.len() - variadic.len()
    if fixed > callee.parameters.len() || arrays.len() != callee.parameters.len() - fixed {
        throw InvalidIr(Violation.ArgumentCount, span)
    }
    if !variadic.is_empty() {
        let present(symbol) = callee.c_symbol.as_view() else { throw InvalidIr(Violation.CallTarget, span) }
        if !symbol.variadic { throw InvalidIr(Violation.CallTarget, span) }
        for index in 0usize..variadic.len() {
            let operand = arguments[fixed + index]
            if operand >= values.len() || !program.types.is_c_vararg(variadic[index]) || !variadic[index].is(values[operand]) {
                throw InvalidIr(Violation.ArgumentType, span)
            }
        }
    }
    if !arrays.is_empty() {
        if callee.c_symbol.is_present() { throw InvalidIr(Violation.CallTarget, span) }
        if is_owned(program, callee.result) { throw InvalidIr(Violation.Ownership, span) }
        for parameter in callee.parameters.as_slice() {
            if is_owned(program, parameter) { throw InvalidIr(Violation.Ownership, span) }
        }
    }
    var array_index = 0usize
    var value_index = 0usize
    var result = callee.result
    for index in 0usize..callee.parameters.len() {
        let expected = callee.parameters[index]
        if array_index < arrays.len() && arrays[array_index].position == index {
            let array = read arrays[array_index]
            if let present(elem_tid) = program.types.product_id_type(array.element) {
                if is_owned(program, DataType.Store(elem_tid)) { throw InvalidIr(Violation.Ownership, span) }
            }
            let expected_array_slice = if let present((el, eb)) = program.types.tracked_slice_of(expected),
                let SliceBacking.Anonymous = eb, let SliceElement.Product(ep) = el { ep.is(array.element) } else { false }
            if !expected_array_slice || array.values.is_empty() {
                throw InvalidIr(Violation.ArgumentType, span)
            }
            let elem_ty = program.types.product_data(array.element)
            for operand in array.values.as_slice() {
                if operand >= values.len() || !values[operand].is(elem_ty) {
                    throw InvalidIr(Violation.ArgumentType, span)
                }
            }
            array_index += 1usize
            continue
        }
        if value_index == arguments.len() { throw InvalidIr(Violation.ArgumentCount, span) }
        let argument = arguments[value_index]
        value_index += 1usize
        if argument >= values.len() { throw InvalidIr(Violation.ArgumentType, span) }
        let actual = values[argument]
        if let present(field) = raw_receiver, index == 0usize {
            let present(product) = program.types.mut_product_place(expected) else { throw InvalidIr(Violation.ArgumentType, span) }
            let pointer = nylon_types.ThinPointer(nylon_types.PointerAccess.Mut, nylon_types.Pointee.Product(product))
            if !field.is(program.types.thin_pointer(pointer)) || !actual.is(field) { throw InvalidIr(Violation.ArgumentType, span) }
            continue
        }
        if program.types.mutable_bytes_of(expected).is_present() || program.types.exclusive_byte_descriptor_of(expected).is_present() {
            if let present(site) = program.types.temporary_site_of(actual) {
                let matches = if let present((id, _)) = program.types.exclusive_byte_descriptor_of(expected) {
                    if let present((aid, ab)) = program.types.exclusive_byte_descriptor_of(actual), let SliceBacking.Temporary(asite) = ab {
                        id.is(aid) && asite == site
                    } else { false }
                } else {
                    if let present(SliceBacking.Temporary(asite)) = program.types.mutable_bytes_of(actual) {
                        asite == site
                    } else { false }
                }
                if !matches || program.types.is_receiver_borrow(result) || program.types.region_backing_of(result).is_present() ||
                    live.remove(site) != present(argument) {
                    throw InvalidIr(Violation.ArgumentType, span)
                }
                continue
            }
            if compatible_operand(program, expected, actual) { continue }
            throw InvalidIr(Violation.ArgumentType, span)
        }
        if let present(source) = program.types.region_parameter_of(expected) {
            if let present(backing) = program.types.call_backing_of(expected, actual) {
                if let SliceBacking.Temporary(site) = backing {
                    let present(slot) = live.remove(site) else { throw InvalidIr(Violation.ArgumentType, span) }
                    if slot != argument { throw InvalidIr(Violation.ArgumentType, span) }
                }
                if program.types.region_parameter_of(result) == present(source) {
                    let present(resolved) = program.types.find_with_backing(result, backing) else { throw InvalidIr(Violation.ArgumentType, span) }
                    result = resolved
                }
                continue
            }
            if compatible_operand(program, expected, actual) { continue }
            throw InvalidIr(Violation.ArgumentType, span)
        }
        if program.types.is_byte_view_data(expected) && !program.types.is_static_bytes_data(expected),
            !program.types.is_receiver_borrow(result), program.types.region_backing_of(result).is_none(),
            let present((SliceElement.Byte, ab)) = program.types.tracked_slice_of(actual), let SliceBacking.Temporary(site) = ab {
            let present(slot) = live.remove(site) else { throw InvalidIr(Violation.ArgumentType, span) }
            if slot != argument { throw InvalidIr(Violation.ArgumentType, span) }
            continue
        }
        if !compatible_operand(program, expected, actual) {
            throw InvalidIr(Violation.ArgumentType, span)
        }
        if (program.types.is_receiver_borrow(expected) || (if let present(_) = program.types.mut_product_place(expected) { true } else { false })) &&
            program.types.region_parameter_of(result) == present(index) {
            let present(resolved) = program.types.find_with_backing(result, read_backing(program, block, values, argument)) else { throw InvalidIr(Violation.Return, span) }
            result = resolved
        }
    }
    (result, callee.error)
}

internal fn verify_callable(read program: Program, contract: usize, span: Span): Unit throws InvalidIr {
    if contract >= program.callables.len() { throw InvalidIr(Violation.CallTarget, span) }
    let signature = read program.callables[contract]
    if signature.c_unwind && !signature.c_abi { throw InvalidIr(Violation.CallTarget, span) }
    if signature.c_abi && (signature.error.is_present() || signature.outcome.is_present() ||
        !program.types.is_c_value(signature.result)) { throw InvalidIr(Violation.CallTarget, span) }
    if let present(error) = signature.error { try verify_payload(program, error, span) }
    for parameter in signature.parameters.as_slice() {
        if signature.c_abi && (!program.types.is_c_value(parameter) || parameter.is_scalar(Scalar.Never)) {
            throw InvalidIr(Violation.Parameter, span)
        }
        if is_owned(program, parameter) { throw InvalidIr(Violation.Ownership, span) }
        if let present(payload) = program.types.optional_payload_of(parameter) { try verify_payload(program, payload, span) }
        if program.types.read_enumeration_place(parameter).is_present() || program.types.mutable_bytes_of(parameter).is_present() || program.types.exclusive_byte_descriptor_of(parameter).is_present() {
            throw InvalidIr(Violation.Parameter, span)
        }
        if let present(id) = program.types.mut_product_place(parameter), product(program, id).is_none() {
            throw InvalidIr(Violation.Product, span)
        }
    }
}

internal fn verify_indirect(read program: Program, read values: List<DataType>, target: usize,
    contract: usize, read arguments: List<usize>, span: Span): (DataType, CopyPayload?) throws InvalidIr {
    if target >= values.len() || contract >= program.callables.len() ||
        !values[target].is(program.types.callable_data(contract)) { throw InvalidIr(Violation.CallTarget, span) }
    let signature = read program.callables[contract]
    try verify_callable(program, contract, span)
    if arguments.len() != signature.parameters.len() { throw InvalidIr(Violation.ArgumentCount, span) }
    for index in 0usize..arguments.len() {
        let argument = arguments[index]
        if argument >= values.len() || !program.types.data_accepts(signature.parameters[index], values[argument]) {
            throw InvalidIr(Violation.ArgumentType, span)
        }
    }
    let res = if let present(o) = signature.outcome {
        let present(ty) = program.types.find_outcome_data(o) else { throw InvalidIr(Violation.CallTarget, span) }
        ty
    } else { signature.result }
    (res, signature.error)
}

// A call through slot `method` of the erased `subject`: its result and the failure it throws.
internal fn verify_erased_call(read program: Program, read values: List<DataType>, subject: usize,
    method: usize, read arguments: List<usize>, span: Span): (DataType, DataType?) throws InvalidIr {
    if subject >= values.len() { throw InvalidIr(Violation.CallTarget, span) }
    let present(shape) = program.types.erased_of(values[subject]) else { throw InvalidIr(Violation.CallTarget, span) }
    if shape >= program.erased.len() || method >= program.erased[shape].methods.len() {
        throw InvalidIr(Violation.CallTarget, span)
    }
    let signature = read program.erased[shape].methods[method]
    if arguments.len() != signature.parameters.len() { throw InvalidIr(Violation.ArgumentCount, span) }
    for index in 0usize..arguments.len() {
        if arguments[index] >= values.len() || !program.types.data_accepts(signature.parameters[index], values[arguments[index]]) {
            throw InvalidIr(Violation.ArgumentType, span)
        }
    }
    (signature.result, signature.error)
}

fn assembly_register_index(register: AssemblyRegister): u8? {
    match register {
        AssemblyRegister.Aarch64General(index) => present(index),
        AssemblyRegister.Aarch64Vector(index) => present(index),
        _ => none
    }
}

fn same_assembly_register(left: AssemblyRegister, right: AssemblyRegister): bool {
    if let present(a) = assembly_register_index(left), let present(b) = assembly_register_index(right) {
        if a != 255u8 && b != 255u8 { return a == b && left.is_vector() == right.is_vector() }
    }
    left.is_vector() == right.is_vector()
}

pub parent fn verify_assembly(read program: Program, read values: List<DataType>, read assembly: Assembly, span: Span): DataType throws InvalidIr {
    if program.types.target().is_aarch64() && assembly.options.att_syntax { throw InvalidIr(Violation.Operand, span) }
    if (assembly.options.pure && (assembly.outputs.is_empty() || (!assembly.options.nomem && !assembly.options.readonly))) ||
        (assembly.options.noreturn && !assembly.outputs.is_empty()) || (assembly.options.nomem && assembly.options.readonly) {
        throw InvalidIr(Violation.Operand, span)
    }
    var tied = List<bool>()
    for (scalar, register) in assembly.outputs.as_slice() {
        if !register.accepts(scalar) { throw InvalidIr(Violation.Operand, span) }
        if program.types.target().is_aarch64(), let present(index) = assembly_register_index(register) {
            if index > (if register.is_vector() { 31u8 } else { 30u8 }) && index != 255u8 { throw InvalidIr(Violation.Operand, span) }
        }
        tied.push(false)
    }
    var used_inputs = List<bool>()
    for (value, scalar, register, target) in assembly.inputs.as_slice() {
        if value >= values.len() || !values[value].is_scalar(scalar) || !register.accepts(scalar) {
            throw InvalidIr(Violation.Operand, span)
        }
        if program.types.target().is_aarch64(), let present(index) = assembly_register_index(register) {
            if index > (if register.is_vector() { 31u8 } else { 30u8 }) && index != 255u8 { throw InvalidIr(Violation.Operand, span) }
        }
        if let present(output) = target {
            if output >= assembly.outputs.len() || tied[output] { throw InvalidIr(Violation.Operand, span) }
            let (out_scalar, out_register) = assembly.outputs[output]
            if !scalar.is(out_scalar) || (if program.types.target().is_aarch64() { !same_assembly_register(register, out_register) }
                else { register.is_vector() != out_register.is_vector() }) {
                throw InvalidIr(Violation.Operand, span)
            }
            tied[output] = true
        }
        used_inputs.push(target.is_present())
    }
    var used_outputs = List<bool>()
    used_outputs.resize(assembly.outputs.len(), false)
    for piece in assembly.template.as_slice() {
        match piece {
            AssemblyPiece.Byte(byte) => { if byte == 0u8 { throw InvalidIr(Violation.Operand, span) } },
            AssemblyPiece.Operand(operand, modifier) => {
                let register = match operand {
                    AssemblyOperand.Input(index) => {
                        if index >= assembly.inputs.len() || assembly.inputs[index].3.is_present() {
                            throw InvalidIr(Violation.Operand, span)
                        }
                        used_inputs[index] = true
                        assembly.inputs[index].2
                    },
                    AssemblyOperand.Output(index) => {
                        if index >= assembly.outputs.len() { throw InvalidIr(Violation.Operand, span) }
                        used_outputs[index] = true
                        assembly.outputs[index].1
                    }
                }
                if !register.accepts_modifier(modifier) { throw InvalidIr(Violation.Operand, span) }
            }
        }
    }
    for used in used_inputs.as_slice() {
        if !used { throw InvalidIr(Violation.Operand, span) }
    }
    for used in used_outputs.as_slice() {
        if !used { throw InvalidIr(Violation.Operand, span) }
    }
    DataType.from_scalar(Scalar.Unit)
}

internal fn cell_result_source(read program: Program, read function: Function): usize? {
    let present(result) = program.types.read_product_place(function.result) else { return none }
    let present(source) = function.result_source else { return none }
    if source >= function.parameters.len() { return none }
    let present((payload, access)) = program.types.optional_cell_of(function.parameters[source]) else { return none }
    let PointerAccess.Read = access else { return none }
    if result.is(payload) { present(source) } else { none }
}
