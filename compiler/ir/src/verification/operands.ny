import alloc.vec.{ List }
import nylon_foundation.{ Span }
import nylon_types.{ CopyPayload, DataType, EffectPayload, OutcomeType, Pointee, PointerAccess, ProductId, Scalar, SliceBacking, SliceElement }
import super.super.{ Block, Function, FunctionId, InvalidIr, Operation, Product, Program, Violation, enumeration, is_owned, nominal_product, product }
import super.super.layout.{ verify_thin_pointer }
import super.call_verification.{ verify_callable }

internal fn lookup(read program: Program, id: FunctionId): (read Function from program)? {
    if id.module_index >= program.modules.len() { return none }
    let module_ir = read program.modules[id.module_index]
    if id.index >= module_ir.functions.len() { return none }
    present(read module_ir.functions[id.index])
}

pub parent fn region_product(read program: Program, id: ProductId): (read Product from program)? {
    if let present(item) = nominal_product(program, id), !item.byte_tail && item.region_field.is_present() &&
        !exclusive_byte_descriptor(program.types, item) {
        present(item)
    } else { none }
}

internal fn exclusive_byte_descriptor(read types: nylon_types.TypeStore, read item: Product): bool {
    !item.copyable && !item.byte_tail && item.destructor.is_none() && item.region_field == present(0usize) &&
        item.fields.len() == 1usize && (if let present(SliceBacking.Anonymous) = types.mutable_bytes_of(item.fields[0usize]) { true } else { false })
}

pub parent fn scoped_byte_view(read program: Program, descriptor: ProductId?, site: u32, writable: bool, span: Span): DataType throws InvalidIr {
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

internal fn has_byte_tail(read program: Program, id: ProductId): bool {
    if let present(item) = nominal_product(program, id) { item.byte_tail } else { false }
}

internal fn compatible_operand(read program: Program, expected: DataType, actual: DataType): bool {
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
            if !read_expected {
                if let present(pointer) = actual_pointer { return if let Pointee.Enumeration(ae) = pointer.pointee,
                    let PointerAccess.Mut = pointer.access { ee.is(ae) } else { false } }
                return false
            }
            if let present(ae) = types.enumeration_of(actual) { return ee.is(ae) }
            if let present((ae, actual_access)) = types.enumeration_place(actual), let PointerAccess.Mut = actual_access { return ee.is(ae) }
            if let present(pointer) = actual_pointer { return if let Pointee.Enumeration(ae) = pointer.pointee { ee.is(ae) } else { false } }
            false
        },
        _ => false
    }
}

pub parent fn verify_place(read program: Program, read values: List<DataType>, operand: usize, span: Span): DataType throws InvalidIr {
    if operand < values.len(), let present(stored) = program.types.stored_type(values[operand]) { return stored }
    throw InvalidIr(Violation.Operand, span)
}

internal fn owned_root(read function: Function, index: usize, span: Span): DataType throws InvalidIr {
    if index >= function.owned.len() { throw InvalidIr(Violation.Ownership, span) }
    function.owned[index].value_type
}

internal fn verify_payload(read program: Program, payload: CopyPayload, span: Span, allow_owned: bool = false): Unit throws InvalidIr {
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

internal fn verify_outcome(read program: Program, outcome: OutcomeType, span: Span): Unit throws InvalidIr {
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

internal fn result_edge_payload(read program: Program, read function: Function, target: usize?,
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

pub parent fn verify_integer_operands(read values: List<DataType>, scalar: Scalar, count: Scalar,
    left: usize, right: usize, span: Span): DataType throws InvalidIr {
    if left >= values.len() || right >= values.len() ||
        scalar.integer_width() == 0u32 || count.integer_width() == 0u32 ||
        !values[left].is(DataType.from_scalar(scalar)) || !values[right].is(DataType.from_scalar(count)) {
        throw InvalidIr(Violation.Operand, span)
    }
    DataType.from_scalar(scalar)
}

pub parent fn is_destructor(read program: Program, id: FunctionId, read function: Function): bool {
    if function.parameters.is_empty() { return false }
    let present(owner) = program.types.mut_product_place(function.parameters[0usize]) else { return false }
    let present(item) = product(program, owner) else { return false }
    let present(destructor) = item.destructor else { return false }
    destructor.module_index == id.module_index && destructor.index == id.index
}

pub parent fn read_backing(read program: Program, read block: Block, read values: List<DataType>, value: usize): SliceBacking {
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

pub parent fn has_implementation(read callee: Function): bool {
    !callee.blocks.is_empty() || callee.c_symbol.is_present()
}
