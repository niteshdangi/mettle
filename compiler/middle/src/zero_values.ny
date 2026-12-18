import alloc.vec.{ List, with_capacity }
import nylon_foundation.{ Span }
import nylon_frontend.{ CheckedModule }
import nylon_ir.{ ExtOp, Operation }
import nylon_types.{ DataType, Pointee, PointerAccess, Scalar, SliceBacking, SliceElement }
import super.unions.{ is_union, union_backing }
import super.patterns.{ field_data_type }
import super.{ Builder, LoweringError, UnsupportedReason, Value }
import super.value_helpers.{ emit_zero_array_place, store_backing_array, store_builtin_scalar }

internal fn emit_zero_value<region r>(mut builder: Builder<region r>, read checked: List<CheckedModule>, ty: DataType, span: Span): Value throws LoweringError {
    if let present(pointer) = builder.types.pointer_of(ty) { builder.emit_value(Operation.NullPointer(pointer), ty, span); try builder.pop_value(span) } else if let present(scalar) = ty.scalar() {
        if scalar.is(Scalar.Unit) { builder.emit(Operation.Unit, Scalar.Unit, span) }
        else if scalar.is(Scalar.Bool) { builder.emit(Operation.Boolean(false), Scalar.Bool, span) }
        else if scalar.is_float() { builder.emit(Operation.Float(scalar, 0u64), scalar, span) }
        else { builder.emit(Operation.Integer(scalar, 0u128), scalar, span) }
        try builder.pop_value(span)
    } else if let present(id) = builder.types.enumeration_of(ty) {
        let enum_def = read checked[id.module_index].enumerations[id.index]
        if !enum_def.has_payloads {
            let first_tag = if enum_def.variants.is_empty() { 0u128 } else { enum_def.variants[0usize].discriminant_bits }
            builder.emit_value(Operation.EnumVariant(id, first_tag), ty, span)
        } else {
            let first_fields = read enum_def.variants[0usize].types
            var vargs = with_capacity<usize>(first_fields.len())
            for fty in first_fields.as_slice() {
                let zv = try emit_zero_value(mut builder, checked, fty, span)
                vargs.push(zv.slot)
            }
            builder.emit_value(Operation.ConstructVariant(id, 0usize, take vargs), ty, span)
        }
        try builder.pop_value(span)
    } else if let present(id) = builder.types.product_of(ty) {
        if is_union(builder.types, id) {
            let present(backing) = try union_backing(mut builder.types, checked, id, span) else { throw LoweringError.Inconsistent(span) }
            if backing.is_scalar(Scalar.Unit) {
                builder.emit_value(Operation.Construct(id, List<usize>()), ty, span)
            } else {
                let zero = try emit_zero_value(mut builder, checked, backing, span)
                builder.emit_value(Operation.Construct(id, alloc.vec.from_array([zero.slot])), ty, span)
            }
            return try builder.pop_value(span)
        }
        let fields = read checked[id.module_index].products[id.index].fields
        var args = with_capacity<usize>(fields.len())
        for field in fields.as_slice() {
            let ft = try field_data_type(mut builder.types, field.field_type, span)
            let v = try emit_zero_value(mut builder, checked, ft, span)
            args.push(v.slot)
        }
        builder.emit_value(Operation.Construct(id, take args), ty, span)
        try builder.pop_value(span)
    } else if let present(access) = builder.types.byte_slice_pointer_of(ty) {
        let static_bytes = builder.types.tracked_slice(SliceElement.Byte, SliceBacking.Static)
        builder.emit_value(Operation.StaticView(List<u8>(), false), static_bytes, span)
        let sv = try builder.pop_value(span)
        builder.emit_value(Operation.ByteSliceToRaw(access, sv.slot), ty, span)
        try builder.pop_value(span)
    } else if builder.types.callable_of(ty).is_present() {
        let ptr_ty = nylon_types.ThinPointer(nylon_types.PointerAccess.Read, Pointee.Scalar(Scalar.U8))
        let ptr_dt = builder.types.thin_pointer(ptr_ty)
        builder.emit_value(Operation.NullPointer(ptr_ty), ptr_dt, span)
        let np = try builder.pop_value(span)
        builder.emit_value(Operation.Ext(ExtOp.make(3u8, ty, np.slot)), ty, span)
        try builder.pop_value(span)
    } else if is_opaque_without_zero(mut builder.types, ty) {
        throw LoweringError.Unsupported(span, UnsupportedReason.ZeroValueType)
    } else if let present(payload) = builder.types.optional_payload_of(ty) {
        builder.emit_value(Operation.ConstructOptional(payload, none), ty, span)
        try builder.pop_value(span)
    } else if let present(arr) = builder.types.array_of(ty) {
        let elem = try emit_zero_value(mut builder, checked, DataType.from_scalar(arr.element), span)
        builder.emit_value(Operation.RepeatArray(arr, elem.slot), ty, span)
        try builder.pop_value(span)
    } else if let present(outcome) = builder.types.outcome_of(ty) {
        let ok_ty = builder.types.effect_value_type(outcome.ok)
        let ok_v = try emit_zero_value(mut builder, checked, ok_ty, span)
        builder.emit_value(Operation.ConstructOutcome(outcome, false, ok_v.slot), ty, span)
        try builder.pop_value(span)
    } else if let present((elem, backing)) = builder.types.tracked_slice_of(ty) {
        let is_plain_bytes = match (elem, backing) {
            (SliceElement.Byte, SliceBacking.Static) | (SliceElement.Byte, SliceBacking.Anonymous) => true,
            _ => false,
        }
        if is_plain_bytes {
            let static_bytes = builder.types.tracked_slice(SliceElement.Byte, SliceBacking.Static)
            builder.emit_value(Operation.StaticView(List<u8>(), false), static_bytes, span)
            try builder.pop_value(span)
        } else {
            let null_pt = nylon_types.ThinPointer(nylon_types.PointerAccess.Read, Pointee.Scalar(Scalar.U8))
            let null_dt = builder.types.thin_pointer(null_pt)
            builder.emit_value(Operation.NullPointer(null_pt), null_dt, span)
            let p = try builder.pop_value(span)
            builder.emit(Operation.Integer(Scalar.Usize, 0u128), Scalar.Usize, span)
            let z = try builder.pop_value(span)
            builder.emit_value(Operation.Ext(ExtOp.make(8u8, ty, p.slot, z.slot)), ty, span)
            try builder.pop_value(span)
        }
    } else if let present(backing) = builder.types.text_backing_of(ty) {
        match backing {
            SliceBacking.Static | SliceBacking.Anonymous => {
                let static_text = builder.types.text_data(SliceBacking.Static)
                builder.emit_value(Operation.StaticView(List<u8>(), true), static_text, span)
                try builder.pop_value(span)
            },
            _ => { throw LoweringError.Unsupported(span, UnsupportedReason.ZeroValueType) },
        }
    } else if is_mutable_view_without_zero(mut builder.types, ty) {
        throw LoweringError.Unsupported(span, UnsupportedReason.ZeroValueType)
    } else if let present((id, _)) = builder.types.region_product_of(ty) {
        let fields = read checked[id.module_index].products[id.index].fields
        var args = with_capacity<usize>(fields.len())
        for field in fields.as_slice() {
            let ft = try field_data_type(mut builder.types, field.field_type, span)
            let v = try emit_zero_value(mut builder, checked, ft, span)
            args.push(v.slot)
        }
        builder.emit_value(Operation.Construct(id, take args), ty, span)
        try builder.pop_value(span)
    } else { match ty {
        DataType.Store(id) => {
            if checked.is_empty() || !builder.types.contains(id) { throw LoweringError.Inconsistent(span) }
            if let present(sc) = store_builtin_scalar(id) {
                let zv = try emit_zero_value(mut builder, checked, DataType.from_scalar(sc), span)
                builder.emit_value(Operation.Ext(ExtOp.make(3u8, ty, zv.slot)), ty, span)
                return try builder.pop_value(span)
            }
            if builder.types.is_pointer(id) || builder.types.is_callable_entry(id) {
                let ptr_ty = nylon_types.ThinPointer(nylon_types.PointerAccess.Read, Pointee.Scalar(Scalar.U8))
                let ptr_dt = builder.types.thin_pointer(ptr_ty)
                builder.emit_value(Operation.NullPointer(ptr_ty), ptr_dt, span)
                let np = try builder.pop_value(span)
                builder.emit_value(Operation.Ext(ExtOp.make(3u8, ty, np.slot)), ty, span)
                return try builder.pop_value(span)
            }
            if builder.types.is_slice(id) {
                let null_pt = nylon_types.ThinPointer(nylon_types.PointerAccess.Read, Pointee.Scalar(Scalar.U8))
                let null_dt = builder.types.thin_pointer(null_pt)
                builder.emit_value(Operation.NullPointer(null_pt), null_dt, span)
                let p = try builder.pop_value(span)
                builder.emit(Operation.Integer(Scalar.Usize, 0u128), Scalar.Usize, span)
                let z = try builder.pop_value(span)
                builder.emit_value(Operation.Ext(ExtOp.make(8u8, ty, p.slot, z.slot)), ty, span)
                return try builder.pop_value(span)
            }
            let present(lay) = nylon_types.store.layout.object_layout(builder.types, id) else { throw LoweringError.Unsupported(span, UnsupportedReason.LayoutUnavailable) }
            if lay.size == 0u64 {
                builder.emit(Operation.Unit, Scalar.Unit, span)
                let u = try builder.pop_value(span)
                builder.emit_value(Operation.Ext(ExtOp.make(3u8, ty, u.slot)), ty, span)
                return try builder.pop_value(span)
            }
            let arr = store_backing_array(lay.size, lay.alignment)
            let place = try emit_zero_array_place(mut builder, arr, span)
            builder.emit_value(Operation.Ext(ExtOp.make(5u8, ty, place.slot)), ty, span)
            try builder.pop_value(span)
        }
    } }
}

