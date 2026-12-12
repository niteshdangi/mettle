import alloc.hash_map.{ Map, Set }
import alloc.vec.{ List, with_capacity }
import mettle_foundation.{ Span, invalid_utf8 }
import mettle_types.{ AssemblyOperand, AssemblyPiece, CopyPayload, DataType, EffectPayload, EnumId, EnumRepresentation, OutcomeType, Pointee, PointerAccess, ProductId, Scalar, ScalarArray, SliceBacking, SliceElement, TypeIdentity }
import super.{ ArrayArgument, Assembly, Block, ExtOp, Function, FunctionId, InvalidIr, Operation, Product, Program, Terminator, Violation, enumeration, is_owned, nominal_product, product }
import super.ownership.{ successors, verify_owned_flow, verify_result_initialization }
import super.control_flow.verify_terminator
import super.layout.{ LayoutFacts, valid_character, verify_layouts, verify_product_fields, verify_thin_pointer, verify_value_storage }

pub parent fn lookup(read program: Program, id: FunctionId): (read Function from program)? {
    if id.module_index >= program.modules.len() { return none }
    let module_ir = read program.modules[id.module_index]
    if id.index >= module_ir.functions.len() { return none }
    present(read module_ir.functions[id.index])
}

fn region_product(read program: Program, id: ProductId): (read Product from program)? {
    if let present(item) = nominal_product(program, id), !item.byte_tail && item.region_field.is_present() &&
        !exclusive_byte_descriptor(item) {
        present(item)
    } else { none }
}

pub parent fn exclusive_byte_descriptor(read item: Product): bool {
    !item.copyable && !item.byte_tail && item.destructor.is_none() && item.region_field == present(0usize) &&
        item.fields.len() == 1usize && item.fields[0usize].is(DataType.MutableBytes(SliceBacking.Anonymous))
}

fn scoped_byte_view(read program: Program, descriptor: ProductId?, site: u32, writable: bool, span: Span): DataType throws InvalidIr {
    let backing = SliceBacking.Temporary(site)
    if let present(id) = descriptor {
        let present(item) = nominal_product(program, id) else { throw InvalidIr(Violation.Product, span) }
        if !writable || !exclusive_byte_descriptor(item) { throw InvalidIr(Violation.Product, span) }
        return DataType.ExclusiveByteDescriptor(id, backing)
    }
    backing.byte_view(writable)
}

pub parent fn has_byte_tail(read program: Program, id: ProductId): bool {
    if let present(item) = nominal_product(program, id) { item.byte_tail } else { false }
}

pub parent fn compatible_operand(expected: DataType, actual: DataType): bool {
    if expected.accepts(actual) { return true }
    if expected.is_read_place(), let present(stored) = actual.stored_type(),
        let present(read_place) = stored.as_read_place(), read_place.is(expected) { return true }
    match expected {
        DataType.ByteSlicePointer(mettle_types.PointerAccess.Read) =>
            actual.is_byte_view() || actual.is_text() || actual.slice().is_present() || actual.is_receiver_borrow() || actual.stored_type().is_present() ||
            (if let DataType.Pointer(_) | DataType.ByteSlicePointer(_) | DataType.MutableBytes(_) = actual { true } else { false }),
        DataType.ByteSlicePointer(mettle_types.PointerAccess.Mut) | DataType.MutableBytes(_) =>
            (if let DataType.MutableBytes(_) | DataType.ByteSlicePointer(mettle_types.PointerAccess.Mut) | DataType.Place(Pointee.Array(_), PointerAccess.Mut) | DataType.Place(Pointee.Product(_), PointerAccess.Mut) = actual { true } else { false }),
        DataType.TrackedSlice(SliceElement.Byte, SliceBacking.Static) => false,
        DataType.TrackedSlice(SliceElement.Byte, _) =>
            actual.is_byte_view() || match actual {
                DataType.ByteSlicePointer(_) | DataType.MutableBytes(_) | DataType.TrackedSlice(SliceElement.Scalar(Scalar.U8), _) => true,
                DataType.Array(arr) => arr.element.is(Scalar.U8),
                DataType.Place(Pointee.Array(arr), PointerAccess.Mut) => arr.element.is(Scalar.U8),
                DataType.Place(Pointee.Array(arr), PointerAccess.Read) => arr.element.is(Scalar.U8),
                _ => false
            },
        DataType.TrackedSlice(SliceElement.Product(ep), SliceBacking.Anonymous) => match actual {
            DataType.TrackedSlice(SliceElement.Product(ap), _) => ep.is(ap),
            DataType.ByteSlicePointer(_) => true,
            _ => false
        },
        DataType.TrackedSlice(el, _) => match actual {
            DataType.TrackedSlice(al, _) => el.is(al) || (el.value_type().is(al.value_type())),
            DataType.MutableBytes(_) => el.value_type().is_scalar(Scalar.U8),
            DataType.Array(arr) => el.value_type().is_scalar(arr.element),
            DataType.Place(Pointee.Array(arr), PointerAccess.Mut) => el.value_type().is_scalar(arr.element),
            DataType.Place(Pointee.Array(arr), PointerAccess.Read) => el.value_type().is_scalar(arr.element),
            DataType.ByteSlicePointer(_) => true,
            _ => false
        },
        DataType.Pointer(_) =>
            (if let DataType.Pointer(_) | DataType.Place(Pointee.Product(_), _) | DataType.Place(Pointee.Scalar(_), _) | DataType.Place(Pointee.Enumeration(_), PointerAccess.Read) | DataType.Place(Pointee.Array(_), _) | DataType.OptionalCell(_, _) = actual { true } else { false }),
        DataType.ReadByteProduct(ep) =>
            (if let DataType.Product(ap) | DataType.Place(Pointee.Product(ap), _) | DataType.RegionProduct(ap, _) = actual { ep.is(ap) } else { false }),
        DataType.Place(Pointee.Product(ep), PointerAccess.Mut) => match actual {
            DataType.Place(Pointee.Product(ap), PointerAccess.Read) | DataType.ReadByteProduct(ap) => ep.is(ap),
            DataType.Pointer(pt) => if let mettle_types.Pointee.Product(ap) = pt.pointee { ep.is(ap) } else { false },
            _ => false
        },
        DataType.Place(Pointee.Product(ep), PointerAccess.Read) => match actual {
            DataType.Place(Pointee.Product(ap), PointerAccess.Mut) | DataType.ReadByteProduct(ap) | DataType.Product(ap) | DataType.RegionProduct(ap, _) => ep.is(ap),
            DataType.Pointer(pt) => if let mettle_types.Pointee.Product(ap) = pt.pointee { ep.is(ap) } else { false },
            _ => false
        },
        DataType.Array(ea) => match actual {
            DataType.Place(Pointee.Array(aa), PointerAccess.Mut) => ea.is(aa),
            DataType.Place(Pointee.Array(aa), PointerAccess.Read) => ea.is(aa),
            _ => false
        },
        DataType.Place(Pointee.Array(ea), PointerAccess.Mut) => match actual {
            DataType.Place(Pointee.Array(aa), PointerAccess.Read) => ea.is(aa),
            _ => false
        },
        DataType.Place(Pointee.Scalar(es), PointerAccess.Read) => match actual {
            DataType.Place(Pointee.Scalar(as_), PointerAccess.Mut) => es.is(as_),
            DataType.Pointer(pt) => pt.is_scalar_pointee(es),
            _ => false
        },
        DataType.Place(Pointee.Scalar(es), PointerAccess.Mut) => match actual {
            DataType.Place(Pointee.Scalar(as_), PointerAccess.Read) => es.is(as_),
            DataType.Pointer(pt) => pt.is_scalar_pointee(es),
            _ => false
        },
        DataType.Place(Pointee.Enumeration(ee), PointerAccess.Read) => match actual {
            DataType.Enumeration(ae) => ee.is(ae),
            DataType.Pointer(pt) => if let mettle_types.Pointee.Enumeration(ae) = pt.pointee { ee.is(ae) } else { false },
            _ => false
        },
        DataType.Scalar(es) => match actual {
            DataType.Place(Pointee.Scalar(as_), _) => es.is(as_),
            _ => false
        },
        DataType.Enumeration(ee) => match actual {
            DataType.Place(Pointee.Enumeration(ae), PointerAccess.Read) => ee.is(ae),
            _ => false
        },
        DataType.Product(ep) => match actual {
            DataType.Place(Pointee.Product(ap), _) | DataType.ReadByteProduct(ap) => ep.is(ap),
            DataType.RegionProduct(ap, _) => ep.is(ap),
            _ => false
        },
        DataType.Optional(CopyPayload.Product(ep)) => match actual {
            DataType.Optional(CopyPayload.ReadProduct(ap)) => ep.is(ap),
            DataType.OptionalCell(ap, PointerAccess.Mut) => ep.is(ap),
            DataType.OptionalCell(ap, PointerAccess.Read) => ep.is(ap),
            _ => false
        },
        DataType.Optional(CopyPayload.ReadProduct(ep)) =>
            (if let DataType.Optional(CopyPayload.Product(ap)) = actual { ep.is(ap) } else { false }),
        DataType.Optional(CopyPayload.Enumeration(ee)) =>
            (if let DataType.Optional(CopyPayload.ReadEnumeration(ae)) = actual { ee.is(ae) } else { false }),
        DataType.Optional(CopyPayload.ReadEnumeration(ee)) =>
            (if let DataType.Optional(CopyPayload.Enumeration(ae)) = actual { ee.is(ae) } else { false }),
        _ => false
    }
}

fn verify_place(read values: List<DataType>, operand: usize, span: Span): DataType throws InvalidIr {
    if operand < values.len(), let present(stored) = values[operand].stored_type() { return stored }
    throw InvalidIr(Violation.Operand, span)
}

pub parent fn owned_root(read function: Function, index: usize, span: Span): DataType throws InvalidIr {
    if index >= function.owned.len() { throw InvalidIr(Violation.Ownership, span) }
    function.owned[index].value_type
}

pub parent fn verify_payload(read program: Program, payload: CopyPayload, span: Span, allow_owned: bool = false): Unit throws InvalidIr {
    match payload {
        CopyPayload.Scalar(Scalar.Never) => { throw InvalidIr(Violation.Effect, span) },
        CopyPayload.Scalar(_) => {},
        CopyPayload.Product(id) => {
            if !allow_owned && is_owned(program, DataType.Product(id)) { throw InvalidIr(Violation.Ownership, span) }
            if nominal_product(program, id).is_none() { throw InvalidIr(Violation.Product, span) }
        },
        CopyPayload.ReadProduct(id) => {
            if nominal_product(program, id).is_none() { throw InvalidIr(Violation.Product, span) }
        },
        CopyPayload.Enumeration(id) => {
            let present(item) = enumeration(program, id) else { throw InvalidIr(Violation.Enumeration, span) }
            if item.tags.is_empty() { throw InvalidIr(Violation.Enumeration, span) }
            if !allow_owned && !item.copyable { throw InvalidIr(Violation.Ownership, span) }
        },
        CopyPayload.ReadEnumeration(id) => {
            let present(item) = enumeration(program, id) else { throw InvalidIr(Violation.Enumeration, span) }
            if item.tags.is_empty() { throw InvalidIr(Violation.Enumeration, span) }
        },
        CopyPayload.Callable(id) => try verify_callable(program, id, span),
        CopyPayload.Text => {},
        CopyPayload.Erased(shape) => {
            if shape >= program.erased.len() { throw InvalidIr(Violation.Operand, span) }
        },
        CopyPayload.Store(id) => {
            if !program.types.contains(id) || mettle_types.store.layout.object_layout(program.types, id).is_none() {
                throw InvalidIr(Violation.Operand, span)
            }
            if !allow_owned && program.types.needs_drop(id) { throw InvalidIr(Violation.Ownership, span) }
        }
    }
}

pub parent fn verify_outcome(read program: Program, outcome: OutcomeType, span: Span): Unit throws InvalidIr {
    try verify_effect_payload(program, outcome.ok, span)
    try verify_effect_payload(program, outcome.err, span)
}

fn verify_effect_payload(read program: Program, effect: EffectPayload, span: Span): Unit throws InvalidIr {
    let ty = effect.value_type()
    if let DataType.ByteSlicePointer(_) | DataType.TrackedSlice(SliceElement.Byte, SliceBacking.Anonymous) = ty { return }
    if let DataType.Pointer(pointer) = ty {
        try verify_thin_pointer(program, pointer, span)
        return
    }
    let payload = if let DataType.Optional(value) = ty { value }
        else {
            let present(value) = ty.copy_payload() else { throw InvalidIr(Violation.Effect, span) }
            value
        }
    try verify_payload(program, payload, span, true)
}

pub parent fn result_edge_payload(read program: Program, read function: Function, target: usize?,
    ty: DataType, span: Span): DataType? throws InvalidIr {
    if is_owned(program, ty) {
        let present(root) = target else { throw InvalidIr(Violation.Ownership, span) }
        if !compatible_operand(try owned_root(function, root, span), ty) {
            throw InvalidIr(Violation.Ownership, span)
        }
        return none
    }
    if let present(root) = target {
        if !compatible_operand(try owned_root(function, root, span), ty) {
            throw InvalidIr(Violation.Ownership, span)
        }
        return none
    }
    present(ty)
}

fn verify_integer_operands(read values: List<DataType>, scalar: Scalar, count: Scalar,
    left: usize, right: usize, span: Span): DataType throws InvalidIr {
    if left >= values.len() || right >= values.len() ||
        scalar.integer_width() == 0u32 || count.integer_width() == 0u32 ||
        !values[left].is(DataType.Scalar(scalar)) || !values[right].is(DataType.Scalar(count)) {
        throw InvalidIr(Violation.Operand, span)
    }
    DataType.Scalar(scalar)
}

fn is_destructor(read program: Program, id: FunctionId, read function: Function): bool {
    if function.parameters.is_empty() { return false }
    let DataType.Place(Pointee.Product(owner), PointerAccess.Mut) = function.parameters[0usize] else { return false }
    let present(item) = product(program, owner) else { return false }
    let present(destructor) = item.destructor else { return false }
    destructor.module_index == id.module_index && destructor.index == id.index
}

fn read_backing(read program: Program, read block: Block, read values: List<DataType>, value: usize): SliceBacking {
    let parameters = block.parameters.len()
    var cursor = value
    while cursor < values.len() {
        if let present(backing) = values[cursor].region_backing(), !backing.is(SliceBacking.Anonymous) { return backing }
        if cursor < parameters { break }
        match read block.instructions[cursor - parameters].operation {
            Operation.Parameter(index) => {
                if values[cursor].is_receiver_borrow() { return SliceBacking.Parameter(index) }
                if let DataType.Place(Pointee.Product(_), PointerAccess.Mut) = values[cursor] { return SliceBacking.Parameter(index) }
                break
            },
            Operation.ProjectStorage(_, _, base) | Operation.ProjectOptionalField(_, _, _, base) | Operation.ProjectByteTail(_, base) | Operation.TextBytes(base) => {
                if base >= cursor { break }
                cursor = base
            },
            Operation.Ext(ext) => {
                if ext.kind != 3u8 || ext.a >= cursor { break }
                cursor = ext.a
            },
            Operation.Call(target, arguments) => {
                let present(callee) = lookup(program, target) else { break }
                if !callee.result.is_receiver_borrow() { break }
                let result_source = callee.result_source
                let source = result_source.or(0usize)
                if source >= arguments.len() || arguments[source] >= cursor { break }
                cursor = arguments[source]
            },
            _ => { break }
        }
    }
    SliceBacking.Anonymous
}

