import alloc.vec.{ List }
import nylon_foundation.{ Span }
import nylon_types.{ CopyPayload, DataType, Pointee, PointerAccess, ProductId, Scalar, ScalarArray, SliceElement }
import super.super.{ Block, InvalidIr, Operation, Product, Program, Violation, enumeration, nominal_product }
import super.super.layout.{ verify_thin_pointer }
import super.call_verification.{ verify_callable }
import super.operands.{ compatible_operand, has_byte_tail, verify_outcome, verify_payload }

pub parent fn is_pointer_like(read program: Program, ty: DataType): bool {
    if program.types.is_thin_pointer(ty) { return true }
    if program.types.read_atomic_of(ty).is_present() { return true }
    if let present((pointee, access)) = program.types.place_of(ty) {
        return match pointee {
            Pointee.Scalar(_) | Pointee.Array(_) => true,
            Pointee.Enumeration(_) => if let PointerAccess.Read = access { true } else { false },
            Pointee.Product(id) => !has_byte_tail(program, id),
            Pointee.Store(id) => program.types.is_array(id),
            _ => false
        }
    }
    program.types.optional_cell_of(ty).is_present() || program.types.callable_of(ty).is_present()
}

// Enum and optional fields reach read/replace ops as loaded field values; the backend
// addresses them in place, as it did before the stricter pointer checks.
pub parent fn is_enum_place_value(read program: Program, ty: DataType): bool {
    if program.types.enumeration_of(ty).is_present() { return true }
    program.types.optional_payload_of(ty).is_present()
}

pub parent fn is_fat_ptr_like(read program: Program, ty: DataType): bool {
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

pub parent fn backing_array_layout(arr: ScalarArray): (u64, u64)? {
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

pub parent fn is_local_storage_slot(read block: Block, slot: usize): bool {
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

pub parent fn ext6_dest_compatible(read program: Program, dest_ty: DataType, stored_ty: DataType): bool {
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

pub parent fn is_borrow_owned_slot(read block: Block, slot: usize): bool {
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

pub parent fn verify_ext_decoded_type(read program: Program, ty: DataType, span: Span): Unit throws InvalidIr {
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

pub parent fn supported_atomic_scalar(sc: Scalar): bool {
    if sc.is(Scalar.Bool) { return true }
    let width = sc.integer_width()
    width == 8u32 || width == 16u32 || width == 32u32 || width == 64u32
}

pub parent fn is_va_list_slot(read program: Program, read block: Block, read values: List<DataType>, slot: usize): bool {
    slot < values.len() && (is_pointer_like(program, values[slot]) || is_local_storage_slot(block, slot) || is_borrow_owned_slot(block, slot))
}

pub parent fn is_va_arg_type(read program: Program, ty: DataType): bool {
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

pub parent fn compatible_store_value(read program: Program, target_ty: DataType, val_ty: DataType): bool {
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
