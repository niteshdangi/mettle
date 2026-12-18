import alloc.hash_map.{ Map, Set }
import alloc.vec.{ List, with_capacity }
import nylon_foundation.{ Span, invalid_utf8 }
import nylon_types.{ AssemblyOperand, AssemblyPiece, CopyPayload, DataType, EffectPayload, EnumId, EnumRepresentation, OutcomeType, Pointee, PointerAccess, ProductId, Scalar, ScalarArray, SliceBacking, SliceElement, TypeIdentity }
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
        !exclusive_byte_descriptor(program.types, item) {
        present(item)
    } else { none }
}

pub parent fn exclusive_byte_descriptor(read types: nylon_types.TypeStore, read item: Product): bool {
    !item.copyable && !item.byte_tail && item.destructor.is_none() && item.region_field == present(0usize) &&
        item.fields.len() == 1usize && (if let present(SliceBacking.Anonymous) = types.mutable_bytes_of(item.fields[0usize]) { true } else { false })
}

fn scoped_byte_view(read program: Program, descriptor: ProductId?, site: u32, writable: bool, span: Span): DataType throws InvalidIr {
    let backing = SliceBacking.Temporary(site)
    if let present(id) = descriptor {
        let present(item) = nominal_product(program, id) else { throw InvalidIr(Violation.Product, span) }
        if !writable || !exclusive_byte_descriptor(program.types, item) { throw InvalidIr(Violation.Product, span) }
        let present(ty) = program.types.find_exclusive_byte_descriptor(id, backing) else { throw InvalidIr(Violation.Product, span) }
        return ty
    }
    let present(ty) = program.types.find_backing_byte_view(backing, writable) else { throw InvalidIr(Violation.Operand, span) }
    ty
}

pub parent fn has_byte_tail(read program: Program, id: ProductId): bool {
    if let present(item) = nominal_product(program, id) { item.byte_tail } else { false }
}

pub parent fn compatible_operand(read program: Program, expected: DataType, actual: DataType): bool {
    let types = read program.types
    if types.data_accepts(expected, actual) { return true }
    if types.is_read_place(expected), let present(stored) = types.stored_type(actual),
        let present(read_place) = types.as_read_place(stored), read_place.is(expected) { return true }
    let actual_place = types.place_of(actual)
    let actual_pointer = types.pointer_of(actual)
    if let present((pointee, access)) = types.place_of(expected) {
        return compatible_place(types, pointee, access, actual)
    }
    if let present(ep) = types.pointer_of(expected) {
        if let present(ap) = actual_pointer {
            let access_ok = match ep.access {
                PointerAccess.Read => true,
                PointerAccess.Mut => if let PointerAccess.Mut = ap.access { true } else { false }
            }
            if !access_ok { return false }
            if ep.pointee.identity_key() == ap.pointee.identity_key() ||
                types.pointee_value_type(ep.pointee).is(types.pointee_value_type(ap.pointee)) { return true }
            let ptr_expected = if let Pointee.Store(inner) = ep.pointee { types.pointer_of(DataType.Store(inner)).is_present() } else { false }
            let ptr_actual = if let Pointee.Store(inner) = ap.pointee { types.pointer_of(DataType.Store(inner)).is_present() } else { false }
            if (ptr_expected && ap.is_scalar_pointee(Scalar.Usize)) || (ptr_actual && ep.is_scalar_pointee(Scalar.Usize)) { return true }
            let raw_expected = match ep.pointee { Pointee.Scalar(Scalar.U8) | Pointee.Scalar(Scalar.Unit) => true, _ => false }
            let raw_actual = match ap.pointee { Pointee.Scalar(Scalar.U8) | Pointee.Scalar(Scalar.Unit) => true, _ => false }
            return raw_expected || raw_actual
        }
        if let present((pointee, access)) = actual_place {
            let access_ok = match ep.access {
                PointerAccess.Read => true,
                PointerAccess.Mut => if let PointerAccess.Mut = access { true } else { false }
            }
            if !access_ok { return false }
            if ep.pointee.identity_key() == pointee.identity_key() ||
                types.pointee_value_type(ep.pointee).is(types.pointee_value_type(pointee)) { return true }
            let raw_expected = match ep.pointee { Pointee.Scalar(Scalar.U8) | Pointee.Scalar(Scalar.Unit) => true, _ => false }
            return raw_expected && match pointee {
                Pointee.Product(_) | Pointee.Scalar(_) | Pointee.Array(_) => true,
                Pointee.Enumeration(_) => if let PointerAccess.Read = access { true } else { false },
                _ => false
            }
        }
        if let present((cell_id, cell_access)) = types.optional_cell_of(actual) {
            let access_ok = match ep.access {
                PointerAccess.Read => true,
                PointerAccess.Mut => if let PointerAccess.Mut = cell_access { true } else { false }
            }
            if !access_ok { return false }
            return match ep.pointee {
                Pointee.Product(id) => id.is(cell_id),
                Pointee.Scalar(Scalar.U8) | Pointee.Scalar(Scalar.Unit) => true,
                _ => false
            }
        }
        return false
    }
    let array_place = if let present((array, _)) = types.array_place(actual) { present(array) } else { none }
    if let present(ee) = types.enumeration_of(expected) {
        let present((ae, access)) = types.enumeration_place(actual) else { return false }
        return if let PointerAccess.Read = access { ee.is(ae) } else { false }
    }
    if let present(ep) = types.product_of(expected) {
        if let present((ap, _)) = types.product_place(actual) { return ep.is(ap) }
        if let present(ap) = types.read_byte_product_of(actual) { return ep.is(ap) }
        return if let present((ap, _)) = types.region_product_of(actual) { ep.is(ap) } else { false }
    }
    if let present(ep) = types.read_byte_product_of(expected) {
        if let present((ap, _)) = types.product_place(actual) { return ep.is(ap) }
        if let present(ap) = types.product_of(actual) { return ep.is(ap) }
        return if let present((ap, _)) = types.region_product_of(actual) { ep.is(ap) } else { false }
    }
    if let present(access) = types.byte_slice_pointer_of(expected) {
        if let PointerAccess.Read = access {
            return types.is_byte_view_data(actual) || types.is_text_data(actual) || types.slice_of(actual).is_present() || types.is_receiver_borrow(actual) || types.stored_type(actual).is_present() ||
                actual_pointer.is_present() || types.byte_slice_pointer_of(actual).is_present() || types.mutable_bytes_of(actual).is_present()
        }
        if let present((pointee, actual_access)) = actual_place, let PointerAccess.Mut = actual_access {
            return match pointee { Pointee.Array(_) | Pointee.Product(_) => true, _ => false }
        }
        if let present(actual_access) = types.byte_slice_pointer_of(actual), let PointerAccess.Mut = actual_access { return true }
        return types.mutable_bytes_of(actual).is_present()
    }
    if let present(ea) = types.array_of(expected) {
        return if let present(aa) = array_place { ea.is(aa) } else { false }
    }
    if let present(expected_opt) = types.optional_payload_of(expected) {
        return match expected_opt {
            CopyPayload.Product(ep) => {
                if let present((ap, _)) = types.optional_cell_of(actual) { ep.is(ap) }
                else if let present(CopyPayload.ReadProduct(ap)) = types.optional_payload_of(actual) { ep.is(ap) }
                else { false }
            },
            CopyPayload.ReadProduct(ep) =>
                (if let present(CopyPayload.Product(ap)) = types.optional_payload_of(actual) { ep.is(ap) } else { false }),
            CopyPayload.Enumeration(ee) =>
                (if let present(CopyPayload.ReadEnumeration(ae)) = types.optional_payload_of(actual) { ee.is(ae) } else { false }),
            CopyPayload.ReadEnumeration(ee) =>
                (if let present(CopyPayload.Enumeration(ae)) = types.optional_payload_of(actual) { ee.is(ae) } else { false }),
            _ => false
        }
    }
    if types.mutable_bytes_of(expected).is_present() {
        if let present((pointee, access)) = actual_place, let PointerAccess.Mut = access {
            return match pointee { Pointee.Array(_) | Pointee.Product(_) => true, _ => false }
        }
        if let present(actual_access) = types.byte_slice_pointer_of(actual), let PointerAccess.Mut = actual_access { return true }
        return types.mutable_bytes_of(actual).is_present()
    }
    if types.is_static_bytes_data(expected) { return false }
    if let present((el, eb)) = types.tracked_slice_of(expected) {
        if let SliceElement.Byte = el {
            if let present(array) = array_place { return array.element.is(Scalar.U8) }
            if let present(arr) = types.array_of(actual) { return arr.element.is(Scalar.U8) }
            if types.is_byte_view_data(actual) || types.byte_slice_pointer_of(actual).is_present() || types.mutable_bytes_of(actual).is_present() {
                return true
            }
            return if let present((al, _)) = types.tracked_slice_of(actual), let SliceElement.Scalar(Scalar.U8) = al { true } else { false }
        }
        if let SliceElement.Product(ep) = el, let SliceBacking.Anonymous = eb {
            if types.byte_slice_pointer_of(actual).is_present() { return true }
            return if let present((al, _)) = types.tracked_slice_of(actual), let SliceElement.Product(ap) = al { ep.is(ap) } else { false }
        }
        if let present(array) = array_place { return types.slice_element_value_type(el).is_scalar(array.element) }
        if let present(arr) = types.array_of(actual) { return types.slice_element_value_type(el).is_scalar(arr.element) }
        if types.byte_slice_pointer_of(actual).is_present() { return true }
        if types.mutable_bytes_of(actual).is_present() { return types.slice_element_value_type(el).is_scalar(Scalar.U8) }
        return if let present((al, _)) = types.tracked_slice_of(actual) {
            el.is(al) || types.slice_element_value_type(el).is(types.slice_element_value_type(al))
        } else { false }
    }
    false
}