pub parent fn verify_call(read program: Program, read block: Block, read values: List<DataType>, mut live: Map<u32, usize>, target: FunctionId,
    read arguments: List<usize>, span: Span, read arrays: List<ArrayArgument> = List<ArrayArgument>(),
    raw_receiver: DataType? = none, read variadic: List<DataType> = List<DataType>()): (DataType, DataType?) throws InvalidIr {
    let present(callee) = lookup(program, target) else { throw InvalidIr(Violation.CallTarget, span) }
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
            if operand >= values.len() || !variadic[index].is_c_vararg() || !variadic[index].is(values[operand]) {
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
            if is_owned(program, DataType.Product(array.element)) { throw InvalidIr(Violation.Ownership, span) }
            if !expected.is(DataType.TrackedSlice(SliceElement.Product(array.element), SliceBacking.Anonymous)) || array.values.is_empty() {
                throw InvalidIr(Violation.ArgumentType, span)
            }
            for operand in array.values.as_slice() {
                if operand >= values.len() || !values[operand].is(DataType.Product(array.element)) {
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
            let DataType.Place(Pointee.Product(product), PointerAccess.Mut) = expected else { throw InvalidIr(Violation.ArgumentType, span) }
            let pointer = mettle_types.ThinPointer(mettle_types.PointerAccess.Mut, mettle_types.Pointee.Product(product))
            if !field.is(DataType.Pointer(pointer)) || !actual.is(field) { throw InvalidIr(Violation.ArgumentType, span) }
            continue
        }
        if let DataType.MutableBytes(_) | DataType.ExclusiveByteDescriptor(_, _) = expected {
            if let present(site) = actual.temporary_site() {
                let scoped = if let DataType.ExclusiveByteDescriptor(id, _) = expected {
                    DataType.ExclusiveByteDescriptor(id, SliceBacking.Temporary(site))
                } else { DataType.MutableBytes(SliceBacking.Temporary(site)) }
                if !actual.is(scoped) || result.is_receiver_borrow() || result.region_backing().is_present() ||
                    live.remove(site) != present(argument) {
                    throw InvalidIr(Violation.ArgumentType, span)
                }
                continue
            }
            if compatible_operand(expected, actual) { continue }
            throw InvalidIr(Violation.ArgumentType, span)
        }
        if let present(source) = expected.region_parameter() {
            if let present(backing) = expected.call_backing(actual) {
                if let SliceBacking.Temporary(site) = backing {
                    let present(slot) = live.remove(site) else { throw InvalidIr(Violation.ArgumentType, span) }
                    if slot != argument { throw InvalidIr(Violation.ArgumentType, span) }
                }
                if result.region_parameter() == present(source) {
                    let present(resolved) = result.with_backing(backing) else { throw InvalidIr(Violation.ArgumentType, span) }
                    result = resolved
                }
                continue
            }
            if compatible_operand(expected, actual) { continue }
            throw InvalidIr(Violation.ArgumentType, span)
        }
        if (expected.is(DataType.TrackedSlice(SliceElement.Byte, SliceBacking.Anonymous)) || (if let DataType.TrackedSlice(SliceElement.Byte, _) = expected { !expected.is_static_bytes() } else { false })),
            !result.is_receiver_borrow(), result.region_backing().is_none(),
            let DataType.TrackedSlice(SliceElement.Byte, SliceBacking.Temporary(site)) = actual {
            let present(slot) = live.remove(site) else { throw InvalidIr(Violation.ArgumentType, span) }
            if slot != argument { throw InvalidIr(Violation.ArgumentType, span) }
            continue
        }
        if !compatible_operand(expected, actual) {
            throw InvalidIr(Violation.ArgumentType, span)
        }
        if (expected.is_receiver_borrow() || (if let DataType.Place(Pointee.Product(_), PointerAccess.Mut) = expected { true } else { false })) &&
            result.region_parameter() == present(index) {
            let present(resolved) = result.with_backing(read_backing(program, block, values, argument)) else { throw InvalidIr(Violation.Return, span) }
            result = resolved
        }
    }
    (result, callee.error)
}

pub parent fn verify_callable(read program: Program, contract: usize, span: Span): Unit throws InvalidIr {
    if contract >= program.callables.len() { throw InvalidIr(Violation.CallTarget, span) }
    let signature = read program.callables[contract]
    if let present(error) = signature.error { try verify_payload(program, error, span) }
    for parameter in signature.parameters.as_slice() {
        if is_owned(program, parameter) { throw InvalidIr(Violation.Ownership, span) }
        if let DataType.Optional(payload) = parameter { try verify_payload(program, payload, span) }
        if let DataType.Place(Pointee.Enumeration(_), PointerAccess.Read) | DataType.MutableBytes(_) | DataType.ExclusiveByteDescriptor(_, _) = parameter {
            throw InvalidIr(Violation.Parameter, span)
        }
        if let DataType.Place(Pointee.Product(id), PointerAccess.Mut) = parameter, product(program, id).is_none() {
            throw InvalidIr(Violation.Product, span)
        }
    }
}

pub parent fn verify_indirect(read program: Program, read values: List<DataType>, target: usize,
    contract: usize, read arguments: List<usize>, span: Span): (DataType, CopyPayload?) throws InvalidIr {
    if target >= values.len() || contract >= program.callables.len() ||
        !values[target].is(DataType.Callable(contract)) { throw InvalidIr(Violation.CallTarget, span) }
    let signature = read program.callables[contract]
    try verify_callable(program, contract, span)
    if arguments.len() != signature.parameters.len() { throw InvalidIr(Violation.ArgumentCount, span) }
    for index in 0usize..arguments.len() {
        let argument = arguments[index]
        if argument >= values.len() || !signature.parameters[index].accepts(values[argument]) {
            throw InvalidIr(Violation.ArgumentType, span)
        }
    }
    let res = if let present(o) = signature.outcome { DataType.Outcome(o) } else { DataType.Scalar(signature.result) }
    (res, signature.error)
}

fn verify_assembly(read values: List<DataType>, read assembly: Assembly, span: Span): DataType throws InvalidIr {
    if assembly.outputs.is_empty() || (assembly.options.pure && !assembly.options.nomem) {
        throw InvalidIr(Violation.Operand, span)
    }
    var tied = List<bool>()
    for (scalar, register) in assembly.outputs.as_slice() {
        if !register.accepts(scalar) { throw InvalidIr(Violation.Operand, span) }
        tied.push(false)
    }
    var used_inputs = List<bool>()
    for (value, scalar, register, target) in assembly.inputs.as_slice() {
        if value >= values.len() || !values[value].is_scalar(scalar) || !register.accepts(scalar) {
            throw InvalidIr(Violation.Operand, span)
        }
        if let present(output) = target {
            if output >= assembly.outputs.len() || tied[output] { throw InvalidIr(Violation.Operand, span) }
            let (out_scalar, out_register) = assembly.outputs[output]
            if !scalar.is(out_scalar) || register.is_vector() != out_register.is_vector() {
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
    DataType.Scalar(Scalar.Unit)
}

pub parent fn cell_result_source(read function: Function): usize? {
    let DataType.Place(Pointee.Product(result), PointerAccess.Read) = function.result else { return none }
    let present(source) = function.result_source else { return none }
    if source >= function.parameters.len() { return none }
    let DataType.OptionalCell(payload, PointerAccess.Read) = function.parameters[source] else { return none }
    if result.is(payload) { present(source) } else { none }
}

fn is_pointer_like(read program: Program, ty: DataType): bool {
    match ty {
        DataType.Pointer(_) | DataType.Place(Pointee.Scalar(_), _) => true,
        DataType.Place(Pointee.Array(_), _) | DataType.Place(Pointee.Enumeration(_), PointerAccess.Read) => true,
        DataType.OptionalCell(_, _) | DataType.ReadAtomicPointer(_) | DataType.Callable(_) => true,
        DataType.Place(Pointee.Product(id), _) => !has_byte_tail(program, id),
        _ => false
    }
}

// Enum and optional fields reach read/replace ops as loaded field values; the backend
// addresses them in place, as it did before the stricter pointer checks.
fn is_enum_place_value(ty: DataType): bool {
    match ty {
        DataType.Enumeration(_) | DataType.Optional(_) => true,
        _ => false
    }
}

fn is_fat_ptr_like(read program: Program, ty: DataType): bool {
    match ty {
        DataType.TrackedSlice(SliceElement.Byte, SliceBacking.Static) | DataType.TrackedSlice(SliceElement.Byte, SliceBacking.Anonymous) | DataType.MutableBytes(_) => true,
        DataType.ExclusiveByteDescriptor(_, _) | DataType.TrackedSlice(_, _) => true,
        DataType.Text(_) => true,
        DataType.ReadByteProduct(_) | DataType.RawBytePointer(_) | DataType.ByteSlicePointer(_) => true,
        DataType.Product(id) | DataType.RegionProduct(id, _) | DataType.Place(Pointee.Product(id), _) => has_byte_tail(program, id),
        _ => false
    }
}

fn is_borrow_owned_slot(read block: Block, slot: usize): bool {
    let params = block.parameters.len()
    var cursor = slot
    while cursor >= params {
        let instr = cursor - params
        if instr >= block.instructions.len() { return false }
        match read block.instructions[instr].operation {
            Operation.BorrowOwned(_, _) => { return true },
            Operation.Ext(ext) => {
                if ext.kind == 3u8 && ext.a < cursor { cursor = ext.a }
                else { return false }
            },
            _ => { return false }
        }
    }
    false
}

fn verify_ext_decoded_type(read program: Program, ty: DataType, span: Span): Unit throws InvalidIr {
    match ty {
        DataType.Product(id) | DataType.Place(Pointee.Product(id), _) | DataType.TrackedSlice(SliceElement.Product(id), SliceBacking.Anonymous) | DataType.OptionalCell(id, _) | DataType.RegionProduct(id, _) | DataType.ExclusiveByteDescriptor(id, _) | DataType.ReadByteProduct(id) => {
            if nominal_product(program, id).is_none() { throw InvalidIr(Violation.Product, span) }
        },
        DataType.RawBytePointer(present(id)) => {
            if nominal_product(program, id).is_none() { throw InvalidIr(Violation.Product, span) }
        },
        DataType.Enumeration(id) | DataType.Place(Pointee.Enumeration(id), PointerAccess.Read) => {
            if enumeration(program, id).is_none() { throw InvalidIr(Violation.Enumeration, span) }
        },
        DataType.Pointer(pointer) => try verify_thin_pointer(program, pointer, span),
        DataType.Optional(payload) => try verify_payload(program, payload, span, true),
        DataType.Outcome(outcome) => try verify_outcome(program, outcome, span),
        DataType.Store(id) => {
            if !program.types.contains(id) { throw InvalidIr(Violation.Operand, span) }
        },
        DataType.TrackedSlice(SliceElement.Product(id), _) => {
            if nominal_product(program, id).is_none() { throw InvalidIr(Violation.Product, span) }
        },
        DataType.TrackedSlice(SliceElement.Enumeration(id), _) => {
            if enumeration(program, id).is_none() { throw InvalidIr(Violation.Enumeration, span) }
        },
        DataType.TrackedSlice(SliceElement.Optional(payload), _) => try verify_payload(program, payload, span, true),
        DataType.TrackedSlice(SliceElement.Store(id), _) => {
            if !program.types.contains(id) { throw InvalidIr(Violation.Operand, span) }
        },
        DataType.Callable(id) => try verify_callable(program, id, span),
        _ => {}
    }
}

fn verify_ext_op(read program: Program, read block: Block, read values: List<DataType>, ext: ExtOp, span: Span): DataType throws InvalidIr {
    let k = ext.kind
    if k == 25u8 {
        if ext.a >= values.len() { throw InvalidIr(Violation.Operand, span) }
        if !is_fat_ptr_like(program, values[ext.a]) && !is_pointer_like(program, values[ext.a]) {
            throw InvalidIr(Violation.Operand, span)
        }
        let result = ext.decode_type()
        try verify_ext_decoded_type(program, result, span)
        return result
    }
    if k == 0u8 {
        if ext.a >= values.len() || !values[ext.a].is_scalar(Scalar.Usize) { throw InvalidIr(Violation.Operand, span) }
        let result = ext.decode_type()
        try verify_ext_decoded_type(program, result, span)
        return result
    }
    if k == 42u8 {
        let res_ty = ext.decode_type()
        try verify_ext_decoded_type(program, res_ty, span)
        let DataType.Optional(CopyPayload.Scalar(dst_sc)) = res_ty else { throw InvalidIr(Violation.Operand, span) }
        if ext.a >= values.len() || dst_sc.integer_width() == 0u32 { throw InvalidIr(Violation.Operand, span) }
        let present(src_sc) = values[ext.a].scalar() else { throw InvalidIr(Violation.Operand, span) }
        if src_sc.integer_width() == 0u32 && !src_sc.is_float() { throw InvalidIr(Violation.Operand, span) }
        return res_ty
    }
    if k == 43u8 {
        let res_ty = ext.decode_type()
        let DataType.Scalar(sc) = res_ty else { throw InvalidIr(Violation.Operand, span) }
        if !sc.is_float() || ext.a >= values.len() || ext.b >= values.len() || ext.c >= values.len() {
            throw InvalidIr(Violation.Operand, span)
        }
        if !values[ext.a].is_scalar(sc) || !values[ext.b].is_scalar(sc) || !values[ext.c].is_scalar(sc) {
            throw InvalidIr(Violation.Operand, span)
        }
        return res_ty
    }
    if k == 44u8 {
        let res_ty = ext.decode_type()
        if ext.a >= values.len() { throw InvalidIr(Violation.Operand, span) }
        let DataType.Scalar(sc) = values[ext.a] else { throw InvalidIr(Violation.Operand, span) }
        if !sc.is_float() { throw InvalidIr(Violation.Operand, span) }
        if ext.flags <= 6u8 {
            if !res_ty.is_scalar(Scalar.Bool) { throw InvalidIr(Violation.Operand, span) }
            return res_ty
        }
        if !res_ty.is_scalar(sc) { throw InvalidIr(Violation.Operand, span) }
        if ext.flags <= 40u8 { return res_ty }
        if ext.flags <= 50u8 {
            if ext.b >= values.len() || !values[ext.b].is_scalar(sc) { throw InvalidIr(Violation.Operand, span) }
            return res_ty
        }
        if ext.flags == 51u8 {
            if ext.b >= values.len() || !values[ext.b].is_scalar(Scalar.I32) { throw InvalidIr(Violation.Operand, span) }
            return res_ty
        }
        if ext.flags == 52u8 {
            if ext.b >= values.len() || ext.c >= values.len() || !values[ext.b].is_scalar(sc) || !values[ext.c].is_scalar(sc) {
                throw InvalidIr(Violation.Operand, span)
            }
            return res_ty
        }
        throw InvalidIr(Violation.Operand, span)
    }
    if k == 45u8 {
        let res_ty = ext.decode_type()
        let DataType.Scalar(sc) = res_ty else { throw InvalidIr(Violation.Operand, span) }
        let width = if sc.is_float() { sc.float_width() } else { sc.integer_width() }
        if width == 0u32 || ext.flags > 1u8 || ext.a >= values.len() { throw InvalidIr(Violation.Operand, span) }
        let arr = match values[ext.a] {
            DataType.Array(a) | DataType.Place(Pointee.Array(a), _) => a,
            _ => { throw InvalidIr(Violation.Operand, span) }
        }
        if !arr.element.is(Scalar.U8) || arr.count != (width / 8u32) as usize {
            throw InvalidIr(Violation.Operand, span)
        }
        return res_ty
    }
    if k == 1u8 {
        if ext.a >= values.len() || !is_pointer_like(program, values[ext.a]) { throw InvalidIr(Violation.Operand, span) }
        return DataType.Scalar(Scalar.Usize)
    }
    if k == 2u8 {
        if ext.a >= values.len() || !is_pointer_like(program, values[ext.a]) { throw InvalidIr(Violation.Operand, span) }
        return DataType.Scalar(Scalar.Bool)
    }
    if k == 3u8 {
        if ext.a >= values.len() { throw InvalidIr(Violation.Operand, span) }
        let result = ext.decode_type()
        try verify_ext_decoded_type(program, result, span)
        return result
    }
    if k == 4u8 {
        if ext.flags > 1u8 || ext.a >= values.len() || ext.b >= values.len() { throw InvalidIr(Violation.Operand, span) }
        if !is_pointer_like(program, values[ext.a]) { throw InvalidIr(Violation.Operand, span) }
        let present(sc) = values[ext.b].scalar() else { throw InvalidIr(Violation.Operand, span) }
        if sc.integer_width() == 0u32 { throw InvalidIr(Violation.Operand, span) }
        try verify_ext_decoded_type(program, ext.decode_type(), span)
        return values[ext.a]
    }
    if k == 5u8 {
        if ext.flags > 1u8 || ext.a >= values.len() { throw InvalidIr(Violation.Operand, span) }
        let result = ext.decode_type()
        try verify_ext_decoded_type(program, result, span)
        let actual = values[ext.a]
        let ok = is_pointer_like(program, actual) || is_enum_place_value(actual) || is_borrow_owned_slot(block, ext.a) ||
            (is_fat_ptr_like(program, actual) && is_fat_ptr_like(program, result))
        if !ok { throw InvalidIr(Violation.Operand, span) }
        return result
    }
    if k == 6u8 {
        if ext.flags > 1u8 || ext.a >= values.len() || ext.b >= values.len() ||
            !(is_pointer_like(program, values[ext.a]) || is_enum_place_value(values[ext.a])) {
            throw InvalidIr(Violation.Operand, span)
        }
        try verify_ext_decoded_type(program, ext.decode_type(), span)
        return DataType.Scalar(Scalar.Unit)
    }
    if k == 7u8 {
        if ext.flags > 2u8 || ext.a >= values.len() || ext.b >= values.len() || ext.c >= values.len() ||
            !values[ext.c].is_scalar(Scalar.Usize) || !is_pointer_like(program, values[ext.a]) {
            throw InvalidIr(Violation.Operand, span)
        }
        if ext.flags == 2u8 {
            if !values[ext.b].is_scalar(Scalar.U8) { throw InvalidIr(Violation.Operand, span) }
        } else if !is_pointer_like(program, values[ext.b]) {
            throw InvalidIr(Violation.Operand, span)
        }
        try verify_ext_decoded_type(program, ext.decode_type(), span)
        return DataType.Scalar(Scalar.Unit)
    }
    if k == 8u8 {
        if ext.flags > 1u8 || ext.a >= values.len() || ext.b >= values.len() { throw InvalidIr(Violation.Operand, span) }
        if !is_pointer_like(program, values[ext.a]) { throw InvalidIr(Violation.Operand, span) }
        let result = ext.decode_type()
        try verify_ext_decoded_type(program, result, span)
        if ext.flags == 1u8 {
            if let DataType.ByteSlicePointer(_) = result,
                let DataType.Pointer(pointer) = values[ext.a], pointer.is_scalar_pointee(Scalar.U8),
                values[ext.b].is_scalar(Scalar.Usize) { return result }
            throw InvalidIr(Violation.Operand, span)
        }
        let present(sc) = values[ext.b].scalar() else { throw InvalidIr(Violation.Operand, span) }
        if sc.integer_width() == 0u32 { throw InvalidIr(Violation.Operand, span) }
        return result
    }
    if k >= 9u8 && k <= 11u8 {
        if ext.flags == 1u8 {
            let res_ty = ext.decode_type()
            try verify_ext_decoded_type(program, res_ty, span)
            let DataType.Product(pid) = res_ty else { throw InvalidIr(Violation.Operand, span) }
            let present(prod) = nominal_product(program, pid) else { throw InvalidIr(Violation.Operand, span) }
            if prod.fields.len() != 2usize { throw InvalidIr(Violation.Operand, span) }
            let DataType.Scalar(sc) = prod.fields[0usize] else { throw InvalidIr(Violation.Operand, span) }
            if ext.a >= values.len() || ext.b >= values.len() || sc.integer_width() == 0u32 ||
                !values[ext.a].is(DataType.Scalar(sc)) || !values[ext.b].is(DataType.Scalar(sc)) {
                throw InvalidIr(Violation.Operand, span)
            }
            return res_ty
        }
        if ext.a >= values.len() || ext.b >= values.len() || ext.scalar.integer_width() == 0u32 ||
            !values[ext.a].is(DataType.Scalar(ext.scalar)) || !values[ext.b].is(DataType.Scalar(ext.scalar)) {
            throw InvalidIr(Violation.Operand, span)
        }
        return DataType.Optional(CopyPayload.Scalar(ext.scalar))
    }
    if k >= 12u8 && k <= 14u8 {
        if ext.a >= values.len() || ext.b >= values.len() || ext.scalar.integer_width() == 0u32 ||
            !values[ext.a].is(DataType.Scalar(ext.scalar)) || !values[ext.b].is(DataType.Scalar(ext.scalar)) {
            throw InvalidIr(Violation.Operand, span)
        }
        return DataType.Scalar(ext.scalar)
    }
    if k == 15u8 {
        if ext.a >= values.len() || ext.scalar.integer_width() == 0u32 || !values[ext.a].is(DataType.Scalar(ext.scalar)) {
            throw InvalidIr(Violation.Operand, span)
        }
        return DataType.Scalar(if ext.flags == 0u8 || ext.flags == 1u8 { Scalar.U32 } else { ext.scalar })
    }
    if k == 16u8 {
        if ext.a >= values.len() || ext.b >= values.len() || ext.scalar.integer_width() == 0u32 ||
            !values[ext.a].is(DataType.Scalar(ext.scalar)) || !values[ext.b].is(DataType.Scalar(Scalar.U32)) {
            throw InvalidIr(Violation.Operand, span)
        }
        return DataType.Scalar(ext.scalar)
    }
    if k == 17u8 {
        let prod_id = ProductId(ext.mod_idx, ext.type_idx)
        let present(item) = nominal_product(program, prod_id) else { throw InvalidIr(Violation.Product, span) }
        if ext.a >= values.len() || ext.b >= values.len() || ext.c >= item.fields.len() ||
            !is_pointer_like(program, values[ext.a]) {
            throw InvalidIr(Violation.Operand, span)
        }
        return DataType.Scalar(Scalar.Unit)
    }
    if k == 19u8 {
        if ext.a >= values.len() || !is_pointer_like(program, values[ext.a]) { throw InvalidIr(Violation.Operand, span) }
        try verify_ext_decoded_type(program, ext.decode_type(), span)
        return DataType.Scalar(Scalar.Unit)
    }
    if k == 20u8 {
        let payload = ProductId(ext.mod_idx, ext.type_idx)
        let owner = ProductId(ext.b, ext.c)
        let present(owner_item) = nominal_product(program, owner) else { throw InvalidIr(Violation.Product, span) }
        if nominal_product(program, payload).is_none() { throw InvalidIr(Violation.Product, span) }
        if ext.a >= values.len() || !is_pointer_like(program, values[ext.a]) ||
            (ext.flags as usize) >= owner_item.fields.len() {
            throw InvalidIr(Violation.Operand, span)
        }
        return DataType.OptionalCell(payload, PointerAccess.Mut)
    }
    if k == 21u8 {
        let elem_prod = ProductId(ext.mod_idx, ext.type_idx)
        if nominal_product(program, elem_prod).is_none() { throw InvalidIr(Violation.Product, span) }
        if ext.flags > 1u8 || ext.a >= values.len() || ext.b >= values.len() { throw InvalidIr(Violation.Operand, span) }
        if !is_fat_ptr_like(program, values[ext.a]) && !is_pointer_like(program, values[ext.a]) {
            throw InvalidIr(Violation.Operand, span)
        }
        let present(sc) = values[ext.b].scalar() else { throw InvalidIr(Violation.Operand, span) }
        if sc.integer_width() == 0u32 { throw InvalidIr(Violation.Operand, span) }
        return if ext.flags == 1u8 { DataType.OptionalCell(elem_prod, PointerAccess.Mut) }
            else { DataType.Place(Pointee.Product(elem_prod), PointerAccess.Read) }
    }
    if k == 22u8 {
        if ext.a >= values.len() { throw InvalidIr(Violation.Operand, span) }
        let present(src) = values[ext.a].scalar() else { throw InvalidIr(Violation.Operand, span) }
        if !src.has_scalar_storage() || !ext.scalar.has_scalar_storage() ||
            src.hosted_layout().size != ext.scalar.hosted_layout().size {
            throw InvalidIr(Violation.Operand, span)
        }
        return DataType.Scalar(ext.scalar)
    }
    if k == 23u8 {
        if lookup(program, FunctionId(ext.mod_idx, ext.type_idx)).is_none() {
            throw InvalidIr(Violation.CallTarget, span)
        }
        return DataType.Pointer(mettle_types.ThinPointer(mettle_types.PointerAccess.Read, Pointee.Scalar(Scalar.U8)))
    }
    if k == 24u8 {
        if ext.a >= values.len() { throw InvalidIr(Violation.Operand, span) }
        return DataType.Scalar(Scalar.Unit)
    }
    if k == 54u8 {
        if ext.a >= values.len() || !values[ext.a].is(DataType.AtomicOrdering) {
            throw InvalidIr(Violation.Operand, span)
        }
        return DataType.Scalar(Scalar.Unit)
    }
    if k == 55u8 {
        if ext.flags < 1u8 || ext.flags > 4u8 || ext.a >= values.len() || ext.b >= values.len() || ext.c >= values.len() {
            throw InvalidIr(Violation.Operand, span)
        }
        let sc = match values[ext.a] {
            DataType.Place(Pointee.Scalar(s), _) => s,
            _ => throw InvalidIr(Violation.Operand, span)
        }
        if !sc.is(ext.scalar) || (!sc.is(Scalar.Bool) && sc.integer_width() == 0u32) {
            throw InvalidIr(Violation.Operand, span)
        }
        if !values[ext.b].is_scalar(sc) || !values[ext.c].is(DataType.AtomicOrdering) {
            throw InvalidIr(Violation.Operand, span)
        }
        return DataType.Scalar(if ext.flags == 1u8 { Scalar.Unit } else { sc })
    }
    if k == 26u8 {
        if ext.flags > 1u8 || ext.a >= values.len() { throw InvalidIr(Violation.Operand, span) }
        if ext.flags == 1u8 {
            let dst = EnumId(ext.mod_idx, ext.type_idx)
            let src = EnumId(ext.b, ext.c)
            if enumeration(program, dst).is_none() || enumeration(program, src).is_none() {
                throw InvalidIr(Violation.Enumeration, span)
            }
            if !is_pointer_like(program, values[ext.a]) && !is_borrow_owned_slot(block, ext.a) {
                throw InvalidIr(Violation.Operand, span)
            }
            return DataType.Optional(CopyPayload.ReadEnumeration(dst))
        }
        let dst = ProductId(ext.mod_idx, ext.type_idx)
        let src = ProductId(ext.b, ext.c)
        if nominal_product(program, dst).is_none() || nominal_product(program, src).is_none() {
            throw InvalidIr(Violation.Product, span)
        }
        if !is_pointer_like(program, values[ext.a]) { throw InvalidIr(Violation.Operand, span) }
        return DataType.Optional(CopyPayload.ReadProduct(dst))
    }
    throw InvalidIr(Violation.Operand, span)
}

fn verify_block(read program: Program, read layouts: List<List<LayoutFacts?>>, id: FunctionId,
    read function: Function, read block: Block, constructed: ProductId?, mut array_sites: Set<u32>): Unit throws InvalidIr {
    var values = with_capacity<DataType>(block.parameters.len() + block.instructions.len())
    var live = Map<u32, usize>()
    for parameter in block.parameters.as_slice() {
        try verify_value_storage(program, layouts, parameter, block.span)
        if let DataType.Callable(id) = parameter { try verify_callable(program, id, block.span) }
        match parameter {
            DataType.Scalar(Scalar.Never) | DataType.RawBytePointer(_) | DataType.OptionalCell(_, PointerAccess.Read) => {
                throw InvalidIr(Violation.Parameter, block.span)
            },
            DataType.Array(array) => {
                if array.hosted_layout().is_none() { throw InvalidIr(Violation.Parameter, block.span) }
            },
            DataType.Pointer(pointer) => try verify_thin_pointer(program, pointer, block.span),
            DataType.ReadAtomicPointer(scalar) => {
                if !scalar.has_scalar_storage() { throw InvalidIr(Violation.Parameter, block.span) }
            },
            DataType.Place(Pointee.Array(array), _) => {
                if array.hosted_layout().is_none() { throw InvalidIr(Violation.Parameter, block.span) }
            },
            DataType.Product(id) | DataType.Place(Pointee.Product(id), _) | DataType.TrackedSlice(SliceElement.Product(id), SliceBacking.Anonymous) => {
                if nominal_product(program, id).is_none() { throw InvalidIr(Violation.Product, block.span) }
            },
            DataType.ReadByteProduct(id) => {
                if !has_byte_tail(program, id) { throw InvalidIr(Violation.Product, block.span) }
            },
            DataType.RegionProduct(id, _) => {
                if region_product(program, id).is_none() { throw InvalidIr(Violation.Product, block.span) }
            },
            DataType.ExclusiveByteDescriptor(_, _) => { throw InvalidIr(Violation.Parameter, block.span) },
            DataType.TrackedSlice(SliceElement.Product(id), _) => {
                if nominal_product(program, id).is_none() { throw InvalidIr(Violation.Product, block.span) }
            },
            DataType.TrackedSlice(SliceElement.Enumeration(id), _) => {
                if enumeration(program, id).is_none() { throw InvalidIr(Violation.Enumeration, block.span) }
            },
            DataType.TrackedSlice(SliceElement.Optional(payload), _) => try verify_payload(program, payload, block.span, true),
            DataType.Enumeration(id) | DataType.Place(Pointee.Enumeration(id), PointerAccess.Read) => {
                if enumeration(program, id).is_none() { throw InvalidIr(Violation.Enumeration, block.span) }
            },
            DataType.Outcome(outcome) => try verify_outcome(program, outcome, block.span),
            DataType.Optional(payload) => try verify_payload(program, payload, block.span, true),
            DataType.Place(Pointee.Scalar(scalar), _) => {
                if !scalar.has_scalar_storage() { throw InvalidIr(Violation.Parameter, block.span) }
            },
            _ => {}
        }
        if let present(site) = parameter.temporary_site(), live.insert(site, values.len()).is_present() {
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
                DataType.Scalar(scalar)
            },
            Operation.Float(scalar, bits) => {
                if !scalar.is_float() || (scalar.is(Scalar.F32) && bits > 0xffffffffu64) {
                    throw InvalidIr(Violation.Operand, span)
                }
                DataType.Scalar(scalar)
            },
            Operation.Negate(scalar, operand) => {
                if !scalar.is_float() || operand >= values.len() || !values[operand].is_scalar(scalar) {
                    throw InvalidIr(Violation.Operand, span)
                }
                DataType.Scalar(scalar)
            },
            Operation.TypeIdentity(identity) => {
                let valid = match identity {
                    TypeIdentity.Named(Pointee.Product(id)) => nominal_product(program, id).is_present(),
                    TypeIdentity.Slice(Pointee.Product(id)) => nominal_product(program, id).is_present() && !has_byte_tail(program, id),
                    TypeIdentity.Named(Pointee.Enumeration(id)) | TypeIdentity.Slice(Pointee.Enumeration(id)) =>
                        enumeration(program, id).is_present(),
                    _ => true
                }
                if !valid { throw InvalidIr(Violation.Operand, span) }
                DataType.Scalar(Scalar.U64)
            },
            Operation.Boolean(_) => DataType.Scalar(Scalar.Bool),
            Operation.EnumVariant(id, bits) => {
                let present(item) = enumeration(program, id) else { throw InvalidIr(Violation.Enumeration, span) }
                if item.variants.is_empty() {
                    if !item.tags.contains(bits) { throw InvalidIr(Violation.Operand, span) }
                } else {
                    if bits >= (item.variants.len() as u128) || !item.variants[bits as usize].types.is_empty() {
                        throw InvalidIr(Violation.Operand, span)
                    }
                }
                DataType.Enumeration(id)
            },
            Operation.ConstructVariant(id, variant, arguments) => {
                let present(item) = enumeration(program, id) else { throw InvalidIr(Violation.Enumeration, span) }
                if variant >= item.variants.len() { throw InvalidIr(Violation.Enumeration, span) }
                let fields = read item.variants[variant].types
                if arguments.len() != fields.len() { throw InvalidIr(Violation.ArgumentCount, span) }
                for index in 0usize..fields.len() {
                    let argument = arguments[index]
                    if argument >= values.len() || !compatible_operand(fields[index], values[argument]) {
                        throw InvalidIr(Violation.Operand, span)
                    }
                }
                DataType.Enumeration(id)
            },
            Operation.EnumTest(id, bits, operand) => {
                let present(item) = enumeration(program, id) else { throw InvalidIr(Violation.Enumeration, span) }
                let tag_ok = if item.variants.is_empty() { item.tags.contains(bits) }
                    else { item.tags.contains(bits) || bits < (item.variants.len() as u128) }
                if operand >= values.len() || !tag_ok ||
                    !(values[operand].is(DataType.Place(Pointee.Enumeration(id), PointerAccess.Read)) || compatible_operand(DataType.Enumeration(id), values[operand])) {
                    throw InvalidIr(Violation.Operand, span)
                }
                DataType.Scalar(Scalar.Bool)
            },
            Operation.StaticView(bytes, text) => {
                if text && invalid_utf8(bytes.as_slice()).is_present() { throw InvalidIr(Violation.Operand, span) }
                if text { DataType.Text(SliceBacking.Static) } else { DataType.TrackedSlice(SliceElement.Byte, SliceBacking.Static) }
            },
            Operation.StaticArrayIndex(array, index, offset) => {
                if array >= program.static_arrays.len() || index >= values.len() || !values[index].is_scalar(offset) ||
                    !(offset.is(Scalar.I32) || offset.is(Scalar.Usize)) {
                    throw InvalidIr(Violation.Operand, span)
                }
                DataType.Scalar(program.static_arrays[array].element)
            },
            Operation.StaticArrayView(array) => {
                if array >= program.static_arrays.len() || !program.static_arrays[array].static_storage {
                    throw InvalidIr(Violation.Operand, span)
                }
                let el = program.static_arrays[array].element
                if el.is(Scalar.U8) { DataType.TrackedSlice(SliceElement.Byte, SliceBacking.Static) }
                else { DataType.TrackedSlice(SliceElement.Scalar(el), SliceBacking.Static) }
            },
            Operation.SliceLength(operand) => {
                if operand >= values.len() || values[operand].temporary_site().is_present() {
                    throw InvalidIr(Violation.Operand, span)
                }
                let ok = values[operand].slice_element().is_present() || values[operand].is_text() ||
                    match values[operand] {
                        DataType.ByteSlicePointer(_) | DataType.ReadByteProduct(_) | DataType.Array(_) | DataType.Place(Pointee.Array(_), _) => true,
                        DataType.Place(Pointee.Product(id), _) => has_byte_tail(program, id),
                        DataType.Pointer(pt) => if let mettle_types.Pointee.Product(id) = pt.pointee { has_byte_tail(program, id) } else { false },
                        _ => false
                    }
                if !ok { throw InvalidIr(Violation.Operand, span) }
                DataType.Scalar(Scalar.Usize)
            },
            Operation.TextBytes(operand) => {
                if operand >= values.len() { throw InvalidIr(Violation.Operand, span) }
                if let present(backing) = values[operand].text_backing() {
                    backing.view(SliceElement.Byte)
                } else if let DataType.ReadByteProduct(_) | DataType.TrackedSlice(SliceElement.Byte, SliceBacking.Anonymous) | DataType.TrackedSlice(SliceElement.Byte, SliceBacking.Static) = values[operand] {
                    DataType.TrackedSlice(SliceElement.Byte, SliceBacking.Anonymous)
                } else {
                    throw InvalidIr(Violation.Operand, span)
                }
            },
            Operation.ByteParts(id, operand) => {
                let present(item) = product(program, id) else { throw InvalidIr(Violation.Product, span) }
                if !item.copyable || operand >= values.len() || item.fields.len() != 2usize || !item.fields[1usize].is_scalar(Scalar.Usize) {
                    throw InvalidIr(Violation.Operand, span)
                }
                let DataType.Pointer(pointer) = item.fields[0usize] else { throw InvalidIr(Violation.Operand, span) }
                let valid = match (pointer.access, values[operand]) {
                    (mettle_types.PointerAccess.Mut, DataType.ByteSlicePointer(mettle_types.PointerAccess.Mut) | DataType.MutableBytes(_)) => true,
                    (mettle_types.PointerAccess.Read, DataType.RawBytePointer(none) | DataType.ByteSlicePointer(_) | DataType.MutableBytes(_) | DataType.TrackedSlice(SliceElement.Byte, SliceBacking.Anonymous) | DataType.TrackedSlice(SliceElement.Byte, SliceBacking.Static)) => true,
                    _ => false
                }
                if !pointer.is_scalar_pointee(Scalar.U8) || !valid || values[operand].temporary_site().is_present() {
                    throw InvalidIr(Violation.Operand, span)
                }
                DataType.Product(id)
            },
            Operation.SliceIndex(base, index, scalar, element, writable) => {
                if base >= values.len() || values[base].temporary_site().is_present() ||
                    index >= values.len() || !values[index].is_scalar(scalar) ||
                    !(scalar.is(Scalar.I32) || scalar.is(Scalar.Usize)) {
                    throw InvalidIr(Violation.Operand, span)
                }
                let expected = if let present(el) = values[base].slice_element() { el }
                    else {
                        match values[base] {
                            DataType.ByteSlicePointer(_) | DataType.ReadByteProduct(_) => DataType.Scalar(Scalar.U8),
                            DataType.Place(Pointee.Product(id), _) => {
                                if !has_byte_tail(program, id) { throw InvalidIr(Violation.Operand, span) }
                                DataType.Scalar(Scalar.U8)
                            },
                            DataType.Pointer(pt) => {
                                if let mettle_types.Pointee.Product(id) = pt.pointee, has_byte_tail(program, id) { DataType.Scalar(Scalar.U8) }
                                else { throw InvalidIr(Violation.Operand, span) }
                            },
                            DataType.Array(arr) => DataType.Scalar(arr.element),
                            DataType.Place(Pointee.Array(arr), PointerAccess.Mut) => DataType.Scalar(arr.element),
                            DataType.Place(Pointee.Array(arr), PointerAccess.Read) => DataType.Scalar(arr.element),
                            _ => { throw InvalidIr(Violation.Operand, span) }
                        }
                    }
                if !expected.is(element) {
                    if writable || !expected.borrowed_field().is(element) { throw InvalidIr(Violation.Operand, span) }
                    element
                } else if is_owned(program, expected) {
                    throw InvalidIr(Violation.Ownership, span)
                } else if writable {
                    match values[base] {
                        DataType.MutableBytes(_) | DataType.ByteSlicePointer(mettle_types.PointerAccess.Mut) => DataType.Place(Pointee.Scalar(Scalar.U8), PointerAccess.Mut),
                        DataType.Place(Pointee.Array(arr), PointerAccess.Mut) => DataType.Place(Pointee.Scalar(arr.element), PointerAccess.Mut),
                        _ => { throw InvalidIr(Violation.Operand, span) }
                    }
                } else { expected }
            },
            Operation.SliceRange(base, lower, upper, inclusive, element) => {
                if base >= values.len() || lower >= values.len() || !values[lower].is_scalar(Scalar.Usize) ||
                    (inclusive && upper.is_none()) {
                    throw InvalidIr(Violation.Operand, span)
                }
                if let present(bound) = upper, bound >= values.len() || !values[bound].is_scalar(Scalar.Usize) {
                    throw InvalidIr(Violation.Operand, span)
                }
                var arr_result: DataType? = none
                let expected = if let present(el) = values[base].slice_element() { el }
                    else if values[base].is_text() { DataType.Scalar(Scalar.U8) }
                    else {
                        match values[base] {
                            DataType.ByteSlicePointer(_) | DataType.ReadByteProduct(_) => DataType.Scalar(Scalar.U8),
                            DataType.Place(Pointee.Product(id), _) => {
                                if !has_byte_tail(program, id) { throw InvalidIr(Violation.Operand, span) }
                                arr_result = present(DataType.TrackedSlice(SliceElement.Byte, SliceBacking.Anonymous))
                                DataType.Scalar(Scalar.U8)
                            },
                            DataType.Pointer(pt) => {
                                if let mettle_types.Pointee.Product(id) = pt.pointee, has_byte_tail(program, id) {
                                    arr_result = present(DataType.TrackedSlice(SliceElement.Byte, SliceBacking.Anonymous))
                                    DataType.Scalar(Scalar.U8)
                                } else { throw InvalidIr(Violation.Operand, span) }
                            },
                            DataType.Array(arr) => {
                                arr_result = present(if arr.element.is(Scalar.U8) { DataType.TrackedSlice(SliceElement.Byte, SliceBacking.Anonymous) } else { DataType.TrackedSlice(SliceElement.Scalar(arr.element), SliceBacking.Anonymous) })
                                DataType.Scalar(arr.element)
                            },
                            DataType.Place(Pointee.Array(arr), PointerAccess.Mut) => {
                                arr_result = present(if arr.element.is(Scalar.U8) { DataType.TrackedSlice(SliceElement.Byte, SliceBacking.Anonymous) } else { DataType.TrackedSlice(SliceElement.Scalar(arr.element), SliceBacking.Anonymous) })
                                DataType.Scalar(arr.element)
                            },
                            DataType.Place(Pointee.Array(arr), PointerAccess.Read) => {
                                arr_result = present(if arr.element.is(Scalar.U8) { DataType.TrackedSlice(SliceElement.Byte, SliceBacking.Anonymous) } else { DataType.TrackedSlice(SliceElement.Scalar(arr.element), SliceBacking.Anonymous) })
                                DataType.Scalar(arr.element)
                            },
                            _ => { throw InvalidIr(Violation.Operand, span) }
                        }
                    }
                if !expected.is(element) { throw InvalidIr(Violation.Operand, span) }
                if let present(site) = values[base].temporary_site() {
                    if !element.is_scalar(Scalar.U8) { throw InvalidIr(Violation.Operand, span) }
                    let present(slot) = live.remove(site) else { throw InvalidIr(Violation.Operand, span) }
                    if slot != base { throw InvalidIr(Violation.Operand, span) }
                }
                let bv = values[base]
                arr_result.or(bv)
            },
            Operation.StackSlice(site, element, operands) => {
                if is_owned(program, DataType.Product(element)) { throw InvalidIr(Violation.Ownership, span) }
                let slot_site = site
                if !array_sites.insert(slot_site) || operands.is_empty() || product(program, element).is_none() {
                    throw InvalidIr(Violation.Product, span)
                }
                let present(layout) = layouts[element.module_index][element.index] else { throw InvalidIr(Violation.Product, span) }
                if layout.address_only || !layout.object.array_fits(operands.len()) { throw InvalidIr(Violation.Product, span) }
                for operand in operands.as_slice() {
                    if operand >= values.len() || !values[operand].is(DataType.Product(element)) {
                        throw InvalidIr(Violation.ArgumentType, span)
                    }
                }
                DataType.TrackedSlice(SliceElement.Product(element), SliceBacking.Temporary(site))
            },
            Operation.SliceLiteral(element, operands) => {
                let expected = element.value_type()
                for operand in operands.as_slice() {
                    if operand >= values.len() || !compatible_operand(expected, values[operand]) {
                        throw InvalidIr(Violation.Operand, span)
                    }
                }
                SliceBacking.Anonymous.view(element)
            },
            Operation.Unit => DataType.Scalar(Scalar.Unit),
            Operation.BlackBox(ty, operand) => {
                if operand >= values.len() || !values[operand].is(ty) {
                    throw InvalidIr(Violation.Operand, span)
                }
                if let DataType.Scalar(Scalar.Never) | DataType.RawBytePointer(_) | DataType.OptionalCell(_, _) = ty {
                    throw InvalidIr(Violation.Operand, span)
                }
                if let present(site) = ty.temporary_site(), live.remove(site) != present(operand) {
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
                if value >= values.len() || !compatible_operand(ty, values[value]) {
                    throw InvalidIr(Violation.Ownership, span)
                }
                DataType.Scalar(Scalar.Unit)
            },
            Operation.MoveOwned(root) => try owned_root(function, root, span),
            Operation.OwnedOptionalPresent(root) => {
                let DataType.Optional(_) = try owned_root(function, root, span) else { throw InvalidIr(Violation.Operand, span) }
                DataType.Scalar(Scalar.Bool)
            },
            Operation.BorrowOwned(root, writable) => {
                let ty = try owned_root(function, root, span)
                let place = if writable {
                    if let present(p) = ty.as_place() { present(p) }
                    else if let DataType.RegionProduct(id, _) = ty { present(DataType.Place(Pointee.Product(id), PointerAccess.Mut)) }
                    else if let DataType.MutableBytes(_) | DataType.ByteSlicePointer(mettle_types.PointerAccess.Mut) | DataType.Pointer(_) | DataType.Optional(_) | DataType.Outcome(_) | DataType.Store(_) = ty { present(ty) }
                    else { none }
                } else {
                    if let present(p) = ty.as_read_place() { present(p) }
                    else if let DataType.RegionProduct(id, _) = ty { present(DataType.Place(Pointee.Product(id), PointerAccess.Read)) }
                    else if ty.is_text() || ty.is_byte_view() || ty.slice().is_present() || ty.is_receiver_borrow() || (if let DataType.Optional(_) | DataType.Outcome(_) | DataType.Pointer(_) | DataType.ByteSlicePointer(_) | DataType.MutableBytes(_) | DataType.Store(_) = ty { true } else { false }) { present(ty) }
                    else { none }
                }
                let present(result) = place else { throw InvalidIr(Violation.Ownership, span) }
                result
            },
            Operation.DropOwned(root) => {
                let _ = try owned_root(function, root, span)
                DataType.Scalar(Scalar.Unit)
            },
            Operation.SplitOwned(id, source, fields) => {
                let present(item) = nominal_product(program, id) else { throw InvalidIr(Violation.Product, span) }
                if item.copyable || item.byte_tail || item.destructor.is_present() {
                    throw InvalidIr(Violation.Ownership, span)
                }
                let source_type = try owned_root(function, source, span)
                let valid_source = if item.region_field.is_present() {
                    if let DataType.RegionProduct(product, _) = source_type { product.is(id) } else { false }
                } else { source_type.is(DataType.Product(id)) }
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
                DataType.Scalar(Scalar.Unit)
            },
            Operation.StoreOptionalField(id, member, place, operand) => {
                let present(item) = product(program, id) else { throw InvalidIr(Violation.Product, span) }
                if place >= values.len() || member >= item.fields.len() || !values[place].is(DataType.Place(Pointee.Product(id), PointerAccess.Mut)) {
                    throw InvalidIr(Violation.Operand, span)
                }
                let DataType.Optional(payload) = item.fields[member] else { throw InvalidIr(Violation.Operand, span) }
                if let present(value) = operand {
                    if value >= values.len() || !values[value].is(payload.value_type()) {
                        throw InvalidIr(Violation.Operand, span)
                    }
                }
                DataType.Scalar(Scalar.Unit)
            },
            Operation.BorrowOptionalField(id, member, place) => {
                let present(item) = product(program, id) else { throw InvalidIr(Violation.Product, span) }
                if place >= values.len() || member >= item.fields.len() || !values[place].is(DataType.Place(Pointee.Product(id), PointerAccess.Mut)) {
                    throw InvalidIr(Violation.Operand, span)
                }
                let DataType.Optional(CopyPayload.Product(target)) = item.fields[member] else {
                    throw InvalidIr(Violation.Operand, span)
                }
                DataType.Place(Pointee.Product(target), PointerAccess.Mut)
            },
            Operation.DropOptionalField(id, member, place) => {
                let present(item) = product(program, id) else { throw InvalidIr(Violation.Product, span) }
                if place >= values.len() || member >= item.fields.len() || !values[place].is(DataType.Place(Pointee.Product(id), PointerAccess.Mut)) {
                    throw InvalidIr(Violation.Operand, span)
                }
                let DataType.Optional(_) = item.fields[member] else { throw InvalidIr(Violation.Operand, span) }
                DataType.Scalar(Scalar.Unit)
            },
            Operation.LocalStorage(value, initial) => {
                let present(place) = value.as_place() else { throw InvalidIr(Violation.Operand, span) }
                if initial >= values.len() || !compatible_operand(value, values[initial]) {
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
                DataType.Array(array)
            },
            Operation.IntegerBigEndianBytes(scalar, operand) => {
                let width = scalar.integer_width()
                if width == 0u32 || operand >= values.len() || !values[operand].is_scalar(scalar) {
                    throw InvalidIr(Violation.Operand, span)
                }
                DataType.Array(ScalarArray(Scalar.U8, (width / 8u32) as usize))
            },
            Operation.RepeatArray(array, operand) => {
                if array.hosted_layout().is_none() || operand >= values.len() || !values[operand].is_scalar(array.element) {
                    throw InvalidIr(Violation.Operand, span)
                }
                DataType.Array(array)
            },
            Operation.ByteArrayView(site, count, operand, writable, descriptor) => {
                if operand >= values.len() { throw InvalidIr(Violation.Operand, span) }
                let present(DataType.Array(array)) = values[operand].stored_type() else {
                    throw InvalidIr(Violation.Operand, span)
                }
                if !array.element.is(Scalar.U8) || array.count != count { throw InvalidIr(Violation.Operand, span) }
                if writable && !values[operand].is(DataType.Place(Pointee.Array(array), PointerAccess.Mut)) { throw InvalidIr(Violation.Operand, span) }
                try scoped_byte_view(program, descriptor, site, writable, span)
            },
            Operation.ByteSliceReborrow(site, operand, writable, descriptor) => {
                if operand >= values.len() { throw InvalidIr(Violation.Operand, span) }
                match values[operand] {
                    DataType.MutableBytes(_) | DataType.ByteSlicePointer(mettle_types.PointerAccess.Mut) | DataType.ExclusiveByteDescriptor(_, _) => {},
                    _ => { throw InvalidIr(Violation.Operand, span) }
                }
                try scoped_byte_view(program, descriptor, site, writable, span)
            },
            Operation.IndexArray(array, base, index, offset) => {
                if array.hosted_layout().is_none() || base >= values.len() || index >= values.len() || !values[index].is_scalar(offset) ||
                    !(offset.is(Scalar.I32) || offset.is(Scalar.Usize)) {
                    throw InvalidIr(Violation.Operand, span)
                }
                match values[base] {
                    DataType.Place(Pointee.Array(found), PointerAccess.Mut) => {
                        if !array.is(found) { throw InvalidIr(Violation.Operand, span) }
                        DataType.Place(Pointee.Scalar(array.element), PointerAccess.Mut)
                    },
                    DataType.Place(Pointee.Array(found), PointerAccess.Read) => {
                        if !array.is(found) { throw InvalidIr(Violation.Operand, span) }
                        DataType.Place(Pointee.Scalar(array.element), PointerAccess.Read)
                    },
                    _ => { throw InvalidIr(Violation.Operand, span) }
                }
            },
            Operation.StaticAddress(id) => {
                if id.index >= program.statics.len() { throw InvalidIr(Violation.Operand, span) }
                match program.statics[id.index].initializer {
                    mettle_types.StaticInitializer.Scalar(scalar, _) | mettle_types.StaticInitializer.MutableScalar(scalar, _) => DataType.Place(Pointee.Scalar(scalar), PointerAccess.Read),
                    mettle_types.StaticInitializer.AtomicNull(scalar) => DataType.ReadAtomicPointer(scalar),
                    mettle_types.StaticInitializer.EmptyOptionalCell(payload) => DataType.OptionalCell(payload, PointerAccess.Read)
                }
            },
            Operation.ProjectOptionalCell(place) => {
                if place >= values.len() { throw InvalidIr(Violation.Operand, span) }
                let DataType.OptionalCell(payload, PointerAccess.Read) = values[place] else { throw InvalidIr(Violation.Operand, span) }
                DataType.OptionalCell(payload, PointerAccess.Mut)
            },
            Operation.ReplaceOptionalCell(payload, pointer, source) => {
                if pointer >= values.len() || !values[pointer].is(DataType.OptionalCell(payload, PointerAccess.Mut)) {
                    throw InvalidIr(Violation.Operand, span)
                }
                let optional = DataType.Optional(CopyPayload.Product(payload))
                if !(try owned_root(function, source, span)).is(optional) { throw InvalidIr(Violation.Ownership, span) }
                DataType.Scalar(Scalar.Unit)
            },
            Operation.AtomicOrder(_) => DataType.AtomicOrdering,
            Operation.AtomicLoad(address, order) => {
                if address >= values.len() || order >= values.len() || !values[order].is(DataType.AtomicOrdering) {
                    throw InvalidIr(Violation.Operand, span)
                }
                match values[address] {
                    DataType.ReadAtomicPointer(pointee) =>
                        DataType.Pointer(mettle_types.ThinPointer(mettle_types.PointerAccess.Mut, Pointee.Scalar(pointee))),
                    DataType.Place(Pointee.Scalar(sc), _) => {
                        if !sc.is(Scalar.Bool) && sc.integer_width() == 0u32 { throw InvalidIr(Violation.Operand, span) }
                        DataType.Scalar(sc)
                    },
                    _ => throw InvalidIr(Violation.Operand, span)
                }
            },
            Operation.AtomicCompareExchange(address, expected, desired, success_order, failure_order) => {
                if address >= values.len() || expected >= values.len() || desired >= values.len() ||
                    success_order >= values.len() || failure_order >= values.len() {
                    throw InvalidIr(Violation.Operand, span)
                }
                if !values[success_order].is(DataType.AtomicOrdering) || !values[failure_order].is(DataType.AtomicOrdering) {
                    throw InvalidIr(Violation.Operand, span)
                }
                match values[address] {
                    DataType.ReadAtomicPointer(pointee) => {
                        let pointer = mettle_types.ThinPointer(mettle_types.PointerAccess.Mut, Pointee.Scalar(pointee))
                        let ty = DataType.Pointer(pointer)
                        if !values[expected].is(ty) || !values[desired].is(ty) {
                            throw InvalidIr(Violation.Operand, span)
                        }
                        let payload = EffectPayload.Pointer(pointer)
                        DataType.Outcome(OutcomeType(payload, payload))
                    },
                    DataType.Place(Pointee.Scalar(sc), _) => {
                        if (!sc.is(Scalar.Bool) && sc.integer_width() == 0u32) ||
                            !values[expected].is_scalar(sc) || !values[desired].is_scalar(sc) {
                            throw InvalidIr(Violation.Operand, span)
                        }
                        let payload = EffectPayload.Value(CopyPayload.Scalar(sc))
                        DataType.Outcome(OutcomeType(payload, payload))
                    },
                    _ => throw InvalidIr(Violation.Operand, span)
                }
            },
            Operation.LoadStorage(place) => {
                let value = try verify_place(values, place, span)
                if is_owned(program, value) { throw InvalidIr(Violation.Ownership, span) }
                value
            },
            Operation.StoreStorage(place, operand) => {
                let stored = try verify_place(values, place, span)
                if is_owned(program, stored) { throw InvalidIr(Violation.Ownership, span) }
                if values[place].is_read_place() || operand >= values.len() || !stored.is(values[operand]) {
                    throw InvalidIr(Violation.Operand, span)
                }
                DataType.Scalar(Scalar.Unit)
            },
            Operation.ProjectByteTail(id, operand) => {
                if !has_byte_tail(program, id) || operand >= values.len() {
                    throw InvalidIr(Violation.Operand, span)
                }
                let ok = values[operand].is(DataType.ReadByteProduct(id)) || values[operand].is_byte_view() || values[operand].is_text() ||
                    match values[operand] {
                        DataType.Product(p) | DataType.Place(Pointee.Product(p), _) => p.is(id),
                        DataType.MutableBytes(_) | DataType.ByteSlicePointer(_) => true,
                        _ => false
                    }
                if !ok { throw InvalidIr(Violation.Operand, span) }
                DataType.TrackedSlice(SliceElement.Byte, SliceBacking.Anonymous)
            },
            Operation.ByteFromRef(operand) => {
                if operand >= values.len() { throw InvalidIr(Violation.Operand, span) }
                let ok = values[operand].is_byte_view() || values[operand].is_text() ||
                    (if let DataType.MutableBytes(_) | DataType.ByteSlicePointer(_) | DataType.ReadByteProduct(_) = values[operand] { true } else { false })
                if !ok { throw InvalidIr(Violation.Operand, span) }
                DataType.RawBytePointer(none)
            },
            Operation.ByteSliceToRaw(access, operand) => {
                if operand >= values.len() { throw InvalidIr(Violation.Operand, span) }
                let allowed = match values[operand] {
                    DataType.MutableBytes(_) | DataType.ByteSlicePointer(mettle_types.PointerAccess.Mut) => true,
                    other => access as u32 == mettle_types.PointerAccess.Read as u32 && (other.is_byte_view() || other.is_text() || other.slice().is_present() || (if let DataType.ByteSlicePointer(_) | DataType.ReadByteProduct(_) | DataType.RawBytePointer(_) = other { true } else { false }))
                }
                if !allowed { throw InvalidIr(Violation.Operand, span) }
                DataType.ByteSlicePointer(access)
            },
            Operation.RawToByteSlice(operand) => {
                if operand >= values.len() { throw InvalidIr(Violation.Operand, span) }
                let ok = match values[operand] {
                    DataType.ByteSlicePointer(_) | DataType.RawBytePointer(_) => true,
                    DataType.Product(id) => {
                        if let present(item) = nominal_product(program, id) {
                            item.copyable && item.fields.len() == 2usize &&
                                (if let DataType.Pointer(pointer) = item.fields[0usize] { pointer.is_scalar_pointee(Scalar.U8) } else { false }) &&
                                item.fields[1usize].is_scalar(Scalar.Usize)
                        } else { false }
                    },
                    _ => false
                }
                if !ok { throw InvalidIr(Violation.Operand, span) }
                DataType.TrackedSlice(SliceElement.Byte, SliceBacking.Anonymous)
            },
            Operation.ByteTransmute(id, operand) => {
                if !has_byte_tail(program, id) || operand >= values.len() ||
                    !values[operand].is(DataType.RawBytePointer(none)) {
                    throw InvalidIr(Violation.Operand, span)
                }
                DataType.RawBytePointer(present(id))
            },
            Operation.ByteReborrow(id, operand) => {
                if !has_byte_tail(program, id) || operand >= values.len() ||
                    !values[operand].is(DataType.RawBytePointer(present(id))) {
                    throw InvalidIr(Violation.Operand, span)
                }
                DataType.ReadByteProduct(id)
            },
            Operation.ProjectStorage(id, member, operand) => {
                let present(item) = nominal_product(program, id) else { throw InvalidIr(Violation.Product, span) }
                if operand >= values.len() || member >= item.fields.len() { throw InvalidIr(Violation.Operand, span) }
                let base = values[operand]
                let is_read = if let present(stored) = base.stored_type() {
                    if !stored.is(DataType.Product(id)) { throw InvalidIr(Violation.Operand, span) }
                    base.is_read_place()
                } else if let DataType.Pointer(pt) = base, let mettle_types.Pointee.Product(p) = pt.pointee, p.is(id) {
                    if let mettle_types.PointerAccess.Read = pt.access { true } else { false }
                } else { throw InvalidIr(Violation.Operand, span) }
                let member_type = item.fields[member]
                let result = if is_read {
                    if let present(place) = member_type.as_read_place() { present(place) }
                    else if let DataType.RegionProduct(p, _) = member_type { present(DataType.Place(Pointee.Product(p), PointerAccess.Read)) }
                    else if let DataType.Optional(CopyPayload.Product(p)) = member_type { present(DataType.OptionalCell(p, PointerAccess.Mut)) }
                    else { none }
                } else {
                    if let present(place) = member_type.as_place() { present(place) }
                    else if let DataType.RegionProduct(p, _) = member_type { present(DataType.Place(Pointee.Product(p), PointerAccess.Mut)) }
                    else if let DataType.Optional(CopyPayload.Product(p)) = member_type { present(DataType.OptionalCell(p, PointerAccess.Mut)) }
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
                DataType.OptionalCell(payload_prod, PointerAccess.Mut)
            },
            Operation.LoadField(id, member, operand) => {
                let present(item) = nominal_product(program, id) else { throw InvalidIr(Violation.Product, span) }
                if operand >= values.len() || member >= item.fields.len() { throw InvalidIr(Violation.Operand, span) }
                let base_ok = if let present(stored) = values[operand].stored_type() { stored.is(DataType.Product(id)) }
                    else if let DataType.Pointer(pt) = values[operand], let mettle_types.Pointee.Product(p) = pt.pointee { p.is(id) }
                    else { false }
                if !base_ok { throw InvalidIr(Violation.Operand, span) }
                let field = item.fields[member]
                if let DataType.Product(nested) = field,
                    let present(inner) = nominal_product(program, nested), inner.region_field.is_present() {
                    throw InvalidIr(Violation.Product, span)
                }
                if item.region_field.is_present(), let DataType.Place(Pointee.Product(target), PointerAccess.Mut) = field {
                    if values[operand].is(DataType.Place(Pointee.Product(id), PointerAccess.Mut)) { field }
                    else { DataType.Place(Pointee.Product(target), PointerAccess.Read) }
                } else if is_owned(program, field) {
                    if let DataType.Optional(CopyPayload.Product(p)) = field { DataType.OptionalCell(p, PointerAccess.Mut) }
                    else if let present(place) = field.as_place() { place }
                    else { field }
                } else { field }
            },
            Operation.Arithmetic(_, scalar, left, right) => {
                if scalar.is_float() {
                    if left >= values.len() || right >= values.len() ||
                        !values[left].is_scalar(scalar) || !values[right].is_scalar(scalar) {
                        throw InvalidIr(Violation.Operand, span)
                    }
                    DataType.Scalar(scalar)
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
                DataType.Scalar(Scalar.U32)
            },
            Operation.Bitwise(_, scalar, left, right) => {
                if scalar.is(Scalar.Bool) {
                    if left >= values.len() || right >= values.len() ||
                        !values[left].is_scalar(Scalar.Bool) || !values[right].is_scalar(Scalar.Bool) {
                        throw InvalidIr(Violation.Operand, span)
                    }
                    DataType.Scalar(Scalar.Bool)
                } else {
                    try verify_integer_operands(values, scalar, scalar, left, right, span)
                }
            },
            Operation.Shift(_, scalar, count, left, right) =>
                try verify_integer_operands(values, scalar, count, left, right, span),
            Operation.Cast(source, target, operand) => {
                let enum_id: EnumId? = if operand < values.len() {
                    match values[operand] {
                        DataType.Enumeration(id) | DataType.Place(Pointee.Enumeration(id), PointerAccess.Read) => present(id),
                        _ => none
                    }
                } else { none }
                let valid_src = operand < values.len() && (values[operand].is(DataType.Scalar(source)) ||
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
                DataType.Scalar(target)
            },
            Operation.PointerAdd(scalar, base, offset) => {
                if offset >= values.len() || !values[offset].is_scalar(Scalar.Usize) || base >= values.len() {
                    throw InvalidIr(Violation.Operand, span)
                }
                let DataType.Pointer(pointer) = values[base] else { throw InvalidIr(Violation.Operand, span) }
                if !scalar.has_scalar_storage() || !pointer.is_scalar_pointee(scalar) { throw InvalidIr(Violation.Operand, span) }
                values[base]
            },
            Operation.NullPointer(pointer) => {
                try verify_thin_pointer(program, pointer, span)
                DataType.Pointer(pointer)
            },
            Operation.PointerEqual(_, left, right) => {
                if left >= values.len() || right >= values.len() { throw InvalidIr(Violation.Operand, span) }
                let DataType.Pointer(_) = values[left] else { throw InvalidIr(Violation.Operand, span) }
                let DataType.Pointer(_) = values[right] else { throw InvalidIr(Violation.Operand, span) }
                DataType.Scalar(Scalar.Bool)
            },
            Operation.PointerCast(target, operand) => {
                if operand >= values.len() || !target.has_scalar_storage() { throw InvalidIr(Violation.Operand, span) }
                let access = match values[operand] {
                    DataType.Pointer(pointer) => pointer.access,
                    DataType.ByteSlicePointer(access) => access,
                    DataType.RawBytePointer(_) => mettle_types.PointerAccess.Read,
                    _ => { throw InvalidIr(Violation.Operand, span) }
                }
                DataType.Pointer(mettle_types.ThinPointer(access, mettle_types.Pointee.Scalar(target)))
            },
            Operation.PointerReadUnaligned(scalar, operand) => {
                if operand >= values.len() { throw InvalidIr(Violation.Operand, span) }
                let DataType.Pointer(pointer) = values[operand] else { throw InvalidIr(Violation.Operand, span) }
                if !scalar.has_scalar_storage() || !pointer.is_scalar_pointee(scalar) { throw InvalidIr(Violation.Operand, span) }
                DataType.Scalar(scalar)
            },
            Operation.Ext(ext) => try verify_ext_op(program, block, values, ext, span),
            Operation.Compare(_, scalar, left, right) => {
                if left >= values.len() || right >= values.len() ||
                    !values[left].is(DataType.Scalar(scalar)) || !values[right].is(DataType.Scalar(scalar)) {
                    throw InvalidIr(Violation.Operand, span)
                }
                DataType.Scalar(Scalar.Bool)
            },
            Operation.FunctionAddress(target, contract) => {
                let present(callee) = lookup(program, target) else { throw InvalidIr(Violation.CallTarget, span) }
                if contract >= program.callables.len() || callee.c_symbol.is_present() ||
                    callee.track_caller || is_destructor(program, target, callee) {
                    throw InvalidIr(Violation.CallTarget, span)
                }
                try verify_callable(program, contract, span)
                let signature = read program.callables[contract]
                if callee.unsafe_call && !signature.unsafe_call {
                    throw InvalidIr(Violation.CallTarget, span)
                }
                let effect_matches = match (callee.error, signature.error) {
                    (none, none) => true,
                    (present(actual), present(error)) => actual.is(error.value_type()),
                    _ => false
                }
                let result_matches = if let present(o) = signature.outcome { callee.result.is(DataType.Outcome(o)) }
                    else { callee.result.is_scalar(signature.result) }
                if !effect_matches || !result_matches || callee.parameters.len() != signature.parameters.len() {
                    throw InvalidIr(Violation.CallTarget, span)
                }
                for index in 0usize..signature.parameters.len() {
                    if !callee.parameters[index].is(signature.parameters[index]) {
                        throw InvalidIr(Violation.CallTarget, span)
                    }
                }
                DataType.Callable(contract)
            },
            Operation.EraseView(table, place) => {
                if place >= values.len() || !erasable_place(values[place]) { throw InvalidIr(Violation.Operand, span) }
                try verify_erased_table(program, table, span)
                DataType.Erased(table.shape)
            },
            Operation.ErasedData(subject, pointer) => {
                try verify_erased_subject(program, values, subject, span)
                DataType.Pointer(pointer)
            },
            Operation.ErasedSize(subject) | Operation.ErasedAlign(subject) => {
                try verify_erased_subject(program, values, subject, span)
                DataType.Scalar(Scalar.Usize)
            },
            Operation.ErasedDrop(subject) => {
                try verify_erased_subject(program, values, subject, span)
                DataType.Scalar(Scalar.Unit)
            },
            Operation.ErasedCall(subject, method, arguments) => {
                if subject >= values.len() { throw InvalidIr(Violation.CallTarget, span) }
                let DataType.Erased(shape) = values[subject] else { throw InvalidIr(Violation.CallTarget, span) }
                if shape >= program.erased.len() || method >= program.erased[shape].methods.len() {
                    throw InvalidIr(Violation.CallTarget, span)
                }
                let signature = read program.erased[shape].methods[method]
                if arguments.len() != signature.parameters.len() { throw InvalidIr(Violation.ArgumentCount, span) }
                for index in 0usize..arguments.len() {
                    if arguments[index] >= values.len() || !signature.parameters[index].accepts(values[arguments[index]]) {
                        throw InvalidIr(Violation.ArgumentType, span)
                    }
                }
                signature.result
            },
            Operation.ErasedUpcast(subject, parent) => {
                if subject >= values.len() { throw InvalidIr(Violation.Operand, span) }
                let DataType.Erased(shape) = values[subject] else { throw InvalidIr(Violation.Operand, span) }
                if shape >= program.erased.len() || parent >= program.erased[shape].parents.len() {
                    throw InvalidIr(Violation.Operand, span)
                }
                DataType.Erased(program.erased[shape].parents[parent])
            },
            Operation.IndirectCall(target, contract, arguments, capturing) => {
                let (result, effect) = try verify_indirect(program, values, target, contract, arguments, span)
                if capturing, let present(error) = effect {
                    let present(ok_p) = result.effect_payload() else { throw InvalidIr(Violation.Effect, span) }
                    DataType.Outcome(OutcomeType(ok_p, error.as_effect()))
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
                let DataType.Place(Pointee.Product(owner), PointerAccess.Mut) = function.parameters[0usize] else { throw InvalidIr(Violation.Ownership, span) }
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
                let ok = if let present(p) = result.effect_payload() { p }
                    else if result.is_scalar(Scalar.Never) { EffectPayload.Value(CopyPayload.Scalar(Scalar.Unit)) }
                    else if result.is_text() || result.is_byte_view() || result.slice().is_present() ||
                        (if let DataType.MutableBytes(_) | DataType.ReadByteProduct(_) = result { true } else { false }) {
                        EffectPayload.Value(CopyPayload.Text)
                    } else if result.stored_type().is_present() {
                        EffectPayload.Pointer(mettle_types.ThinPointer(mettle_types.PointerAccess.Read, Pointee.Scalar(Scalar.U8)))
                    } else { throw InvalidIr(Violation.Effect, span) }
                let present(err) = error.effect_payload() else { throw InvalidIr(Violation.Effect, span) }
                let outcome = OutcomeType(ok, err)
                try verify_outcome(program, outcome, span)
                DataType.Outcome(outcome)
            },
            Operation.ConstructOutcome(outcome, failed, value) => {
                try verify_outcome(program, outcome, span)
                let payload = if failed { outcome.err } else { outcome.ok }
                if value >= values.len() || !compatible_operand(payload.value_type(), values[value]) {
                    throw InvalidIr(Violation.Operand, span)
                }
                DataType.Outcome(outcome)
            },
            Operation.ConstructOptional(payload, value) => {
                try verify_payload(program, payload, span, true)
                if let present(slot) = value, (slot >= values.len() || !compatible_operand(payload.value_type(), values[slot])) {
                    throw InvalidIr(Violation.Operand, span)
                }
                DataType.Optional(payload)
            },
            Operation.InlineAssembly(assembly) => try verify_assembly(values, assembly, span),
            Operation.AssemblyOutput(source, output) => {
                let start = block.parameters.len()
                if source < start || source >= values.len() { throw InvalidIr(Violation.Operand, span) }
                match read block.instructions[source - start].operation {
                    Operation.InlineAssembly(assembly) => {
                        if output >= assembly.outputs.len() { throw InvalidIr(Violation.Operand, span) }
                        DataType.Scalar(assembly.outputs[output].0)
                    },
                    _ => { throw InvalidIr(Violation.Operand, span) }
                }
            },
            Operation.CallerLocation(id) => {
                let present(item) = product(program, id) else { throw InvalidIr(Violation.Product, span) }
                if !item.copyable || item.fields.len() != 3usize || !item.fields[0usize].is(DataType.TrackedSlice(SliceElement.Byte, SliceBacking.Static)) ||
                    !item.fields[1usize].is(DataType.Scalar(Scalar.U64)) || !item.fields[2usize].is(DataType.Scalar(Scalar.U64)) {
                    throw InvalidIr(Violation.Product, span)
                }
                DataType.Product(id)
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
                    match field {
                        DataType.Scalar(scalar) => {
                            if !scalar.has_scalar_storage() { throw InvalidIr(Violation.Product, span) }
                        },
                        DataType.Array(_) => {},
                        _ => { throw InvalidIr(Violation.Product, span) }
                    }
                    let argument = arguments[index]
                    if argument >= values.len() || !values[argument].is(field) {
                        throw InvalidIr(Violation.ArgumentType, span)
                    }
                }
                DataType.Place(Pointee.Product(id), PointerAccess.Mut)
            },
            Operation.InitializeResultField(id, member, operand) => {
                let field = try result_field(program, constructed, id, member, span)
                if operand >= values.len() || !values[operand].is(field) {
                    throw InvalidIr(Violation.ArgumentType, span)
                }
                DataType.Scalar(Scalar.Unit)
            },
            Operation.ReadResultField(id, member) => {
                let field = try result_field(program, constructed, id, member, span)
                if let DataType.Array(array) = field { DataType.Place(Pointee.Array(array), PointerAccess.Read) }
                else { field }
            },
            Operation.FinishResult => {
                let present(result) = constructed else { throw InvalidIr(Violation.Return, span) }
                let returned = match read block.terminator {
                    Terminator.Return(slot) => slot,
                    _ => { throw InvalidIr(Violation.Return, span) }
                }
                if returned != values.len() || values.len() + 1usize != block.parameters.len() + block.instructions.len() {
                    throw InvalidIr(Violation.Return, span)
                }
                DataType.Place(Pointee.Product(result), PointerAccess.Mut)
            },
            Operation.Construct(id, arguments) => {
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
                    let regional_source = if item.regional_text(index) {
                        let present(origin) = actual.text_backing() else { throw InvalidIr(Violation.ArgumentType, span) }
                        present(origin)
                    } else if item.regional_slice(index).is_present() {
                        let present(origin) = item.fields[index].call_backing(actual) else { throw InvalidIr(Violation.ArgumentType, span) }
                        present(origin)
                    } else if item.region_field.is_present(), let DataType.Place(Pointee.Product(_), PointerAccess.Mut) = item.fields[index] {
                        if !item.fields[index].is(actual) { throw InvalidIr(Violation.ArgumentType, span) }
                        let backing = read_backing(program, block, values, argument)
                        let SliceBacking.Parameter(_) = backing else { throw InvalidIr(Violation.ArgumentType, span) }
                        present(backing)
                    } else if item.region_field.is_present(), let DataType.Place(Pointee.Product(_), PointerAccess.Read) = item.fields[index],
                        compatible_operand(item.fields[index], actual) {
                        present(read_backing(program, block, values, argument))
                    } else if let DataType.Product(nested) = item.fields[index],
                        let present(inner) = nominal_product(program, nested), inner.region_field.is_present() {
                        let DataType.RegionProduct(found, origin) = actual else { throw InvalidIr(Violation.ArgumentType, span) }
                        if !found.is(nested) { throw InvalidIr(Violation.ArgumentType, span) }
                        present(origin)
                    } else if item.region_field == present(index), let DataType.Product(nested) = item.fields[index],
                        let present(inner) = nominal_product(program, nested),
                        !inner.copyable && !inner.byte_tail && inner.destructor.is_none() && inner.region_field.is_none() &&
                        inner.fields.len() == 2usize &&
                        inner.fields[0usize].is(DataType.Pointer(mettle_types.ThinPointer(mettle_types.PointerAccess.Mut, mettle_types.Pointee.Scalar(Scalar.U8)))) &&
                        (if let DataType.Callable(_) = inner.fields[1usize] { true } else { false }) {
                        if !actual.is(DataType.Product(nested)) || argument < block.parameters.len() {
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
                    } else if !compatible_operand(item.fields[index], actual) {
                        throw InvalidIr(Violation.ArgumentType, span)
                    }
                }
                if item.region_field.is_present() { DataType.RegionProduct(id, backing) } else { DataType.Product(id) }
            },
            Operation.Project(id, member, operand) => {
                let present(item) = nominal_product(program, id) else { throw InvalidIr(Violation.Product, span) }
                if member >= item.fields.len() || operand >= values.len() || item.byte_tail {
                    throw InvalidIr(Violation.Operand, span)
                }
                if let DataType.Array(_) = item.fields[member] { throw InvalidIr(Violation.Operand, span) }
                if item.region_field.is_present() {
                    if let DataType.RegionProduct(actual, backing) = values[operand] {
                        if !actual.is(id) { throw InvalidIr(Violation.Operand, span) }
                        if let SliceBacking.Temporary(_) = backing { throw InvalidIr(Violation.Operand, span) }
                        if item.regional_text(member) {
                            let present(text) = backing.text_view() else { throw InvalidIr(Violation.Operand, span) }
                            text
                        } else if let present(element) = item.regional_slice(member) {
                            backing.view(element)
                        } else if let DataType.Place(Pointee.Product(target), PointerAccess.Mut) = item.fields[member] {
                            DataType.Place(Pointee.Product(target), PointerAccess.Read)
                        } else { item.fields[member] }
                    } else if compatible_operand(DataType.Product(id), values[operand]) {
                        item.fields[member]
                    } else { throw InvalidIr(Violation.Operand, span) }
                } else {
                    if is_owned(program, item.fields[member]) { throw InvalidIr(Violation.Ownership, span) }
                    if !compatible_operand(DataType.Product(id), values[operand]) { throw InvalidIr(Violation.Operand, span) }
                    item.fields[member]
                }
            }
        }
        try verify_value_storage(program, layouts, result, span)
        if let present(site) = result.temporary_site(), live.insert(site, values.len()).is_present() {
            throw InvalidIr(Violation.Operand, span)
        }
        values.push(result)
    }
    try verify_terminator(program, function, block, values, mut live, constructed)
}

fn result_field(read program: Program, constructed: ProductId?, id: ProductId, field: usize, span: Span): DataType throws InvalidIr {
    let present(result) = constructed else { throw InvalidIr(Violation.Return, span) }
    if !result.is(id) { throw InvalidIr(Violation.Product, span) }
    let present(item) = product(program, result) else { throw InvalidIr(Violation.Product, span) }
    if field >= item.fields.len() { throw InvalidIr(Violation.Operand, span) }
    item.fields[field]
}

fn verify_cell_return_source(read program: Program, read function: Function, read reachable: List<bool>,
    source: usize): Unit throws InvalidIr {
    var predecessors = with_capacity<List<usize>>(function.blocks.len())
    var pending = List<(usize, usize)>()
    var seen = Set<(usize, usize)>()
    for _ in function.blocks.as_slice() { predecessors.push(List<usize>()) }
    for index in 0usize..function.blocks.len() {
        let block = read function.blocks[index]
        if !reachable[index] { throw InvalidIr(Violation.UnreachableBlock, block.span) }
        match read block.terminator {
            Terminator.Return(value) => pending.push((index, value)),
            _ => {}
        }
        let (first, second) = successors(block.terminator)
        for successor in [first, second] {
            if let present(next) = successor {
                let previous = index
                predecessors[next].push(previous)
            }
        }
    }
    while let present((index, value)) = pending.pop() {
        if !seen.insert((index, value)) { continue }
        let block = read function.blocks[index]
        let parameters = block.parameters.len()
        if value >= parameters {
            match read block.instructions[value - parameters].operation {
                Operation.Parameter(actual) if actual == source => {},
                Operation.BlackBox(_, operand) => pending.push((index, operand)),
                Operation.Call(target, arguments) => {
                    let present(callee) = lookup(program, target) else { throw InvalidIr(Violation.Return, block.span) }
                    let present(argument) = cell_result_source(callee) else { throw InvalidIr(Violation.Return, block.span) }
                    pending.push((index, arguments[argument]))
                },
                _ => { throw InvalidIr(Violation.Return, block.span) }
            }
            continue
        }
        for previous in predecessors[index].as_slice() {
            let predecessor = read function.blocks[previous]
            let argument = match read predecessor.terminator {
                Terminator.Jump(edge) =>
                    if value < edge.arguments.len() { present(edge.arguments[value]) } else { none },
                Terminator.Branch(_, yes, no) | Terminator.SwitchOutcome(_, _, yes, no) | Terminator.SwitchOptional(_, _, yes, no) | Terminator.SwitchOwnedOutcome(_, _, _, _, yes, no) | Terminator.SwitchOwnedOptional(_, _, _, yes, no) | Terminator.BranchVariant(_, _, _, yes, no) | Terminator.BranchOwnedVariant(_, _, _, _, yes, no) => {
                    let edge = if yes.block == index { read yes } else { read no }
                    if value < edge.arguments.len() { present(edge.arguments[value]) } else { none }
                },
                Terminator.Invoke(_, _, yes, no, _) => {
                    let edge = if no.block == index { read no } else { yes.as_view().or_panic() }
                    if value < edge.arguments.len() { present(edge.arguments[value]) } else { none }
                },
                Terminator.BranchReadVariant(_, _, _, yes, no) => {
                    let edge = if yes.block == index { read yes } else { read no }
                    let prefix = parameters - edge.arguments.len()
                    if value >= prefix { present(edge.arguments[value - prefix]) } else { none }
                },
                Terminator.BranchOptionalCell(_, pointer, yes, no) => {
                    if no.block == index { present(no.arguments[value]) }
                    else if value != 0usize { present(yes.arguments[value - 1usize]) }
                    else {
                        let prefix = predecessor.parameters.len()
                        if pointer < prefix { throw InvalidIr(Violation.Return, block.span) }
                        let cell = match read predecessor.instructions[pointer - prefix].operation {
                            Operation.ProjectOptionalCell(cell) => cell,
                            _ => { throw InvalidIr(Violation.Return, block.span) }
                        }
                        pending.push((previous, cell))
                        continue
                    }
                },
                _ => none
            }
            let present(slot) = argument else { throw InvalidIr(Violation.Return, block.span) }
            pending.push((previous, slot))
        }
    }
}

fn verify_function(read program: Program, read layouts: List<List<LayoutFacts?>>, id: FunctionId,
    read function: Function, ownership: bool): Unit throws InvalidIr {
    if function.blocks.is_empty() || !function.blocks[0usize].parameters.is_empty() {
        throw InvalidIr(Violation.Entry, function.span)
    }
    if let DataType.Array(_) | DataType.ReadAtomicPointer(_) | DataType.OptionalCell(_, _) = function.result {
        throw InvalidIr(Violation.Return, function.span)
    }
    try verify_value_storage(program, layouts, function.result, function.span)
    for root in function.owned.as_slice() {
        try verify_value_storage(program, layouts, root.value_type, function.span)
    }
    if let DataType.Pointer(pointer) = function.result { try verify_thin_pointer(program, pointer, function.span) }
    if let DataType.Callable(id) = function.result { try verify_callable(program, id, function.span) }
    if let DataType.Store(id) = function.result {
        if !program.types.contains(id) || mettle_types.store.layout.object_layout(program.types, id).is_none() {
            throw InvalidIr(Violation.Return, function.span)
        }
    }
    var region_parameter: usize? = none
    for index in 0usize..function.parameters.len() {
        let parameter = function.parameters[index]
        try verify_value_storage(program, layouts, parameter, function.span)
        if let DataType.Callable(id) = parameter { try verify_callable(program, id, function.span) }
        if parameter.is_scalar(Scalar.Never) { throw InvalidIr(Violation.Parameter, function.span) }
        match parameter {
            DataType.Pointer(pointer) => try verify_thin_pointer(program, pointer, function.span),
            DataType.ReadAtomicPointer(scalar) => {
                if !scalar.has_scalar_storage() || function.c_symbol.is_present() {
                    throw InvalidIr(Violation.Parameter, function.span)
                }
            },
            DataType.OptionalCell(_, PointerAccess.Read) => {
                if function.c_symbol.is_present() { throw InvalidIr(Violation.Parameter, function.span) }
            },
            DataType.RawBytePointer(_) | DataType.OptionalCell(_, PointerAccess.Mut) | DataType.Array(_) => {
                throw InvalidIr(Violation.Parameter, function.span)
            },
            DataType.Place(Pointee.Enumeration(id), PointerAccess.Read) => {
                if enumeration(program, id).is_none() { throw InvalidIr(Violation.Enumeration, function.span) }
            },
            DataType.Place(Pointee.Array(array), _) => {
                if array.hosted_layout().is_none() { throw InvalidIr(Violation.Parameter, function.span) }
            },
            DataType.Product(id) | DataType.Place(Pointee.Product(id), _) | DataType.TrackedSlice(SliceElement.Product(id), SliceBacking.Anonymous) => {
                if nominal_product(program, id).is_none() { throw InvalidIr(Violation.Product, function.span) }
            },
            DataType.ReadByteProduct(id) => {
                if !has_byte_tail(program, id) { throw InvalidIr(Violation.Product, function.span) }
            },
            DataType.TrackedSlice(element, backing) => {
                match backing {
                    SliceBacking.Parameter(_) | SliceBacking.Anonymous | SliceBacking.Static => {},
                    _ => { throw InvalidIr(Violation.Parameter, function.span) }
                }
                match element {
                    SliceElement.Product(id) => {
                        if nominal_product(program, id).is_none() { throw InvalidIr(Violation.Product, function.span) }
                    },
                    SliceElement.Enumeration(id) => {
                        if enumeration(program, id).is_none() { throw InvalidIr(Violation.Enumeration, function.span) }
                    },
                    SliceElement.Optional(payload) => try verify_payload(program, payload, function.span, true),
                    SliceElement.Store(id) => {
                        if !program.types.contains(id) || mettle_types.store.layout.object_layout(program.types, id).is_none() {
                            throw InvalidIr(Violation.Parameter, function.span)
                        }
                    },
                    _ => {}
                }
            },
            DataType.MutableBytes(backing) => {
                if !backing.is(SliceBacking.Anonymous) || function.c_symbol.is_present() {
                    throw InvalidIr(Violation.Parameter, function.span)
                }
            },
            DataType.ExclusiveByteDescriptor(id, backing) => {
                let present(item) = nominal_product(program, id) else { throw InvalidIr(Violation.Product, function.span) }
                if !exclusive_byte_descriptor(item) || !backing.is(SliceBacking.Anonymous) || function.c_symbol.is_present() {
                    throw InvalidIr(Violation.Parameter, function.span)
                }
            },
            DataType.RegionProduct(id, backing) => {
                if region_product(program, id).is_none() { throw InvalidIr(Violation.Product, function.span) }
                if !backing.is(SliceBacking.Static) && parameter.region_parameter().is_none() {
                    throw InvalidIr(Violation.Parameter, function.span)
                }
            },
            DataType.Place(Pointee.Scalar(scalar), _) => {
                if !scalar.has_scalar_storage() { throw InvalidIr(Violation.Parameter, function.span) }
            },
            DataType.Outcome(outcome) => try verify_outcome(program, outcome, function.span),
            DataType.Optional(payload) => try verify_payload(program, payload, function.span, true),
            DataType.Store(id) => {
                if !program.types.contains(id) || mettle_types.store.layout.object_layout(program.types, id).is_none() {
                    throw InvalidIr(Violation.Parameter, function.span)
                }
            },
            _ => {}
        }
        if let DataType.Enumeration(id) = parameter, enumeration(program, id).is_none() {
            throw InvalidIr(Violation.Enumeration, function.span)
        }
        if let present(source) = parameter.region_parameter() {
            if source >= function.parameters.len() { throw InvalidIr(Violation.Parameter, function.span) }
            if region_parameter.is_none() { region_parameter = present(source) }
        }
    }
    if let DataType.Product(id) = function.result, product(program, id).is_none() {
        throw InvalidIr(Violation.Product, function.span)
    }
    if let DataType.RegionProduct(id, backing) = function.result {
        if region_product(program, id).is_none() { throw InvalidIr(Violation.Product, function.span) }
        match backing {
            SliceBacking.Static => {},
            SliceBacking.Anonymous | SliceBacking.Temporary(_) => { throw InvalidIr(Violation.Return, function.span) },
            SliceBacking.Parameter(source) => {
                if region_parameter != present(source) && (source >= function.parameters.len() ||
                    (!function.parameters[source].is_receiver_borrow() &&
                        (if let DataType.Place(Pointee.Product(_), PointerAccess.Mut) = function.parameters[source] { false } else { true }))) {
                    throw InvalidIr(Violation.Return, function.span)
                }
            }
        }
    }
    if let DataType.ExclusiveByteDescriptor(_, _) = function.result {
        throw InvalidIr(Violation.Return, function.span)
    }
    if let DataType.MutableBytes(_) = function.result {
        if function.parameters.is_empty() { throw InvalidIr(Violation.Return, function.span) }
    }
    if let DataType.Text(SliceBacking.Parameter(_)) | DataType.TrackedSlice(_, _) = function.result, !function.result.is_plain_view() {
        let has_recv = !function.parameters.is_empty()
        if let present(source) = function.result.region_parameter() {
            if region_parameter != present(source) && !(source == 0usize && has_recv) && source >= function.parameters.len() {
                throw InvalidIr(Violation.Return, function.span)
            }
        } else if !has_recv {
            throw InvalidIr(Violation.Return, function.span)
        }
        if let DataType.TrackedSlice(element, _) = function.result {
            match element {
                SliceElement.Product(id) => {
                    if nominal_product(program, id).is_none() { throw InvalidIr(Violation.Product, function.span) }
                },
                SliceElement.Enumeration(id) => {
                    if enumeration(program, id).is_none() { throw InvalidIr(Violation.Enumeration, function.span) }
                },
                SliceElement.Optional(payload) => try verify_payload(program, payload, function.span, true),
                SliceElement.Store(id) => {
                    if !program.types.contains(id) || mettle_types.store.layout.object_layout(program.types, id).is_none() {
                        throw InvalidIr(Violation.Return, function.span)
                    }
                },
                _ => {}
            }
        }
    }
    if let DataType.Enumeration(id) = function.result, enumeration(program, id).is_none() {
        throw InvalidIr(Violation.Enumeration, function.span)
    }
    if let DataType.Outcome(outcome) = function.result { try verify_outcome(program, outcome, function.span) }
    if let DataType.Optional(payload) = function.result { try verify_payload(program, payload, function.span, true) }
    let constructed = function.constructed_result()
    if let DataType.Place(Pointee.Product(id), PointerAccess.Mut) = function.result {
        let present(item) = nominal_product(program, id) else { throw InvalidIr(Violation.Product, function.span) }
        if function.c_symbol.is_present() || function.error.is_present() {
            throw InvalidIr(Violation.Return, function.span)
        }
        if constructed.is_present() {
            if item.byte_tail || layouts[id.module_index][id.index].is_none() || item.region_field.is_present() {
                throw InvalidIr(Violation.Return, function.span)
            }
            for field in item.fields.as_slice() {
                if let DataType.Scalar(scalar) = field, !scalar.has_scalar_storage() {
                    throw InvalidIr(Violation.Product, function.span)
                }
            }
        } else if let present(source) = function.result_source {
            if source >= function.parameters.len() { throw InvalidIr(Violation.Return, function.span) }
        } else {
            let present(layout) = layouts[id.module_index][id.index] else {
                throw InvalidIr(Violation.Return, function.span)
            }
            if !layout.address_only { throw InvalidIr(Violation.Return, function.span) }
        }
    } else if let present(source) = function.result_source {
        if source >= function.parameters.len() { throw InvalidIr(Violation.Return, function.span) }
        if cell_result_source(function).is_none() {
            match function.result {
                DataType.ReadByteProduct(id) => {
                    if !has_byte_tail(program, id) { throw InvalidIr(Violation.Return, function.span) }
                },
                DataType.Place(Pointee.Product(id), PointerAccess.Read) => {
                    if nominal_product(program, id).is_none() { throw InvalidIr(Violation.Product, function.span) }
                },
                DataType.TrackedSlice(SliceElement.Byte, SliceBacking.Static) => { throw InvalidIr(Violation.Return, function.span) },
                DataType.Text(SliceBacking.Anonymous) | DataType.Text(SliceBacking.Parameter(_)) | DataType.TrackedSlice(_, _) | DataType.MutableBytes(_) | DataType.ByteSlicePointer(_) | DataType.Optional(_) | DataType.RegionProduct(_, _) | DataType.Place(Pointee.Scalar(_), _) => {},
                _ => { throw InvalidIr(Violation.Return, function.span) }
            }
        }
    } else if let DataType.Place(Pointee.Product(id), PointerAccess.Read) = function.result {
        if nominal_product(program, id).is_none() { throw InvalidIr(Violation.Product, function.span) }
    } else if let DataType.ReadByteProduct(id) = function.result {
        if !has_byte_tail(program, id) || function.parameters.is_empty() {
            throw InvalidIr(Violation.Return, function.span)
        }
    } else if function.result.is(DataType.TrackedSlice(SliceElement.Byte, SliceBacking.Anonymous)) || function.result.is(DataType.Text(SliceBacking.Anonymous)) {
        if function.parameters.is_empty() { throw InvalidIr(Violation.Return, function.span) }
    } else if let DataType.RawBytePointer(_) = function.result {
        throw InvalidIr(Violation.Return, function.span)
    } else if let DataType.Place(Pointee.Scalar(_), _) = function.result {
        // A scalar view result (`read S from self`) derives from a parameter, like product views.
        if function.parameters.is_empty() { throw InvalidIr(Violation.Return, function.span) }
    } else if function.result.stored_type().is_present() ||
        (function.result.is_byte_view() && !function.result.is(DataType.TrackedSlice(SliceElement.Byte, SliceBacking.Static)) && function.result.region_parameter().is_none()) {
        throw InvalidIr(Violation.Return, function.span)
    }
    if let DataType.TrackedSlice(SliceElement.Product(id), SliceBacking.Anonymous) = function.result {
        if nominal_product(program, id).is_none() { throw InvalidIr(Violation.Product, function.span) }
        if function.parameters.is_empty() { throw InvalidIr(Violation.Return, function.span) }
    }
    if let present(error) = function.error {
        try verify_value_storage(program, layouts, error, function.span)
        let ok_result = function.result.is_effect_success() || function.result.is_byte_view() || function.result.slice().is_present() || function.result.is_text() || function.result.stored_type().is_present() || function.result.is_receiver_borrow() ||
            (if let DataType.RegionProduct(_, _) | DataType.MutableBytes(_) | DataType.ByteSlicePointer(_) | DataType.Callable(_) = function.result { true } else { false })
        if let DataType.Pointer(_) | DataType.TrackedSlice(SliceElement.Byte, SliceBacking.Anonymous) = error { throw InvalidIr(Violation.Effect, function.span) }
        if !error.is_effect_payload() || !ok_result {
            throw InvalidIr(Violation.Effect, function.span)
        }
        if let DataType.Product(id) = error, product(program, id).is_none() {
            throw InvalidIr(Violation.Product, function.span)
        }
        if let DataType.Enumeration(id) = error, enumeration(program, id).is_none() {
            throw InvalidIr(Violation.Enumeration, function.span)
        }
        if let DataType.Optional(payload) = error { try verify_payload(program, payload, function.span, true) }
    }
    var pending = List<usize>()
    var array_sites = Set<u32>()
    var visited = List<bool>()
    var enum_places = false
    visited.resize(function.blocks.len(), false)
    pending.push(0usize)
    while let present(index) = pending.pop() {
        if visited[index] { continue }
        visited[index] = true
        let block = read function.blocks[index]
        try verify_block(program, layouts, id, function, block, constructed, mut array_sites)
        for parameter in block.parameters.as_slice() {
            if let DataType.Place(Pointee.Enumeration(_), PointerAccess.Read) = parameter { enum_places = true; break }
        }
        let (first, second) = successors(block.terminator)
        if let present(next) = second { pending.push(next) }
        if let present(next) = first { pending.push(next) }
    }
    if let present(source) = cell_result_source(function) { try verify_cell_return_source(program, function, visited, source) }
    if let present(result) = constructed {
        let present(item) = product(program, result) else { throw InvalidIr(Violation.Product, function.span) }
        try verify_result_initialization(function, item.fields.len())
    }
    if ownership || enum_places || !function.owned.is_empty() { try verify_owned_flow(program, function) }
}

pub parent fn check_program(read program: Program, mut issues: List<InvalidIr>): Unit throws InvalidIr {
    for item in program.statics.as_slice() {
        let valid = match item.initializer {
            mettle_types.StaticInitializer.Scalar(scalar, bits) | mettle_types.StaticInitializer.MutableScalar(scalar, bits) =>
                if !scalar.has_scalar_storage() { false }
                else if scalar.is(Scalar.Char) { valid_character(bits) }
                else if scalar.is_float() { scalar.is(Scalar.F64) || bits <= 0xffffffffu128 }
                else { bits <= (if scalar.is(Scalar.Bool) { 1u128 } else { scalar.integer_mask() }) },
            mettle_types.StaticInitializer.AtomicNull(pointee) => pointee.has_scalar_storage(),
            mettle_types.StaticInitializer.EmptyOptionalCell(payload) =>
                product(program, payload).is_none() || is_owned(program, DataType.Product(payload))
        }
        if !valid { throw InvalidIr(Violation.Operand, item.span) }
    }
    for array in program.static_arrays.as_slice() {
        let element = array.element
        if !element.has_scalar_storage() { throw InvalidIr(Violation.Operand, array.span) }
        let mask = if element.is(Scalar.Bool) { 1u128 }
            else if element.is(Scalar.F32) { 0xffffffffu128 }
            else if element.is(Scalar.F64) { 0xffffffffffffffffu128 }
            else { element.integer_mask() }
        for bits in array.values.as_slice() {
            let valid = if element.is(Scalar.Char) { valid_character(bits) } else { bits <= mask }
            if !valid {
                throw InvalidIr(Violation.Operand, array.span)
            }
        }
    }
    for signature in program.callables.as_slice() {
        if signature.result.is(Scalar.Never) ||
            (if let present(CopyPayload.Scalar(Scalar.Never)) = signature.error { true } else { false }) { throw InvalidIr(Violation.CallTarget, Span(0, 0, 0)) }
        for parameter in signature.parameters.as_slice() {
            match parameter {
                DataType.Scalar(Scalar.Never) => { throw InvalidIr(Violation.CallTarget, Span(0, 0, 0)) },
                DataType.Scalar(_) | DataType.Text(SliceBacking.Anonymous) | DataType.Text(SliceBacking.Static) | DataType.Place(Pointee.Product(_), _) | DataType.Product(_) | DataType.ReadByteProduct(_) | DataType.RegionProduct(_, _) | DataType.Enumeration(_) | DataType.Pointer(_) | DataType.ByteSlicePointer(_) | DataType.TrackedSlice(_, _) | DataType.Optional(_) | DataType.Place(Pointee.Scalar(_), _) => {},
                DataType.Store(id) => {
                    if !program.types.contains(id) || mettle_types.store.layout.object_layout(program.types, id).is_none() {
                        throw InvalidIr(Violation.CallTarget, Span(0, 0, 0))
                    }
                },
                _ => { throw InvalidIr(Violation.CallTarget, Span(0, 0, 0)) }
            }
        }
    }
    for module_ir in program.modules.as_slice() {
        for entry in module_ir.enumerations.as_slice() {
            let present(item) = entry.as_view() else { continue }
            let present(tag_type) = item.representation.tag() else { throw InvalidIr(Violation.Enumeration, item.span) }
            if tag_type.integer_width() == 0u32 || item.tags.is_empty() {
                throw InvalidIr(Violation.Enumeration, item.span)
            }
            let mask = tag_type.integer_mask()
            for tag in item.tags.iter() {
                if *tag > mask { throw InvalidIr(Violation.Enumeration, item.span) }
            }
            if !item.variants.is_empty() {
                let EnumRepresentation.Native = item.representation else { throw InvalidIr(Violation.Enumeration, item.span) }
                if item.variants.len() != item.tags.len() { throw InvalidIr(Violation.Enumeration, item.span) }
                var first = 1usize
                for index in 0usize..item.variants.len() {
                    let variant = read item.variants[index]
                    if variant.first != first || !item.tags.contains(index as u128) {
                        throw InvalidIr(Violation.Enumeration, item.span)
                    }
                    for field in variant.types.as_slice() {
                        if item.copyable && is_owned(program, field) { throw InvalidIr(Violation.Ownership, item.span) }
                        match field {
                            DataType.Scalar(Scalar.Never) => { throw InvalidIr(Violation.Enumeration, item.span) },
                            DataType.Scalar(_) | DataType.Array(_) | DataType.Text(SliceBacking.Static) | DataType.Text(SliceBacking.Anonymous) | DataType.Text(SliceBacking.Parameter(_)) | DataType.TrackedSlice(_, _) | DataType.ByteSlicePointer(_) | DataType.MutableBytes(_) | DataType.Place(Pointee.Scalar(_), _) => {},
                            DataType.Store(id) => {
                                if !program.types.contains(id) || mettle_types.store.layout.object_layout(program.types, id).is_none() {
                                    throw InvalidIr(Violation.Enumeration, item.span)
                                }
                            },
                            DataType.ReadByteProduct(target) => {
                                if !has_byte_tail(program, target) { throw InvalidIr(Violation.Product, item.span) }
                            },
                            DataType.Place(Pointee.Product(target), _) | DataType.RegionProduct(target, _) => {
                                if nominal_product(program, target).is_none() { throw InvalidIr(Violation.Product, item.span) }
                            },
                            DataType.Pointer(pointer) => {
                                try verify_thin_pointer(program, pointer, item.span)
                            },
                            DataType.Callable(c) => try verify_callable(program, c, item.span),
                            DataType.Optional(payload) => try verify_payload(program, payload, item.span, !item.copyable),
                            DataType.Outcome(outcome) => try verify_outcome(program, outcome, item.span),
                            DataType.Product(target) => {
                                if nominal_product(program, target).is_none() { throw InvalidIr(Violation.Product, item.span) }
                            },
                            DataType.Enumeration(target) | DataType.Place(Pointee.Enumeration(target), PointerAccess.Read) => {
                                if enumeration(program, target).is_none() { throw InvalidIr(Violation.Enumeration, item.span) }
                            },
                            _ => { throw InvalidIr(Violation.Enumeration, item.span) }
                        }
                    }
                    first += variant.types.len()
                }
                if first == 1usize { throw InvalidIr(Violation.Enumeration, item.span) }
            }
        }
    }
    try verify_product_fields(program)
    let layouts = try verify_layouts(program)
    for item in program.statics.as_slice() {
        if let mettle_types.StaticInitializer.EmptyOptionalCell(payload) = item.initializer, product(program, payload).is_present() {
            try verify_value_storage(program, layouts, DataType.OptionalCell(payload, PointerAccess.Read), item.span)
        }
    }
    if let present(entry) = program.entry {
        let present(function) = lookup(program, entry) else {
            throw InvalidIr(Violation.Entry, Span(0, 0, 0))
        }
        if function.c_symbol.is_present() || function.error.is_present() || !function.parameters.is_empty() ||
            !function.result.is_scalar(Scalar.I32) {
            throw InvalidIr(Violation.Entry, function.span)
        }
    }
    var ownership = false
    for module_ir in program.modules.as_slice() {
        for entry in module_ir.products.as_slice() {
            if let present(item) = entry.as_view(), !item.copyable { ownership = true; break }
        }
        if ownership { break }
        for entry in module_ir.enumerations.as_slice() {
            if let present(item) = entry.as_view(), !item.copyable { ownership = true; break }
        }
        if ownership { break }
    }
    var symbols = Map<List<u8>, FunctionId>()
    for module_index in 0usize..program.modules.len() {
        let functions = read program.modules[module_index].functions
        for index in 0usize..functions.len() {
            let function = read functions[index]
            if let present(symbol) = function.c_symbol.as_view() {
                let name = symbol.name.as_slice()
                if (function.blocks.is_empty() && !function.owned.is_empty()) || !mettle_types.hosted_c_symbol(name) ||
                    (symbol.variadic && function.parameters.is_empty()) ||
                    name == b"mettle_rt_cleanup" || name == b"mettle_rt_unwind_begin" || name == b"mettle_rt_unwind_end" ||
                    name == b"__gxx_personality_v0" ||

                    !function.result.is_c_value() || function.track_caller || function.error.is_present() || function.result_source.is_present() {
                    throw InvalidIr(Violation.CImport, function.span)
                }
                for parameter in function.parameters.as_slice() {
                    if !parameter.is_c_value() || parameter.is_scalar(Scalar.Never) {
                        throw InvalidIr(Violation.Parameter, function.span)
                    }
                }
                if let present(previous) = symbols.get(symbol.name) {
                    let earlier = lookup(program, *previous).or_panic()
                    if earlier.c_symbol.as_view().or_panic().variadic != symbol.variadic ||
                        !mettle_types.same_c_signature(earlier.result, earlier.parameters.as_slice(), function.result, function.parameters.as_slice()) {
                        throw InvalidIr(Violation.CImport, function.span)
                    }
                    if function.blocks.is_empty() { continue }
                    if !earlier.blocks.is_empty() { throw InvalidIr(Violation.CImport, function.span) }
                }
                let _ = symbols.insert(name.to_vec(), FunctionId(module_index, index))
                if function.blocks.is_empty() { continue }
            } else if function.blocks.is_empty() && module_index > 0usize { continue }
            // Keep going after a bad function so one run reports every one.
            match capture verify_function(program, layouts, FunctionId(module_index, index), function, ownership) {
                success(_) => {},
                failure(issue) => issues.push(issue)
            }
        }
    }
    if !issues.is_empty() { throw issues[0usize] }
}

fn verify_erased_subject(read program: Program, read values: List<DataType>, subject: usize, span: Span): Unit throws InvalidIr {
    if subject >= values.len() { throw InvalidIr(Violation.Operand, span) }
    let DataType.Erased(shape) = values[subject] else { throw InvalidIr(Violation.Operand, span) }
    if shape >= program.erased.len() { throw InvalidIr(Violation.Operand, span) }
}

// A place an erased view may point at: the erased data pointer stands for the method receiver.
fn erasable_place(value: DataType): bool {
    match value {
        DataType.Place(Pointee.Product(_), _) | DataType.Place(Pointee.Scalar(_), _) | DataType.Place(Pointee.Enumeration(_), PointerAccess.Read) => true,
        _ => false
    }
}

// Each table function takes the receiver place first, then the shape method's parameters, and
// returns its result; parent tables follow the shape's parents.
fn verify_erased_table(read program: Program, read table: mettle_types.ErasedTable, span: Span): Unit throws InvalidIr {
    if table.shape >= program.erased.len() { throw InvalidIr(Violation.CallTarget, span) }
    let shape = read program.erased[table.shape]
    if table.functions.len() != shape.methods.len() || table.parents.len() != shape.parents.len() {
        throw InvalidIr(Violation.CallTarget, span)
    }
    for index in 0usize..table.functions.len() {
        let reference = table.functions[index]
        let present(callee) = lookup(program, FunctionId(reference.module_index, reference.index)) else {
            throw InvalidIr(Violation.CallTarget, span)
        }
        let method = read shape.methods[index]
        if callee.c_symbol.is_present() || callee.error.is_present() || callee.parameters.len() != method.parameters.len() + 1usize ||
            !erasable_place(callee.parameters[0usize]) || !callee.result.is(method.result) {
            throw InvalidIr(Violation.CallTarget, span)
        }
        for position in 0usize..method.parameters.len() {
            if !callee.parameters[position + 1usize].is(method.parameters[position]) { throw InvalidIr(Violation.CallTarget, span) }
        }
    }
    for index in 0usize..table.parents.len() {
        if table.parents[index].shape != shape.parents[index] { throw InvalidIr(Violation.CallTarget, span) }
        try verify_erased_table(program, table.parents[index], span)
    }
}
