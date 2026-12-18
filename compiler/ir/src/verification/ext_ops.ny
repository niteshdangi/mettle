import alloc.vec.{ List }
import nylon_foundation.{ Span }
import nylon_types.{ CopyPayload, DataType, EnumId, Pointee, PointerAccess, ProductId, Scalar }
import super.super.{ Block, ExtOp, FunctionId, InvalidIr, Product, Program, Violation, enumeration, nominal_product, product }
import super.super.layout.{ verify_thin_pointer }
import super.operands.{ compatible_operand, lookup }
import super.pointer_types.{ backing_array_layout, compatible_store_value, ext6_dest_compatible, is_borrow_owned_slot, is_enum_place_value, is_fat_ptr_like, is_local_storage_slot, is_pointer_like, is_va_arg_type, is_va_list_slot, supported_atomic_scalar, verify_ext_decoded_type }

pub parent fn verify_ext_op(read program: Program, read block: Block, read values: List<DataType>, ext: ExtOp, span: Span): DataType throws InvalidIr {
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
    if k == 56u8 {
        if ext.flags != 0u8 { throw InvalidIr(Violation.Operand, span) }
        let prod_id = ProductId(ext.mod_idx, ext.type_idx)
        let present(item) = nominal_product(program, prod_id) else { throw InvalidIr(Violation.Product, span) }
        if ext.a >= values.len() || ext.c >= item.fields.len() ||
            !values[ext.a].is(program.types.place(Pointee.Product(prod_id), PointerAccess.Mut)) ||
            program.types.optional_payload_of(item.fields[ext.c]).is_none() {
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
    if k == 91u8 {
        if ext.flags < 1u8 || ext.flags > 5u8 || ext.a >= values.len() || ext.b >= values.len() || ext.c >= values.len() {
            throw InvalidIr(Violation.Operand, span)
        }
        let present(sc) = program.types.read_atomic_of(values[ext.a]) else { throw InvalidIr(Violation.Operand, span) }
        if !program.types.is_ordering(values[ext.c]) { throw InvalidIr(Violation.Operand, span) }
        let pointer = program.types.thin_pointer(nylon_types.ThinPointer(nylon_types.PointerAccess.Mut, Pointee.Scalar(sc)))
        if ext.flags <= 2u8 && !values[ext.b].is(pointer) { throw InvalidIr(Violation.Operand, span) }
        if ext.flags > 2u8 && !values[ext.b].is_scalar(Scalar.Usize) { throw InvalidIr(Violation.Operand, span) }
        if ext.flags == 1u8 { return DataType.from_scalar(Scalar.Unit) }
        return pointer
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
pub parent fn verify_view_parameter(read program: Program, ty: DataType, span: Span): bool throws InvalidIr {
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
pub parent fn product_view(read program: Program, ty: DataType): ProductId? {
    if let present((id, _)) = program.types.product_place(ty) { return present(id) }
    if let present(pointer) = program.types.pointer_of(ty), let Pointee.Product(id) = pointer.pointee { return present(id) }
    none
}