// An operand for an expected `read`/`mut` place (the closed form's per-place arms).
fn compatible_place(read types: nylon_types.TypeStore, expected: Pointee, access: PointerAccess, actual: DataType): bool {
    let read_expected = if let PointerAccess.Read = access { true } else { false }
    let actual_pointer = types.pointer_of(actual)
    match expected {
        Pointee.Product(ep) => {
            if let present((ap, actual_access)) = types.product_place(actual) {
                let actual_read = if let PointerAccess.Read = actual_access { true } else { false }
                return read_expected && !actual_read && ep.is(ap)
            }
            if let present(pointer) = actual_pointer { return if let Pointee.Product(ap) = pointer.pointee { (read_expected || (if let PointerAccess.Mut = pointer.access { true } else { false })) && ep.is(ap) } else { false } }
            if let present(ap) = types.product_of(actual) { return read_expected && ep.is(ap) }
            if let present(ap) = types.read_byte_product_of(actual) { return read_expected && ep.is(ap) }
            if let present((ap, _)) = types.region_product_of(actual) { read_expected && ep.is(ap) } else { false }
        },
        Pointee.Array(ea) => {
            if !read_expected { return false }
            let present((aa, actual_access)) = types.array_place(actual) else { return false }
            if let PointerAccess.Mut = actual_access { ea.is(aa) } else { false }
        },
        Pointee.Scalar(es) => {
            if let present((as_, actual_access)) = types.scalar_place(actual) {
                let actual_read = if let PointerAccess.Read = actual_access { true } else { false }
                return read_expected && !actual_read && es.is(as_)
            }
            if let present(pointer) = actual_pointer { (read_expected || (if let PointerAccess.Mut = pointer.access { true } else { false })) && pointer.is_scalar_pointee(es) } else { false }
        },
        Pointee.Enumeration(ee) => {
            if !read_expected { return false }
            if let present(ae) = types.enumeration_of(actual) { return ee.is(ae) }
            if let present(pointer) = actual_pointer { return if let Pointee.Enumeration(ae) = pointer.pointee { ee.is(ae) } else { false } }
            false
        },
        _ => false
    }
}