// Types that have no zero value because their representation is opaque to the compiler.
pub parent fn is_opaque_without_zero(mut types: nylon_types.TypeStore, ty: DataType): bool {
    types.read_atomic_of(ty).is_present() || types.is_ordering(ty) || types.erased_of(ty).is_present() ||
        types.read_byte_product_of(ty).is_present() || types.optional_cell_of(ty).is_present() || types.is_raw_byte_pointer(ty)
}

// Mutable byte views cannot be zero-filled: a zero view would alias nothing writable.
pub parent fn is_mutable_view_without_zero(mut types: nylon_types.TypeStore, ty: DataType): bool {
    types.mutable_bytes_of(ty).is_present() || types.exclusive_byte_descriptor_of(ty).is_present()
}

// Owned values whose place cannot be borrowed by `BorrowOwned`: products, enums, callables,
// erased values and the byte-view descriptors all need their own projection instead.
pub parent fn is_unborrowable_owner(mut types: nylon_types.TypeStore, ty: DataType): bool {
    types.product_of(ty).is_present() || types.enumeration_of(ty).is_present() || types.callable_of(ty).is_present() ||
        types.erased_of(ty).is_present() || types.read_byte_product_of(ty).is_present() || types.optional_cell_of(ty).is_present() ||
        types.is_raw_byte_pointer(ty) || types.text_backing_of(ty).is_present() || types.mutable_bytes_of(ty).is_present() ||
        types.tracked_slice_of(ty).is_present() || types.exclusive_byte_descriptor_of(ty).is_present()
}