fn verify_place(read program: Program, read values: List<DataType>, operand: usize, span: Span): DataType throws InvalidIr {
    if operand < values.len(), let present(stored) = program.types.stored_type(values[operand]) { return stored }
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
            if nominal_product(program, id).is_none() { throw InvalidIr(Violation.Product, span) }
            if !allow_owned && is_owned(program, program.types.product_data(id)) { throw InvalidIr(Violation.Ownership, span) }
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
            if !program.types.contains(id) || nylon_types.store.layout.object_layout(program.types, id).is_none() {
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
    let ty = program.types.effect_value_type(effect)
    if program.types.byte_slice_pointer_of(ty).is_present() { return }
    if let present((SliceElement.Byte, SliceBacking.Anonymous)) = program.types.tracked_slice_of(ty) { return }
    if let present(pointer) = program.types.pointer_of(ty) {
        try verify_thin_pointer(program, pointer, span)
        return
    }
    let payload = if let present(value) = program.types.optional_payload_of(ty) { value }
        else {
            let present(value) = program.types.copy_payload(ty) else { throw InvalidIr(Violation.Effect, span) }
            value
        }
    try verify_payload(program, payload, span, true)
}

pub parent fn result_edge_payload(read program: Program, read function: Function, target: usize?,
    ty: DataType, span: Span): DataType? throws InvalidIr {
    if is_owned(program, ty) {
        let present(root) = target else { throw InvalidIr(Violation.Ownership, span) }
        if !compatible_operand(program, try owned_root(function, root, span), ty) {
            throw InvalidIr(Violation.Ownership, span)
        }
        return none
    }
    if let present(root) = target {
        if !compatible_operand(program, try owned_root(function, root, span), ty) {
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
        !values[left].is(DataType.from_scalar(scalar)) || !values[right].is(DataType.from_scalar(count)) {
        throw InvalidIr(Violation.Operand, span)
    }
    DataType.from_scalar(scalar)
}

fn is_destructor(read program: Program, id: FunctionId, read function: Function): bool {
    if function.parameters.is_empty() { return false }
    let present(owner) = program.types.mut_product_place(function.parameters[0usize]) else { return false }
    let present(item) = product(program, owner) else { return false }
    let present(destructor) = item.destructor else { return false }
    destructor.module_index == id.module_index && destructor.index == id.index
}

fn read_backing(read program: Program, read block: Block, read values: List<DataType>, value: usize): SliceBacking {
    let parameters = block.parameters.len()
    var cursor = value
    while cursor < values.len() {
        if let present(backing) = program.types.region_backing_of(values[cursor]), !backing.is(SliceBacking.Anonymous) { return backing }
        if cursor < parameters { break }
        match read block.instructions[cursor - parameters].operation {
            Operation.Parameter(index) => {
                if program.types.is_receiver_borrow(values[cursor]) { return SliceBacking.Parameter(index) }
                if let present(_) = program.types.mut_product_place(values[cursor]) { return SliceBacking.Parameter(index) }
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
                if !program.types.is_receiver_borrow(callee.result) { break }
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

fn has_implementation(read callee: Function): bool {
    !callee.blocks.is_empty() || callee.c_symbol.is_present()
}

pub parent fn verify_call(read program: Program, read block: Block, read values: List<DataType>, mut live: Map<u32, usize>, target: FunctionId,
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

pub parent fn verify_callable(read program: Program, contract: usize, span: Span): Unit throws InvalidIr {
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

pub parent fn verify_indirect(read program: Program, read values: List<DataType>, target: usize,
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
pub parent fn verify_erased_call(read program: Program, read values: List<DataType>, subject: usize,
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
    DataType.from_scalar(Scalar.Unit)
}

pub parent fn cell_result_source(read program: Program, read function: Function): usize? {
    let present(result) = program.types.read_product_place(function.result) else { return none }
    let present(source) = function.result_source else { return none }
    if source >= function.parameters.len() { return none }
    let present((payload, access)) = program.types.optional_cell_of(function.parameters[source]) else { return none }
    let PointerAccess.Read = access else { return none }
    if result.is(payload) { present(source) } else { none }
}

fn is_pointer_like(read program: Program, ty: DataType): bool {
    if program.types.is_thin_pointer(ty) { return true }
    if program.types.read_atomic_of(ty).is_present() { return true }
    if let present((pointee, access)) = program.types.place_of(ty) {
        return match pointee {
            Pointee.Scalar(_) | Pointee.Array(_) => true,
            Pointee.Enumeration(_) => if let PointerAccess.Read = access { true } else { false },
            Pointee.Product(id) => !has_byte_tail(program, id),
            _ => false
        }
    }
    program.types.optional_cell_of(ty).is_present() || program.types.callable_of(ty).is_present()
}

// Enum and optional fields reach read/replace ops as loaded field values; the backend
// addresses them in place, as it did before the stricter pointer checks.
fn is_enum_place_value(read program: Program, ty: DataType): bool {
    if program.types.enumeration_of(ty).is_present() { return true }
    program.types.optional_payload_of(ty).is_present()
}

fn is_fat_ptr_like(read program: Program, ty: DataType): bool {
    if program.types.byte_slice_pointer_of(ty).is_present() { return true }
    if program.types.read_byte_product_of(ty).is_present() || program.types.is_raw_byte_pointer(ty) { return true }
    if let present((id, _)) = program.types.product_place(ty) { return has_byte_tail(program, id) }
    if let present(id) = program.types.product_of(ty) { return has_byte_tail(program, id) }
    if program.types.tracked_slice_of(ty).is_present() || program.types.mutable_bytes_of(ty).is_present() ||
        program.types.exclusive_byte_descriptor_of(ty).is_present() || program.types.is_text_data(ty) { return true }
    if let present((id, _)) = program.types.region_product_of(ty) { return has_byte_tail(program, id) }
    false
}

fn nominal_byte_product(read program: Program, ty: DataType): ProductId? {
    if let present(id) = program.types.read_byte_product_of(ty) { return present(id) }
    if let present((id, _)) = program.types.exclusive_byte_descriptor_of(ty) { return present(id) }
    if let present(id) = program.types.raw_byte_pointer_product(ty) { return present(id) }
    if let present((id, _)) = program.types.product_place(ty) {
        if has_byte_tail(program, id) { return present(id) }
    }
    if let present(id) = program.types.product_of(ty) {
        if has_byte_tail(program, id) { return present(id) }
    }
    if let present((id, _)) = program.types.region_product_of(ty) {
        if has_byte_tail(program, id) { return present(id) }
    }
    none
}

fn is_mut_byte_fat_ptr(read program: Program, ty: DataType): bool {
    if let present(PointerAccess.Mut) = program.types.byte_slice_pointer_of(ty) { return true }
    if program.types.mutable_bytes_of(ty).is_present() ||
        program.types.exclusive_byte_descriptor_of(ty).is_present() ||
        program.types.is_raw_byte_pointer(ty) { return true }
    if let present((id, PointerAccess.Mut)) = program.types.product_place(ty) { return has_byte_tail(program, id) }
    false
}

fn is_byte_fat_ptr(read program: Program, ty: DataType): bool {
    if program.types.byte_slice_pointer_of(ty).is_present() { return true }
    if program.types.read_byte_product_of(ty).is_present() || program.types.is_raw_byte_pointer(ty) { return true }
    if program.types.mutable_bytes_of(ty).is_present() ||
        program.types.exclusive_byte_descriptor_of(ty).is_present() || program.types.is_text_data(ty) { return true }
    if let present((SliceElement.Byte, _)) = program.types.tracked_slice_of(ty) { return true }
    nominal_byte_product(program, ty).is_present()
}

fn compatible_byte_fat_ptr(read program: Program, expected: DataType, actual: DataType): bool {
    if !is_byte_fat_ptr(program, expected) || !is_byte_fat_ptr(program, actual) { return false }
    if is_mut_byte_fat_ptr(program, expected) && !is_mut_byte_fat_ptr(program, actual) { return false }
    if let present(ep) = nominal_byte_product(program, expected),
        let present(ap) = nominal_byte_product(program, actual) {
        return ep.is(ap)
    }
    true
}

fn compatible_fat_ptr(read program: Program, expected: DataType, actual: DataType): bool {
    if expected.is(actual) { return true }
    if let present((e_elem, _)) = program.types.tracked_slice_of(expected) {
        if let present((a_elem, _)) = program.types.tracked_slice_of(actual) {
            return match e_elem {
                SliceElement.Byte => match a_elem { SliceElement.Byte => true, SliceElement.Scalar(s) => s.is(Scalar.U8), _ => false },
                SliceElement.Scalar(es) => match a_elem { SliceElement.Scalar(as_) => es.is(as_), SliceElement.Byte => es.is(Scalar.U8), _ => false },
                SliceElement.Product(ep) => match a_elem { SliceElement.Product(ap) => ep.is(ap), _ => false },
                SliceElement.Enumeration(ee) => match a_elem { SliceElement.Enumeration(ae) => ee.is(ae), _ => false },
                SliceElement.Optional(ep) => match a_elem { SliceElement.Optional(ap) => ep.same_value_type(ap), _ => false },
                SliceElement.Text => match a_elem { SliceElement.Text => true, _ => false },
                SliceElement.Store(et) => match a_elem { SliceElement.Store(at) => et.same(at), _ => false }
            }
        }
        return match e_elem {
            SliceElement.Byte => is_byte_fat_ptr(program, actual),
            SliceElement.Scalar(s) => s.is(Scalar.U8) && is_byte_fat_ptr(program, actual),
            _ => false
        }
    }
    compatible_byte_fat_ptr(program, expected, actual)
}

fn backing_array_layout(arr: ScalarArray): (u64, u64)? {
    let elem_bytes = match arr.element {
        Scalar.U8 => 1u64,
        Scalar.U16 => 2u64,
        Scalar.U32 => 4u64,
        Scalar.U64 => 8u64,
        Scalar.U128 => 16u64,
        _ => { return none }
    }
    present(((arr.count as u64) * elem_bytes, elem_bytes))
}

fn is_local_storage_slot(read block: Block, slot: usize): bool {
    let params = block.parameters.len()
    if slot < params { return false }
    let instr = slot - params
    if instr >= block.instructions.len() { return false }
    match read block.instructions[instr].operation {
        Operation.LocalStorage(_, _) => true,
        _ => false
    }
}

fn ext6_pointee_matches_stored(read program: Program, pointee: Pointee, stored_ty: DataType): bool {
    match pointee {
        Pointee.Scalar(Scalar.U8) | Pointee.Scalar(Scalar.Unit) => true,
        Pointee.Scalar(s) => stored_ty.is_scalar(s),
        Pointee.Product(id) => {
            if let present(sid) = program.types.product_of(stored_ty) { id.is(sid) }
            else if let present((sid, _)) = program.types.region_product_of(stored_ty) { id.is(sid) }
            else if let present(sid) = program.types.read_byte_product_of(stored_ty) { id.is(sid) }
            else { false }
        },
        Pointee.Enumeration(id) => {
            if let present(sid) = program.types.enumeration_of(stored_ty) { id.is(sid) } else { false }
        },
        Pointee.Array(arr) => {
            if let present(sarr) = program.types.array_of(stored_ty) { arr.is(sarr) } else { false }
        },
        Pointee.Optional(payload) => {
            if let present(sp) = program.types.optional_payload_of(stored_ty) {
                payload.same_value_type(sp)
            } else { false }
        },
        Pointee.Store(tid) => {
            if tid.same(stored_ty.id()) || compatible_fat_ptr(program, DataType.Store(tid), stored_ty) {
                return true
            }
            if let present(ep) = program.types.pointer_of(DataType.Store(tid)),
                let present(ap) = program.types.pointer_of(stored_ty) {
                let access_ok = match ep.access {
                    PointerAccess.Read => true,
                    PointerAccess.Mut => match ap.access { PointerAccess.Mut => true, PointerAccess.Read => false }
                }
                let raw_e = match ep.pointee { Pointee.Scalar(Scalar.U8) | Pointee.Scalar(Scalar.Unit) => true, _ => false }
                let raw_a = match ap.pointee { Pointee.Scalar(Scalar.U8) | Pointee.Scalar(Scalar.Unit) => true, _ => false }
                return access_ok && (raw_e || raw_a || ep.pointee.identity_key() == ap.pointee.identity_key())
            }
            false
        }
    }
}

fn ext6_dest_compatible(read program: Program, dest_ty: DataType, stored_ty: DataType): bool {
    if let present(ptr) = program.types.pointer_of(dest_ty) {
        let writable = match ptr.access { PointerAccess.Mut => true, PointerAccess.Read => false }
        return writable && ext6_pointee_matches_stored(program, ptr.pointee, stored_ty)
    }
    if let present((pointee, access)) = program.types.place_of(dest_ty) {
        let writable = match access {
            PointerAccess.Mut => true,
            PointerAccess.Read => match pointee { Pointee.Enumeration(_) => true, _ => false }
        }
        return writable && ext6_pointee_matches_stored(program, pointee, stored_ty)
    }
    if let present((cell_prod, cell_access)) = program.types.optional_cell_of(dest_ty) {
        let writable = match cell_access { PointerAccess.Mut => true, PointerAccess.Read => false }
        if !writable { return false }
        return match program.types.optional_payload_of(stored_ty) {
            present(CopyPayload.Product(inner_pid)) => cell_prod.is(inner_pid),
            present(CopyPayload.Store(tid)) => if let present(pid) = program.types.product_of(DataType.Store(tid)) { cell_prod.is(pid) } else { false },
            _ => if let present(pid) = program.types.product_of(stored_ty) { cell_prod.is(pid) } else { false }
        }
    }
    is_enum_place_value(program, dest_ty) && dest_ty.is(stored_ty)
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
    if program.types.is_ordering(ty) || program.types.read_atomic_of(ty).is_present() || program.types.byte_slice_pointer_of(ty).is_present() { return }
    if let present(pointer) = program.types.pointer_of(ty) { return try verify_thin_pointer(program, pointer, span) }
    if let present((pointee, access)) = program.types.place_of(ty) {
        match pointee {
            Pointee.Product(id) => { if nominal_product(program, id).is_none() { throw InvalidIr(Violation.Product, span) } },
            Pointee.Enumeration(id) => {
                if let PointerAccess.Read = access, enumeration(program, id).is_none() { throw InvalidIr(Violation.Enumeration, span) }
            },
            _ => {}
        }
        return
    }
    if let present(id) = program.types.product_of(ty) {
        if nominal_product(program, id).is_none() { throw InvalidIr(Violation.Product, span) }
        return
    }
    if let present(id) = program.types.enumeration_of(ty) {
        if enumeration(program, id).is_none() { throw InvalidIr(Violation.Enumeration, span) }
        return
    }
    if let present((id, _)) = program.types.optional_cell_of(ty) {
        if nominal_product(program, id).is_none() { throw InvalidIr(Violation.Product, span) }
        return
    }
    if let present(id) = program.types.read_byte_product_of(ty) {
        if nominal_product(program, id).is_none() { throw InvalidIr(Violation.Product, span) }
        return
    }
    if let present(id) = program.types.raw_byte_pointer_product(ty) {
        if nominal_product(program, id).is_none() { throw InvalidIr(Violation.Product, span) }
        return
    }
    if program.types.is_raw_byte_pointer(ty) { return }
    if let present(id) = program.types.callable_of(ty) {
        return try verify_callable(program, id, span)
    }
    if program.types.array_of(ty).is_present() { return }
    if let present(payload) = program.types.optional_payload_of(ty) { return try verify_payload(program, payload, span, true) }
    if let present(outcome) = program.types.outcome_of(ty) { return try verify_outcome(program, outcome, span) }
    if let present((element, _)) = program.types.tracked_slice_of(ty) {
        match element {
            SliceElement.Product(id) => {
                if nominal_product(program, id).is_none() { throw InvalidIr(Violation.Product, span) }
            },
            SliceElement.Enumeration(id) => {
                if enumeration(program, id).is_none() { throw InvalidIr(Violation.Enumeration, span) }
            },
            SliceElement.Optional(payload) => try verify_payload(program, payload, span, true),
            SliceElement.Store(id) => {
                if !program.types.contains(id) { throw InvalidIr(Violation.Operand, span) }
            },
            _ => {}
        }
        return
    }
    if let present((id, _)) = program.types.region_product_of(ty) {
        if nominal_product(program, id).is_none() { throw InvalidIr(Violation.Product, span) }
        return
    }
    if let present((id, _)) = program.types.exclusive_byte_descriptor_of(ty) {
        if nominal_product(program, id).is_none() { throw InvalidIr(Violation.Product, span) }
        return
    }
    if program.types.is_text_data(ty) || program.types.mutable_bytes_of(ty).is_present() { return }
    if let DataType.Store(id) = ty {
        if !program.types.contains(id) { throw InvalidIr(Violation.Operand, span) }
    }
}

fn supported_atomic_scalar(sc: Scalar): bool {
    if sc.is(Scalar.Bool) { return true }
    let width = sc.integer_width()
    width == 8u32 || width == 16u32 || width == 32u32 || width == 64u32
}

fn is_va_list_slot(read program: Program, read block: Block, read values: List<DataType>, slot: usize): bool {
    slot < values.len() && (is_pointer_like(program, values[slot]) || is_local_storage_slot(block, slot) || is_borrow_owned_slot(block, slot))
}

fn is_va_arg_type(read program: Program, ty: DataType): bool {
    if program.types.byte_slice_pointer_of(ty).is_present() { return false }
    if program.types.is_thin_pointer(ty) || program.types.is_pointer(ty.id()) { return true }
    if let present(sc) = ty.scalar() {
        return !sc.is(Scalar.F32) && !sc.is(Scalar.Bool) && !sc.is(Scalar.Char) &&
            !sc.is(Scalar.Unit) && !sc.is(Scalar.Never) &&
            (sc.integer_width() == 0u32 || sc.integer_width() >= 32u32)
    }
    if let present(pid) = program.types.product_of(ty) {
        if let present(item) = nominal_product(program, pid) {
            return !item.byte_tail && item.copyable
        }
    }
    false
}

fn compatible_store_value(read program: Program, target_ty: DataType, val_ty: DataType): bool {
    let ptr_store_ok = if let present(sp) = program.types.pointer_of(target_ty), let present(vp) = program.types.pointer_of(val_ty) {
        let access_ok = match sp.access {
            PointerAccess.Read => true,
            PointerAccess.Mut => if let PointerAccess.Mut = vp.access { true } else { false }
        }
        let raw_s = match sp.pointee { Pointee.Scalar(Scalar.U8) | Pointee.Scalar(Scalar.Unit) => true, _ => false }
        let raw_v = match vp.pointee { Pointee.Scalar(Scalar.U8) | Pointee.Scalar(Scalar.Unit) => true, _ => false }
        access_ok && (sp.pointee.identity_key() == vp.pointee.identity_key() ||
            program.types.pointee_value_type(sp.pointee).is(program.types.pointee_value_type(vp.pointee)) || raw_s || raw_v)
    } else if program.types.callable_of(target_ty).is_present() && program.types.callable_of(val_ty).is_present() {
        target_ty.is(val_ty)
    } else { false }
    compatible_operand(program, target_ty, val_ty) || ptr_store_ok ||
        compatible_fat_ptr(program, target_ty, val_ty) ||
        (if let present(inner) = program.types.stored_type(val_ty) { compatible_operand(program, target_ty, inner) } else { false })
}

fn verify_ext_op(read program: Program, read block: Block, read values: List<DataType>, ext: ExtOp, span: Span): DataType throws InvalidIr {
    let k = ext.kind
    if k == 90u8 {
        if ext.a >= values.len() || program.types.enumeration_of(ext.decode_type()).is_none() {
            throw InvalidIr(Violation.Operand, span)
        }
        return DataType.from_scalar(Scalar.Usize)
    }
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
        let present(CopyPayload.Scalar(dst_sc)) = program.types.optional_payload_of(res_ty) else { throw InvalidIr(Violation.Operand, span) }
        if ext.a >= values.len() || dst_sc.integer_width() == 0u32 { throw InvalidIr(Violation.Operand, span) }
        let present(src_sc) = values[ext.a].scalar() else { throw InvalidIr(Violation.Operand, span) }
        if src_sc.integer_width() == 0u32 && !src_sc.is_float() { throw InvalidIr(Violation.Operand, span) }
        return res_ty
    }
    if k == 43u8 {
        let res_ty = ext.decode_type()
        let present(sc) = res_ty.scalar() else { throw InvalidIr(Violation.Operand, span) }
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
        let present(sc) = values[ext.a].scalar() else { throw InvalidIr(Violation.Operand, span) }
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
        let present(sc) = res_ty.scalar() else { throw InvalidIr(Violation.Operand, span) }
        let width = if sc.is_float() { sc.float_width() } else { sc.integer_width() }
        if width == 0u32 || ext.flags > 1u8 || ext.a >= values.len() { throw InvalidIr(Violation.Operand, span) }
        let arr = if let present((a, _)) = program.types.array_place(values[ext.a]) { a }
            else if let present(a) = program.types.array_of(values[ext.a]) { a }
            else { throw InvalidIr(Violation.Operand, span) }
        if !arr.element.is(Scalar.U8) || arr.count != (width / 8u32) as usize {
            throw InvalidIr(Violation.Operand, span)
        }
        return res_ty
    }
    if k == 1u8 {
        if ext.a >= values.len() || !is_pointer_like(program, values[ext.a]) { throw InvalidIr(Violation.Operand, span) }
        return DataType.from_scalar(Scalar.Usize)
    }
    if k == 2u8 {
        if ext.a >= values.len() || !is_pointer_like(program, values[ext.a]) { throw InvalidIr(Violation.Operand, span) }
        return DataType.from_scalar(Scalar.Bool)
    }
    if k == 3u8 {
        if ext.flags != 0u8 || ext.a >= values.len() { throw InvalidIr(Violation.Operand, span) }
        let result = ext.decode_type()
        try verify_ext_decoded_type(program, result, span)
        let actual = values[ext.a]
        let ptr_like_a = is_pointer_like(program, actual) || is_enum_place_value(program, actual) ||
            program.types.callable_of(actual).is_present() || program.types.is_raw_byte_pointer(actual) ||
            program.types.read_atomic_of(actual).is_present() || program.types.optional_cell_of(actual).is_present()
        let ptr_like_r = is_pointer_like(program, result) || is_enum_place_value(program, result) ||
            program.types.callable_of(result).is_present() || program.types.is_raw_byte_pointer(result) ||
            program.types.read_atomic_of(result).is_present() || program.types.optional_cell_of(result).is_present()
        let fat_like_a = is_fat_ptr_like(program, actual) || program.types.erased_of(actual).is_present() ||
            program.types.region_product_of(actual).is_present() || program.types.read_byte_product_of(actual).is_present()
        let fat_like_r = is_fat_ptr_like(program, result) || program.types.erased_of(result).is_present() ||
            program.types.region_product_of(result).is_present() || program.types.read_byte_product_of(result).is_present()
        let scalar_width_match = {
            let aw = if let present(sc) = actual.scalar() { if sc.is_float() { sc.float_width() } else if sc.is(Scalar.Char) { 32u32 } else if sc.is(Scalar.Bool) { 1u32 } else { sc.integer_width() } }
                else if program.types.is_ordering(actual) { 32u32 } else { 0u32 }
            let rw = if let present(sc) = result.scalar() { if sc.is_float() { sc.float_width() } else if sc.is(Scalar.Char) { 32u32 } else if sc.is(Scalar.Bool) { 1u32 } else { sc.integer_width() } }
                else if program.types.is_ordering(result) { 32u32 } else { 0u32 }
            aw != 0u32 && aw == rw
        }
        let same_product = if let present(pa) = program.types.product_of(actual), let present(pr) = program.types.product_of(result) { pa.is(pr) }
            else if let present((pa, _)) = program.types.region_product_of(actual), let present(pr) = program.types.product_of(result) { pa.is(pr) }
            else if let present(pa) = program.types.product_of(actual), let present((pr, _)) = program.types.region_product_of(result) { pa.is(pr) }
            else { false }
        let ok = compatible_operand(program, result, actual) || (ptr_like_a && ptr_like_r) || (fat_like_a && fat_like_r) || scalar_width_match || same_product
        if !ok { throw InvalidIr(Violation.Operand, span) }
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
        let ok = is_pointer_like(program, actual) || is_enum_place_value(program, actual) || is_borrow_owned_slot(block, ext.a) ||
            (is_fat_ptr_like(program, actual) && is_fat_ptr_like(program, result))
        if !ok { throw InvalidIr(Violation.Operand, span) }
        return result
    }
    if k == 6u8 {
        if ext.flags > 2u8 || ext.a >= values.len() || ext.b >= values.len() {
            throw InvalidIr(Violation.Operand, span)
        }
        let stored_ty = ext.decode_type()
        try verify_ext_decoded_type(program, stored_ty, span)
        let dest_ty = values[ext.a]
        if ext.flags == 2u8 {
            // Explicit raw backing-storage spill (emitted only for LocalStorage arrays).
            var raw_ok = false
            if is_local_storage_slot(block, ext.a),
                let present(place_info) = program.types.place_of(dest_ty) {
                let (pointee, access) = place_info
                if let Pointee.Array(arr) = pointee, let PointerAccess.Mut = access,
                    let present((cap, arr_align)) = backing_array_layout(arr),
                    let present(lay) = nylon_types.store.layout.object_layout(program.types, stored_ty.id()) {
                    let needed_align = if lay.alignment > 16u64 { 16u64 } else { lay.alignment }
                    raw_ok = lay.size <= cap && needed_align <= arr_align
                }
            }
            if !raw_ok { throw InvalidIr(Violation.Operand, span) }
        } else if !(is_pointer_like(program, dest_ty) || is_enum_place_value(program, dest_ty)) ||
            !ext6_dest_compatible(program, dest_ty, stored_ty) {
            throw InvalidIr(Violation.Operand, span)
        }
        if !compatible_store_value(program, stored_ty, values[ext.b]) { throw InvalidIr(Violation.Operand, span) }
        return DataType.from_scalar(Scalar.Unit)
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
        return DataType.from_scalar(Scalar.Unit)
    }
    if k == 8u8 {
        if ext.flags > 1u8 || ext.a >= values.len() || ext.b >= values.len() { throw InvalidIr(Violation.Operand, span) }
        if !is_pointer_like(program, values[ext.a]) || !values[ext.b].is_scalar(Scalar.Usize) {
            throw InvalidIr(Violation.Operand, span)
        }
        let result = ext.decode_type()
        try verify_ext_decoded_type(program, result, span)
        if ext.flags == 1u8 {
            if program.types.byte_slice_pointer_of(result).is_present(),
                let present(pointer) = program.types.pointer_of(values[ext.a]), pointer.is_scalar_pointee(Scalar.U8) {
                return result
            }
            throw InvalidIr(Violation.Operand, span)
        }
        let fat_result = is_fat_ptr_like(program, result) ||
            program.types.is_slice(result.id()) ||
            (program.types.is_view(result.id()) && program.types.is_slice(program.types.view(result.id()).payload))
        if !fat_result { throw InvalidIr(Violation.Operand, span) }
        return result
    }
    if k >= 9u8 && k <= 11u8 {
        if ext.flags > 1u8 { throw InvalidIr(Violation.Operand, span) }
        if ext.flags == 1u8 {
            let res_ty = ext.decode_type()
            try verify_ext_decoded_type(program, res_ty, span)
            let field_pair: (DataType, DataType)? = if let present(pid) = program.types.product_of(res_ty) {
                let present(prod) = nominal_product(program, pid) else { throw InvalidIr(Violation.Operand, span) }
                if prod.fields.len() != 2usize { throw InvalidIr(Violation.Operand, span) }
                present((prod.fields[0usize], prod.fields[1usize]))
            } else {
                let tid = res_ty.id()
                if program.types.contains(tid) && program.types.is_product(tid) {
                    let fields = read program.types.product(tid).fields
                    if fields.len() == 2usize {
                        present((DataType.Store(fields[0usize].ty), DataType.Store(fields[1usize].ty)))
                    } else { none }
                } else { none }
            }
            let present((first_field, second_field)) = field_pair else { throw InvalidIr(Violation.Operand, span) }
            let present(sc) = first_field.scalar() else { throw InvalidIr(Violation.Operand, span) }
            if !second_field.is_scalar(Scalar.Bool) { throw InvalidIr(Violation.Operand, span) }
            if ext.a >= values.len() || ext.b >= values.len() || sc.integer_width() == 0u32 ||
                !values[ext.a].is(DataType.from_scalar(sc)) || !values[ext.b].is(DataType.from_scalar(sc)) {
                throw InvalidIr(Violation.Operand, span)
            }
            return res_ty
        }
        if ext.a >= values.len() || ext.b >= values.len() || ext.scalar.integer_width() == 0u32 ||
            !values[ext.a].is(DataType.from_scalar(ext.scalar)) || !values[ext.b].is(DataType.from_scalar(ext.scalar)) {
            throw InvalidIr(Violation.Operand, span)
        }
        let present(res_ty) = program.types.find_optional_data(CopyPayload.Scalar(ext.scalar)) else { throw InvalidIr(Violation.Operand, span) }
        return res_ty
    }
    if k >= 12u8 && k <= 14u8 {
        if ext.a >= values.len() || ext.b >= values.len() || ext.scalar.integer_width() == 0u32 ||
            !values[ext.a].is(DataType.from_scalar(ext.scalar)) || !values[ext.b].is(DataType.from_scalar(ext.scalar)) {
            throw InvalidIr(Violation.Operand, span)
        }
        return DataType.from_scalar(ext.scalar)
    }
    if k == 15u8 {
        if ext.a >= values.len() || ext.scalar.integer_width() == 0u32 || !values[ext.a].is(DataType.from_scalar(ext.scalar)) {
            throw InvalidIr(Violation.Operand, span)
        }
        return DataType.from_scalar(if ext.flags == 0u8 || ext.flags == 1u8 { Scalar.U32 } else { ext.scalar })
    }
    if k == 16u8 {
        if ext.a >= values.len() || ext.b >= values.len() || ext.scalar.integer_width() == 0u32 ||
            !values[ext.a].is(DataType.from_scalar(ext.scalar)) || !values[ext.b].is(DataType.from_scalar(Scalar.U32)) {
            throw InvalidIr(Violation.Operand, span)
        }
        return DataType.from_scalar(ext.scalar)
    }
    if k == 17u8 {
        if ext.flags != 0u8 { throw InvalidIr(Violation.Operand, span) }
        let prod_id = ProductId(ext.mod_idx, ext.type_idx)
        let present(item) = nominal_product(program, prod_id) else { throw InvalidIr(Violation.Product, span) }
        if ext.a >= values.len() || ext.b >= values.len() || ext.c >= item.fields.len() ||
            !is_pointer_like(program, values[ext.a]) {
            throw InvalidIr(Violation.Operand, span)
        }
        let base_ty = values[ext.a]
        if let present((place_prod, access)) = program.types.product_place(base_ty) {
            if !place_prod.is(prod_id) { throw InvalidIr(Violation.Operand, span) }
            if let PointerAccess.Read = access { throw InvalidIr(Violation.Operand, span) }
        } else if let present((cell_prod, access)) = program.types.optional_cell_of(base_ty) {
            if !cell_prod.is(prod_id) { throw InvalidIr(Violation.Operand, span) }
            if let PointerAccess.Read = access { throw InvalidIr(Violation.Operand, span) }
        } else if let present(pointer) = program.types.pointer_of(base_ty) {
            if let PointerAccess.Read = pointer.access { throw InvalidIr(Violation.Operand, span) }
            if let Pointee.Product(ptr_prod) = pointer.pointee, !ptr_prod.is(prod_id) {
                throw InvalidIr(Violation.Operand, span)
            }
        }
        if !compatible_store_value(program, item.fields[ext.c], values[ext.b]) {
            throw InvalidIr(Violation.Operand, span)
        }
        return DataType.from_scalar(Scalar.Unit)
    }
    if k == 19u8 {
        if ext.a >= values.len() || !is_pointer_like(program, values[ext.a]) { throw InvalidIr(Violation.Operand, span) }
        try verify_ext_decoded_type(program, ext.decode_type(), span)
        return DataType.from_scalar(Scalar.Unit)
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
        return program.types.optional_cell(payload, PointerAccess.Mut)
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
        return if ext.flags == 1u8 { program.types.optional_cell(elem_prod, PointerAccess.Mut) }
            else { program.types.place(Pointee.Product(elem_prod), PointerAccess.Read) }
    }
    if k == 22u8 {
        if ext.a >= values.len() { throw InvalidIr(Violation.Operand, span) }
        let present(src) = values[ext.a].scalar() else { throw InvalidIr(Violation.Operand, span) }
        if !src.has_scalar_storage() || !ext.scalar.has_scalar_storage() ||
            src.hosted_layout().size != ext.scalar.hosted_layout().size {
            throw InvalidIr(Violation.Operand, span)
        }
        return DataType.from_scalar(ext.scalar)
    }
    if k == 23u8 {
        if lookup(program, FunctionId(ext.mod_idx, ext.type_idx)).is_none() {
            throw InvalidIr(Violation.CallTarget, span)
        }
        return program.types.thin_pointer(nylon_types.ThinPointer(nylon_types.PointerAccess.Read, Pointee.Scalar(Scalar.U8)))
    }
    if k == 24u8 {
        if ext.a >= values.len() { throw InvalidIr(Violation.Operand, span) }
        return DataType.from_scalar(Scalar.Unit)
    }
    if k == 50u8 {
        if ext.flags != 0u8 || !is_va_list_slot(program, block, values, ext.a) {
            throw InvalidIr(Violation.Operand, span)
        }
        return DataType.from_scalar(Scalar.Unit)
    }
    if k == 51u8 {
        if ext.flags != 0u8 || !is_va_list_slot(program, block, values, ext.a) {
            throw InvalidIr(Violation.Operand, span)
        }
        let res_ty = ext.decode_type()
        try verify_ext_decoded_type(program, res_ty, span)
        if !is_va_arg_type(program, res_ty) { throw InvalidIr(Violation.Operand, span) }
        return res_ty
    }
    if k == 52u8 {
        if ext.flags != 0u8 || ext.a == ext.b ||
            !is_va_list_slot(program, block, values, ext.a) ||
            !is_va_list_slot(program, block, values, ext.b) {
            throw InvalidIr(Violation.Operand, span)
        }
        return DataType.from_scalar(Scalar.Unit)
    }
    if k == 53u8 {
        if ext.flags != 0u8 || !is_va_list_slot(program, block, values, ext.a) {
            throw InvalidIr(Violation.Operand, span)
        }
        return DataType.from_scalar(Scalar.Unit)
    }
    if k == 54u8 {
        if ext.a >= values.len() || !program.types.is_ordering(values[ext.a]) {
            throw InvalidIr(Violation.Operand, span)
        }
        return DataType.from_scalar(Scalar.Unit)
    }
    if k == 55u8 {
        if ext.flags < 1u8 || (ext.flags > 4u8 && ext.flags < 10u8) || ext.flags > 15u8 || ext.a >= values.len() || ext.b >= values.len() || ext.c >= values.len() {
            throw InvalidIr(Violation.Operand, span)
        }
        let present((sc, _)) = program.types.scalar_place(values[ext.a]) else { throw InvalidIr(Violation.Operand, span) }
        if !sc.is(ext.scalar) || !supported_atomic_scalar(sc) {
            throw InvalidIr(Violation.Operand, span)
        }
        if !values[ext.b].is_scalar(sc) || !program.types.is_ordering(values[ext.c]) {
            throw InvalidIr(Violation.Operand, span)
        }
        return DataType.from_scalar(if ext.flags == 1u8 { Scalar.Unit } else { sc })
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
            let present(res_ty) = program.types.find_optional_data(CopyPayload.ReadEnumeration(dst)) else { throw InvalidIr(Violation.Enumeration, span) }
            return res_ty
        }
        let dst = ProductId(ext.mod_idx, ext.type_idx)
        let src = ProductId(ext.b, ext.c)
        if nominal_product(program, dst).is_none() || nominal_product(program, src).is_none() {
            throw InvalidIr(Violation.Product, span)
        }
        if !is_pointer_like(program, values[ext.a]) { throw InvalidIr(Violation.Operand, span) }
        let present(res_ty) = program.types.find_optional_data(CopyPayload.ReadProduct(dst)) else { throw InvalidIr(Violation.Product, span) }
        return res_ty
    }
    throw InvalidIr(Violation.Operand, span)
}

// Checks a parameter that is a store place or thin pointer; false when it is neither.
fn verify_view_parameter(read program: Program, ty: DataType, span: Span): bool throws InvalidIr {
    if let present(pointer) = program.types.pointer_of(ty) {
        try verify_thin_pointer(program, pointer, span)
        return true
    }
    let present((pointee, access)) = program.types.place_of(ty) else { return false }
    match pointee {
        Pointee.Array(array) => { if array.hosted_layout().is_none() { throw InvalidIr(Violation.Parameter, span) } },
        Pointee.Product(id) => { if nominal_product(program, id).is_none() { throw InvalidIr(Violation.Product, span) } },
        Pointee.Enumeration(id) => {
            if let PointerAccess.Read = access, enumeration(program, id).is_none() { throw InvalidIr(Violation.Enumeration, span) }
        },
        Pointee.Scalar(scalar) => { if !scalar.has_scalar_storage() { throw InvalidIr(Violation.Parameter, span) } },
        _ => {}
    }
    true
}

// The product behind a product place or a thin pointer to a product.
fn product_view(read program: Program, ty: DataType): ProductId? {
    if let present((id, _)) = program.types.product_place(ty) { return present(id) }
    if let present(pointer) = program.types.pointer_of(ty), let Pointee.Product(id) = pointer.pointee { return present(id) }
    none
}

fn verify_block(read program: Program, read layouts: List<List<LayoutFacts?>>, id: FunctionId,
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
            Operation.SliceRange(base, lower, upper, inclusive, element) => {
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
            },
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
            Operation.InlineAssembly(assembly) => try verify_assembly(values, assembly, span),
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
            Operation.FinishResult => {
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
            },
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
                    let present(argument) = cell_result_source(program, callee) else { throw InvalidIr(Violation.Return, block.span) }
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
    if program.types.read_atomic_of(function.result).is_present() {
        throw InvalidIr(Violation.Return, function.span)
    }
    if program.types.optional_cell_of(function.result).is_present() {
        throw InvalidIr(Violation.Return, function.span)
    }
    if let present(array) = program.types.array_of(function.result), array.hosted_layout().is_none() {
        throw InvalidIr(Violation.Return, function.span)
    }
    try verify_value_storage(program, layouts, function.result, function.span)
    for root in function.owned.as_slice() {
        try verify_value_storage(program, layouts, root.value_type, function.span)
    }
    if let present(pointer) = program.types.pointer_of(function.result) { try verify_thin_pointer(program, pointer, function.span) }
    if let present(id) = program.types.callable_of(function.result) { try verify_callable(program, id, function.span) }
    if !program.types.is_ordering(function.result) && program.types.byte_slice_pointer_of(function.result).is_none() &&
        program.types.product_of(function.result).is_none() && program.types.enumeration_of(function.result).is_none() &&
        program.types.array_of(function.result).is_none() &&
        program.types.callable_of(function.result).is_none() && program.types.erased_of(function.result).is_none() &&
        program.types.read_byte_product_of(function.result).is_none() && !program.types.is_raw_byte_pointer(function.result) &&
        program.types.outcome_of(function.result).is_none() && program.types.optional_payload_of(function.result).is_none() &&
        !program.types.is_text_data(function.result) && program.types.mutable_bytes_of(function.result).is_none() &&
        program.types.tracked_slice_of(function.result).is_none() && program.types.region_product_of(function.result).is_none() &&
        program.types.exclusive_byte_descriptor_of(function.result).is_none(),
        let DataType.Store(id) = function.result {
        if !program.types.contains(id) || nylon_types.store.layout.object_layout(program.types, id).is_none() {
            throw InvalidIr(Violation.Return, function.span)
        }
    }
    var region_parameter: usize? = none
    for index in 0usize..function.parameters.len() {
        let parameter = function.parameters[index]
        try verify_value_storage(program, layouts, parameter, function.span)
        if let present(id) = program.types.callable_of(parameter) { try verify_callable(program, id, function.span) }
        if parameter.is_scalar(Scalar.Never) { throw InvalidIr(Violation.Parameter, function.span) }
        if let present(pointer) = program.types.pointer_of(parameter) { try verify_thin_pointer(program, pointer, function.span) } else if let present((id, place_access)) = program.types.enumeration_place(parameter), let PointerAccess.Read = place_access {
                if enumeration(program, id).is_none() { throw InvalidIr(Violation.Enumeration, function.span) }
            } else if let present((array, _)) = program.types.array_place(parameter) {
                if array.hosted_layout().is_none() { throw InvalidIr(Violation.Parameter, function.span) }
            } else if let present((id, _)) = program.types.product_place(parameter) {
                if nominal_product(program, id).is_none() { throw InvalidIr(Violation.Product, function.span) }
            } else if let present((scalar, _)) = program.types.scalar_place(parameter) {
                if !scalar.has_scalar_storage() { throw InvalidIr(Violation.Parameter, function.span) }
            } else if let present(scalar) = program.types.read_atomic_of(parameter) {
                if !scalar.has_scalar_storage() || function.c_symbol.is_present() {
                    throw InvalidIr(Violation.Parameter, function.span)
                }
            } else if program.types.is_ordering(parameter) || program.types.byte_slice_pointer_of(parameter).is_present() {
            } else if let present(id) = program.types.product_of(parameter) {
                if nominal_product(program, id).is_none() { throw InvalidIr(Violation.Product, function.span) }
            } else if let present(id) = program.types.enumeration_of(parameter) {
                if enumeration(program, id).is_none() { throw InvalidIr(Violation.Enumeration, function.span) }
            } else if program.types.is_raw_byte_pointer(parameter) {
                throw InvalidIr(Violation.Parameter, function.span)
            } else if let present((_, access)) = program.types.optional_cell_of(parameter) {
                match access {
                    PointerAccess.Read => { if function.c_symbol.is_present() { throw InvalidIr(Violation.Parameter, function.span) } },
                    PointerAccess.Mut => { throw InvalidIr(Violation.Parameter, function.span) }
                }
            } else if let present(id) = program.types.read_byte_product_of(parameter) {
                if !has_byte_tail(program, id) { throw InvalidIr(Violation.Product, function.span) }
            } else if program.types.callable_of(parameter).is_present() || program.types.erased_of(parameter).is_present() {
            } else if let present(array) = program.types.array_of(parameter) {
                if array.hosted_layout().is_none() { throw InvalidIr(Violation.Parameter, function.span) }
            } else if let present(outcome) = program.types.outcome_of(parameter) {
                try verify_outcome(program, outcome, function.span)
            } else if let present(payload) = program.types.optional_payload_of(parameter) {
                try verify_payload(program, payload, function.span, true)
            } else if let present((element, backing)) = program.types.tracked_slice_of(parameter) {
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
                        if !program.types.contains(id) || nylon_types.store.layout.object_layout(program.types, id).is_none() {
                            throw InvalidIr(Violation.Parameter, function.span)
                        }
                    },
                    _ => {}
                }
            } else if let present(backing) = program.types.mutable_bytes_of(parameter) {
                if !backing.is(SliceBacking.Anonymous) || function.c_symbol.is_present() {
                    throw InvalidIr(Violation.Parameter, function.span)
                }
            } else if let present((id, backing)) = program.types.exclusive_byte_descriptor_of(parameter) {
                let present(item) = nominal_product(program, id) else { throw InvalidIr(Violation.Product, function.span) }
                if !exclusive_byte_descriptor(program.types, item) || !backing.is(SliceBacking.Anonymous) || function.c_symbol.is_present() {
                    throw InvalidIr(Violation.Parameter, function.span)
                }
            } else if let present((id, backing)) = program.types.region_product_of(parameter) {
                if region_product(program, id).is_none() { throw InvalidIr(Violation.Product, function.span) }
                if !backing.is(SliceBacking.Static) && program.types.region_parameter_of(parameter).is_none() {
                    throw InvalidIr(Violation.Parameter, function.span)
                }
            } else if program.types.is_text_data(parameter) {
            } else if let DataType.Store(id) = parameter {
                if !program.types.contains(id) || nylon_types.store.layout.object_layout(program.types, id).is_none() {
                    throw InvalidIr(Violation.Parameter, function.span)
                }
            }
        if let present(source) = program.types.region_parameter_of(parameter) {
            if source >= function.parameters.len() { throw InvalidIr(Violation.Parameter, function.span) }
            if region_parameter.is_none() { region_parameter = present(source) }
        }
    }
    if let present(id) = program.types.product_of(function.result), product(program, id).is_none() {
        throw InvalidIr(Violation.Product, function.span)
    }
    if let present((id, backing)) = program.types.region_product_of(function.result) {
        if region_product(program, id).is_none() { throw InvalidIr(Violation.Product, function.span) }
        match backing {
            SliceBacking.Static => {},
            SliceBacking.Anonymous | SliceBacking.Temporary(_) => { throw InvalidIr(Violation.Return, function.span) },
            SliceBacking.Parameter(source) => {
                if region_parameter != present(source) && (source >= function.parameters.len() ||
                    (!program.types.is_receiver_borrow(function.parameters[source]) &&
                        (if let present(_) = program.types.mut_product_place(function.parameters[source]) { false } else { true }))) {
                    throw InvalidIr(Violation.Return, function.span)
                }
            }
        }
    }
    if program.types.exclusive_byte_descriptor_of(function.result).is_present() {
        throw InvalidIr(Violation.Return, function.span)
    }
    if program.types.mutable_bytes_of(function.result).is_present() {
        if function.parameters.is_empty() { throw InvalidIr(Violation.Return, function.span) }
    }
    let result_param_text = if let present(SliceBacking.Parameter(_)) = program.types.text_backing_of(function.result) { true } else { false }
    if (result_param_text || program.types.tracked_slice_of(function.result).is_present()) && !program.types.is_plain_view_data(function.result) {
        let has_recv = !function.parameters.is_empty()
        if let present(source) = program.types.region_parameter_of(function.result) {
            if region_parameter != present(source) && !(source == 0usize && has_recv) && source >= function.parameters.len() {
                throw InvalidIr(Violation.Return, function.span)
            }
        } else if !has_recv {
            throw InvalidIr(Violation.Return, function.span)
        }
        if let present((element, _)) = program.types.tracked_slice_of(function.result) {
            match element {
                SliceElement.Product(id) => {
                    if nominal_product(program, id).is_none() { throw InvalidIr(Violation.Product, function.span) }
                },
                SliceElement.Enumeration(id) => {
                    if enumeration(program, id).is_none() { throw InvalidIr(Violation.Enumeration, function.span) }
                },
                SliceElement.Optional(payload) => try verify_payload(program, payload, function.span, true),
                SliceElement.Store(id) => {
                    if !program.types.contains(id) || nylon_types.store.layout.object_layout(program.types, id).is_none() {
                        throw InvalidIr(Violation.Return, function.span)
                    }
                },
                _ => {}
            }
        }
    }
    if let present(id) = program.types.enumeration_of(function.result), enumeration(program, id).is_none() {
        throw InvalidIr(Violation.Enumeration, function.span)
    }
    if let present(outcome) = program.types.outcome_of(function.result) { try verify_outcome(program, outcome, function.span) }
    if let present(payload) = program.types.optional_payload_of(function.result) { try verify_payload(program, payload, function.span, true) }
    let constructed = function.constructed_result(program.types)
    if let present(id) = program.types.mut_product_place(function.result) {
        let present(item) = nominal_product(program, id) else { throw InvalidIr(Violation.Product, function.span) }
        if function.c_symbol.is_present() || function.error.is_present() {
            throw InvalidIr(Violation.Return, function.span)
        }
        if constructed.is_present() {
            if item.byte_tail || layouts[id.module_index][id.index].is_none() || item.region_field.is_present() {
                throw InvalidIr(Violation.Return, function.span)
            }
            for field in item.fields.as_slice() {
                if let present(scalar) = field.scalar(), !scalar.has_scalar_storage() {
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
        if cell_result_source(program, function).is_none() {
            if let present((id, place_access)) = program.types.product_place(function.result), let PointerAccess.Read = place_access {
                    if nominal_product(program, id).is_none() { throw InvalidIr(Violation.Product, function.span) }
                } else if let present((_, _)) = program.types.scalar_place(function.result) {} else if program.types.byte_slice_pointer_of(function.result).is_present() {} else if let present(id) = program.types.read_byte_product_of(function.result) {
                    if !has_byte_tail(program, id) { throw InvalidIr(Violation.Return, function.span) }
                } else if program.types.optional_payload_of(function.result).is_present() {
                } else if program.types.is_static_bytes_data(function.result) {
                    throw InvalidIr(Violation.Return, function.span)
                } else if let present(backing) = program.types.text_backing_of(function.result) {
                    match backing {
                        SliceBacking.Anonymous | SliceBacking.Parameter(_) => {},
                        _ => { throw InvalidIr(Violation.Return, function.span) }
                    }
                } else if program.types.tracked_slice_of(function.result).is_present() ||
                    program.types.mutable_bytes_of(function.result).is_present() ||
                    program.types.region_product_of(function.result).is_present() {
                } else {
                    throw InvalidIr(Violation.Return, function.span)
                }
        }
    } else if let present(id) = program.types.read_product_place(function.result) {
        if nominal_product(program, id).is_none() { throw InvalidIr(Violation.Product, function.span) }
    } else if let present(id) = program.types.read_byte_product_of(function.result) {
        if !has_byte_tail(program, id) || function.parameters.is_empty() {
            throw InvalidIr(Violation.Return, function.span)
        }
    } else if (if let present((SliceElement.Byte, SliceBacking.Anonymous)) = program.types.tracked_slice_of(function.result) { true } else { false }) ||
        (if let present(SliceBacking.Anonymous) = program.types.text_backing_of(function.result) { true } else { false }) {
        if function.parameters.is_empty() { throw InvalidIr(Violation.Return, function.span) }
    } else if program.types.is_raw_byte_pointer(function.result) {
        throw InvalidIr(Violation.Return, function.span)
    } else if let present((_, _)) = program.types.scalar_place(function.result) {
        // A scalar view result (`read S from self`) derives from a parameter, like product views.
        if function.parameters.is_empty() { throw InvalidIr(Violation.Return, function.span) }
    } else if program.types.stored_type(function.result).is_present() ||
        (program.types.is_byte_view_data(function.result) && !program.types.is_static_bytes_data(function.result) && program.types.region_parameter_of(function.result).is_none()) {
        throw InvalidIr(Violation.Return, function.span)
    }
    if let present((el, eb)) = program.types.tracked_slice_of(function.result),
        let SliceBacking.Anonymous = eb, let SliceElement.Product(id) = el {
        if nominal_product(program, id).is_none() { throw InvalidIr(Violation.Product, function.span) }
        if function.parameters.is_empty() { throw InvalidIr(Violation.Return, function.span) }
    }
    if let present(error) = function.error {
        try verify_value_storage(program, layouts, error, function.span)
        let ok_result = program.types.is_effect_success(function.result) || program.types.is_byte_view_data(function.result) || program.types.slice_of(function.result).is_present() || program.types.is_text_data(function.result) || program.types.stored_type(function.result).is_present() || program.types.is_receiver_borrow(function.result) ||
            program.types.byte_slice_pointer_of(function.result).is_present() ||
            program.types.callable_of(function.result).is_present() ||
            program.types.region_product_of(function.result).is_present() ||
            program.types.mutable_bytes_of(function.result).is_present()
        let is_anon_bytes_err = if let present((SliceElement.Byte, SliceBacking.Anonymous)) = program.types.tracked_slice_of(error) { true } else { false }
        if program.types.is_thin_pointer(error) || program.types.optional_cell_of(error).is_present() || program.types.is_raw_byte_pointer(error) || program.types.array_of(error).is_present() || program.types.outcome_of(error).is_present() || is_anon_bytes_err { throw InvalidIr(Violation.Effect, function.span) }
        if program.types.effect_payload(error).is_none() || !ok_result {
            throw InvalidIr(Violation.Effect, function.span)
        }
        if let present(id) = program.types.product_of(error), product(program, id).is_none() {
            throw InvalidIr(Violation.Product, function.span)
        }
        if let present(id) = program.types.enumeration_of(error), enumeration(program, id).is_none() {
            throw InvalidIr(Violation.Enumeration, function.span)
        }
        if let present(payload) = program.types.optional_payload_of(error) { try verify_payload(program, payload, function.span, true) }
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
            if let present(_) = program.types.read_enumeration_place(parameter) { enum_places = true; break }
        }
        let (first, second) = successors(block.terminator)
        if let present(next) = second { pending.push(next) }
        if let present(next) = first { pending.push(next) }
    }
    if let present(source) = cell_result_source(program, function) { try verify_cell_return_source(program, function, visited, source) }
    if let present(result) = constructed {
        let present(item) = product(program, result) else { throw InvalidIr(Violation.Product, function.span) }
        try verify_result_initialization(function, item.fields.len())
    }
    if enum_places || !function.owned.is_empty() || (ownership && function_needs_owned_flow(program, function, visited)) {
        try verify_owned_flow(program, function)
    }
}

fn function_needs_owned_flow(read program: Program, read function: Function, read visited: List<bool>): bool {
    for parameter in function.parameters.as_slice() {
        if is_owned(program, parameter) { return true }
    }
    for index in 0usize..function.blocks.len() {
        if !visited[index] { continue }
        let block = read function.blocks[index]
        for instruction in block.instructions.as_slice() {
            let touches = match read instruction.operation {
                Operation.InitOwned(_, _) | Operation.MoveOwned(_) | Operation.OwnedOptionalPresent(_) | Operation.BorrowOwned(_, _) | Operation.DropOwned(_) | Operation.SplitOwned(_, _, _) | Operation.ReplaceOptionalCell(_, _, _) => true,
                Operation.BlackBox(ty, _) => is_owned(program, ty),
                Operation.Construct(pid, _) => is_owned(program, program.types.product_data(pid)),
                Operation.SliceLiteral(element, _) => is_owned(program, program.types.slice_element_value_type(element)),
                Operation.ConstructVariant(eid, _, _) | Operation.EnumVariant(eid, _) =>
                    is_owned(program, program.types.enumeration_data(eid)),
                Operation.ConstructOutcome(outcome, _, _) =>
                    is_owned(program, program.types.effect_value_type(outcome.ok)) ||
                    is_owned(program, program.types.effect_value_type(outcome.err)),
                Operation.ConstructOptional(payload, _) =>
                    is_owned(program, program.types.copy_value_type(payload)),
                Operation.Call(cid, _) | Operation.CallVariadic(cid, _, _) | Operation.RawWitnessCall(cid, _, _) | Operation.CaptureCall(cid, _) => {
                    let callee = read program.modules[cid.module_index].functions[cid.index]
                    is_owned(program, callee.result) ||
                        (if let present(err) = callee.error { is_owned(program, err) } else { false })
                },
                Operation.Ext(ext) => ext.kind == 5u8 && is_owned(program, ext.decode_type()),
                _ => false
            }
            if touches { return true }
        }
        let term_touches = match read block.terminator {
            Terminator.Invoke(target, _, _, _, _) => if let super.InvokeTarget.DirectOwned(_, _, _) = target { true } else { false },
            Terminator.BranchReadVariant(_, _, _, _, _) | Terminator.SwitchOwnedOutcome(_, _, _, _, _, _) | Terminator.SwitchOwnedOptional(_, _, _, _, _) | Terminator.BranchOwnedVariant(_, _, _, _, _, _) => true,
            _ => false
        }
        if term_touches { return true }
    }
    false
}

pub parent fn check_program(read program: Program, mut issues: List<InvalidIr>): Unit throws InvalidIr {
    for item in program.statics.as_slice() {
        let valid = match item.initializer {
            nylon_types.StaticInitializer.Scalar(scalar, bits) | nylon_types.StaticInitializer.MutableScalar(scalar, bits) =>
                if !scalar.has_scalar_storage() { false }
                else if scalar.is(Scalar.Char) { valid_character(bits) }
                else if scalar.is_float() { scalar.is(Scalar.F64) || bits <= 0xffffffffu128 }
                else { bits <= (if scalar.is(Scalar.Bool) { 1u128 } else { scalar.integer_mask() }) },
            nylon_types.StaticInitializer.AtomicNull(pointee) => pointee.has_scalar_storage(),
            nylon_types.StaticInitializer.EmptyOptionalCell(payload) =>
                product(program, payload).is_none() || is_owned(program, program.types.product_data(payload))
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
        if signature.result.is_scalar(Scalar.Never) ||
            (if let present(CopyPayload.Scalar(Scalar.Never)) = signature.error { true } else { false }) { throw InvalidIr(Violation.CallTarget, Span(0, 0, 0)) }
        for parameter in signature.parameters.as_slice() {
            if let present((_, _)) = program.types.product_place(parameter) {} else if let present(_) = program.types.pointer_of(parameter) {} else if let present((_, _)) = program.types.scalar_place(parameter) {} else if program.types.product_of(parameter).is_present() || program.types.enumeration_of(parameter).is_present() {} else if program.types.byte_slice_pointer_of(parameter).is_present() {} else if program.types.read_byte_product_of(parameter).is_present() {} else if program.types.is_ordering(parameter) || program.types.read_atomic_of(parameter).is_present() || program.types.is_raw_byte_pointer(parameter) || program.types.optional_cell_of(parameter).is_present() || program.types.callable_of(parameter).is_present() || program.types.erased_of(parameter).is_present() || program.types.array_of(parameter).is_present() || program.types.outcome_of(parameter).is_present() { throw InvalidIr(Violation.CallTarget, Span(0, 0, 0)) } else if program.types.optional_payload_of(parameter).is_present() {} else if parameter.is_scalar(Scalar.Never) { throw InvalidIr(Violation.CallTarget, Span(0, 0, 0))             } else if let present(backing) = program.types.text_backing_of(parameter) {
                match backing {
                    SliceBacking.Anonymous | SliceBacking.Static => {},
                    _ => { throw InvalidIr(Violation.CallTarget, Span(0, 0, 0)) }
                }
            } else if program.types.region_product_of(parameter).is_present() || program.types.tracked_slice_of(parameter).is_present() {
            } else if program.types.mutable_bytes_of(parameter).is_present() || program.types.exclusive_byte_descriptor_of(parameter).is_present() {
                throw InvalidIr(Violation.CallTarget, Span(0, 0, 0))
            } else if let DataType.Store(id) = parameter {
                if !program.types.contains(id) || nylon_types.store.layout.object_layout(program.types, id).is_none() {
                    throw InvalidIr(Violation.CallTarget, Span(0, 0, 0))
                }
            } else {
                throw InvalidIr(Violation.CallTarget, Span(0, 0, 0))
            }
        }
    }
    for module_ir in program.modules.as_slice() {
        for entry in module_ir.enumerations.as_slice() {
            let present(item) = entry.as_view() else { continue }
            if !item.variants.is_empty() {
                let present(tag_type) = item.representation.tag() else { throw InvalidIr(Violation.Enumeration, item.span) }
                if tag_type.integer_width() == 0u32 || item.tags.is_empty() {
                    throw InvalidIr(Violation.Enumeration, item.span)
                }
                let mask = tag_type.integer_mask()
                for tag in item.tags.iter() {
                    if *tag > mask { throw InvalidIr(Violation.Enumeration, item.span) }
                }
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
                        if let present((_, _)) = program.types.scalar_place(field) {} else if let present((target, _)) = program.types.product_place(field) {
                                if nominal_product(program, target).is_none() { throw InvalidIr(Violation.Product, item.span) }
                            } else if let present(pointer) = program.types.pointer_of(field) {
                                try verify_thin_pointer(program, pointer, item.span)
                            } else if let present((target, place_access)) = program.types.enumeration_place(field), let PointerAccess.Read = place_access {
                                if enumeration(program, target).is_none() { throw InvalidIr(Violation.Enumeration, item.span) }
                            } else if let present(target) = program.types.product_of(field) {
                                if nominal_product(program, target).is_none() { throw InvalidIr(Violation.Product, item.span) }
                            } else if let present(target) = program.types.enumeration_of(field) {
                                if enumeration(program, target).is_none() { throw InvalidIr(Violation.Enumeration, item.span) }
                            } else if program.types.byte_slice_pointer_of(field).is_present() {} else if program.types.is_ordering(field) || program.types.read_atomic_of(field).is_present() || program.types.is_raw_byte_pointer(field) || program.types.optional_cell_of(field).is_present() || program.types.erased_of(field).is_present() { throw InvalidIr(Violation.Enumeration, item.span) } else if let present(target) = program.types.read_byte_product_of(field) {
                                if !has_byte_tail(program, target) { throw InvalidIr(Violation.Product, item.span) }
                            } else if let present(c) = program.types.callable_of(field) {
                                try verify_callable(program, c, item.span)
                            } else if field.is_scalar(Scalar.Never) { throw InvalidIr(Violation.Enumeration, item.span) } else if program.types.array_of(field).is_present() {} else if let present(payload) = program.types.optional_payload_of(field) {
                                try verify_payload(program, payload, item.span, !item.copyable)
                            } else if let present(outcome) = program.types.outcome_of(field) {
                                try verify_outcome(program, outcome, item.span)
                            } else if let present(backing) = program.types.text_backing_of(field) {
                                if let SliceBacking.Temporary(_) = backing { throw InvalidIr(Violation.Enumeration, item.span) }
                            } else if program.types.tracked_slice_of(field).is_present() || program.types.mutable_bytes_of(field).is_present() {
                            } else if let present((target, _)) = program.types.region_product_of(field) {
                                if nominal_product(program, target).is_none() { throw InvalidIr(Violation.Product, item.span) }
                            } else if program.types.exclusive_byte_descriptor_of(field).is_present() {
                                throw InvalidIr(Violation.Enumeration, item.span)
                            } else if let DataType.Store(id) = field {
                                if !program.types.contains(id) || nylon_types.store.layout.object_layout(program.types, id).is_none() {
                                    throw InvalidIr(Violation.Enumeration, item.span)
                                }
                            } else {
                                throw InvalidIr(Violation.Enumeration, item.span)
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
        if let nylon_types.StaticInitializer.EmptyOptionalCell(payload) = item.initializer, product(program, payload).is_present() {
            try verify_value_storage(program, layouts, program.types.optional_cell(payload, PointerAccess.Read), item.span)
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
                if (function.blocks.is_empty() && !function.owned.is_empty()) || !nylon_types.hosted_c_symbol(name) ||
                    (symbol.variadic && function.parameters.is_empty()) ||
                    name == b"nylon_rt_cleanup" || name == b"nylon_rt_unwind_begin" || name == b"nylon_rt_unwind_end" ||
                    name == b"nylon_rt_run_c" || name == b"nylon_rt_unwind_failed" ||
                    name == b"__gxx_personality_v0" ||

                    !program.types.is_c_value(function.result) || function.track_caller || function.error.is_present() || function.result_source.is_present() {
                    throw InvalidIr(Violation.CImport, function.span)
                }
                for parameter in function.parameters.as_slice() {
                    if !program.types.is_c_value(parameter) || parameter.is_scalar(Scalar.Never) {
                        throw InvalidIr(Violation.Parameter, function.span)
                    }
                }
                if let present(previous) = symbols.get(symbol.name) {
                    let earlier = lookup(program, *previous).or_panic()
                    if earlier.c_symbol.as_view().or_panic().variadic != symbol.variadic ||
                        earlier.c_symbol.as_view().or_panic().unwind != symbol.unwind ||
                        !nylon_types.same_c_signature(earlier.result, earlier.parameters.as_slice(), function.result, function.parameters.as_slice()) {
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
    let present(shape) = program.types.erased_of(values[subject]) else { throw InvalidIr(Violation.Operand, span) }
    if shape >= program.erased.len() { throw InvalidIr(Violation.Operand, span) }
}

// A place an erased view may point at: the erased data pointer stands for the method receiver.
fn erasable_place(read program: Program, value: DataType): bool {
    if let present((_, _)) = program.types.product_place(value) { true } else if let present((_, _)) = program.types.scalar_place(value) { true } else if let present((_, place_access)) = program.types.enumeration_place(value), let PointerAccess.Read = place_access { true } else { match value {
        _ => false,
    } }
}

// Each table function takes the receiver place first, then the shape method's parameters, and
// returns its result; parent tables follow the shape's parents.
fn verify_erased_table(read program: Program, read table: nylon_types.ErasedTable, span: Span): Unit throws InvalidIr {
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
        if !has_implementation(callee) || callee.c_symbol.is_present() || callee.error.is_present() || callee.parameters.len() != method.parameters.len() + 1usize ||
            !erasable_place(program, callee.parameters[0usize]) || !callee.result.is(method.result) {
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
