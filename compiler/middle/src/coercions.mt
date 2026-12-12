import alloc.vec.{ List, with_capacity }
import mettle_foundation.{ Span }
import mettle_frontend.{ CheckedModule, SourceModule, source_file }
import mettle_ir.{ Edge, ExtOp, Instruction, Operation, Terminator }
import mettle_syntax.{ NodeKind }
import mettle_types.{ CopyPayload, DataType, FieldType, Pointee, PointerAccess, ProductId, Scalar, SliceBacking, SliceElement, TypeId }
import mettle_frontend as frontend
import super.{ Builder, LoweringError, Value, emit_zero_value, owns_value, store_builtin_scalar, unwrap_byte_list_chain }
import super.patterns.{ field_data_type }

fn is_known_empty_optional<region r>(read builder: Builder<region r>, slot: usize): bool {
    let block = read builder.blocks[builder.current]
    let params = block.parameters.len()
    if slot < params { return false }
    let idx = slot - params
    if idx >= block.instructions.len() { return false }
    match read block.instructions[idx].operation {
        Operation.ConstructOptional(_, none) => true,
        Operation.Project(_, member, base) => {
            if base < params { return false }
            let bidx = base - params
            if bidx >= block.instructions.len() { return false }
            match read block.instructions[bidx].operation {
                Operation.Construct(_, args) => {
                    if member < args.len() {
                        let arg_slot = args[member]
                        if arg_slot >= params {
                            let aidx = arg_slot - params
                            if aidx < block.instructions.len(),
                                let Operation.ConstructOptional(_, none) = block.instructions[aidx].operation {
                                return true
                            }
                        }
                    }
                },
                _ => {}
            }
            false
        },
        _ => false
    }
}

fn emit_null_byte_slice_pointer<region r>(mut builder: Builder<region r>, acc: PointerAccess, expected: DataType, span: Span): Value throws LoweringError {
    let ptr_ty = mettle_types.ThinPointer(acc, Pointee.Scalar(Scalar.U8))
    builder.emit_value(Operation.NullPointer(ptr_ty), builder.types.thin_pointer(ptr_ty), span)
    let null_p = try builder.pop_value(span)
    builder.emit(Operation.Integer(Scalar.Usize, 0u128), Scalar.Usize, span)
    let zero_l = try builder.pop_value(span)
    builder.emit_value(Operation.Ext(ExtOp.make(8u8, expected, null_p.slot, zero_l.slot)), expected, span)
    try builder.pop_value(span)
}

fn optional_usize_to_optional<region r>(mut builder: Builder<region r>, read checked: List<CheckedModule>, value: Value, ep: CopyPayload,
    expected: DataType, span: Span): Value throws LoweringError {
    if is_known_empty_optional(builder, value.slot) {
        builder.emit_value(Operation.ConstructOptional(ep, none), expected, span)
        return try builder.pop_value(span)
    }
    let joined = builder.continuation(present(expected), span, owns_value(checked, expected))
    let joined_root: usize? = if let present(rr) = builder.blocks[joined].result_root { rr.root } else { none }
    let matched = builder.continuation(present(DataType.from_scalar(Scalar.Usize)), span)
    let missed = builder.continuation(none, span)
    let taken = builder.edge(matched)
    let skipped = builder.edge(missed)
    builder.close(Terminator.SwitchOptional(CopyPayload.Scalar(Scalar.Usize), value.slot, take taken, take skipped))
    builder.enter(missed)
    builder.emit_value(Operation.ConstructOptional(ep, none), expected, span)
    let no_v = try builder.pop_value(span)
    if let present(root) = joined_root {
        builder.blocks[builder.current].instructions.push(Instruction(Operation.InitOwned(root, no_v.slot), span))
    }
    let jno = builder.edge(joined)
    builder.close(Terminator.Jump(take jno))
    builder.enter(matched)
    let inner = try builder.pop_value(span)
    let coerced = try coerce_value_to(mut builder, checked, inner, checked[0usize].types.copy_value_type(ep), span)
    let raw_coerced = try builder.take_value(coerced, span)
    builder.emit_value(Operation.ConstructOptional(ep, present(raw_coerced.slot)), expected, span)
    let yes_v = try builder.pop_value(span)
    if let present(root) = joined_root {
        builder.blocks[builder.current].instructions.push(Instruction(Operation.InitOwned(root, yes_v.slot), span))
    }
    let jyes = builder.edge(joined)
    builder.close(Terminator.Jump(take jyes))
    builder.enter(joined)
    try builder.pop_value(span)
}

fn product_has_byte_tail(read checked: List<CheckedModule>, p: ProductId): bool {
    let product = read checked[p.module_index].products[p.index]
    if !(product.layout.is_none() && product.fields.len() == 1usize) { return false }
    var cur_ft = product.fields[0usize].field_type
    var depth = 0usize
    while depth < 8usize {
        match cur_ft {
            FieldType.ByteTail => { return true },
            FieldType.Product(inner) => {
                let ip = read checked[inner.module_index].products[inner.index]
                if ip.fields.len() == 1usize { cur_ft = ip.fields[0usize].field_type; depth += 1usize }
                else { return false }
            },
            _ => { return false }
        }
    }
    false
}

fn optional_to_byte_slice_pointer<region r>(mut builder: Builder<region r>, read checked: List<CheckedModule>, value: Value, acc: PointerAccess,
    expected: DataType, span: Span): Value throws LoweringError {
    let DataType.Optional(payload) = value.value_type else { throw LoweringError.Inconsistent(span) }
    if value.root.is_none() && is_known_empty_optional(builder, value.slot) {
        return try emit_null_byte_slice_pointer(mut builder, acc, expected, span)
    }
    let pay_ty = checked[0usize].types.copy_value_type(payload)
    let joined = builder.continuation(present(expected), span)
    let missed = builder.continuation(none, span)
    if let present(src_root) = value.root {
        let dest = builder.new_root(pay_ty)
        let present(dest_root) = dest.root else { throw LoweringError.Inconsistent(span) }
        let matched = builder.continuation(none, span)
        let taken = builder.edge(matched)
        let skipped = builder.edge(missed)
        builder.close(Terminator.SwitchOwnedOptional(payload, src_root, dest_root, take taken, take skipped))
        builder.enter(missed)
        let _ = try emit_null_byte_slice_pointer(mut builder, acc, expected, span)
        let jno = builder.edge(joined)
        builder.close(Terminator.Jump(take jno))
        builder.enter(matched)
        let _ = dest
        throw LoweringError.Inconsistent(span)
    }
    let matched = builder.continuation(present(pay_ty), span)
    let taken = builder.edge(matched)
    let skipped = builder.edge(missed)
    builder.close(Terminator.SwitchOptional(payload, value.slot, take taken, take skipped))
    builder.enter(missed)
    let _ = try emit_null_byte_slice_pointer(mut builder, acc, expected, span)
    let jno = builder.edge(joined)
    builder.close(Terminator.Jump(take jno))
    builder.enter(matched)
    let inner = try builder.pop_value(span)
    if inner.value_type.is_byte_view() || (if let DataType.MutableBytes(_) = inner.value_type { true } else { false }) {
        builder.emit_value(Operation.ByteSliceToRaw(acc, inner.slot), expected, span)
    } else if inner.value_type.is_text() {
        builder.emit_value(Operation.TextBytes(inner.slot), DataType.TrackedSlice(SliceElement.Byte, SliceBacking.Anonymous), span)
        let bv = try builder.pop_value(span)
        builder.emit_value(Operation.ByteSliceToRaw(acc, bv.slot), expected, span)
    } else if let present(src_bp) = checked[0usize].types.read_byte_product_of(inner.value_type) {
        builder.emit_value(Operation.ProjectByteTail(src_bp, inner.slot), DataType.TrackedSlice(SliceElement.Byte, SliceBacking.Anonymous), span)
        let bv = try builder.pop_value(span)
        builder.emit_value(Operation.ByteSliceToRaw(acc, bv.slot), expected, span)
    } else if let present(p) = checked[0usize].types.product_or_place(inner.value_type) {
        let is_pl = checked[0usize].types.product_of(inner.value_type).is_none()
        if product_has_byte_tail(checked, p) {
            builder.emit_value(Operation.ProjectByteTail(p, inner.slot), DataType.TrackedSlice(SliceElement.Byte, SliceBacking.Anonymous), span)
            let bv = try builder.pop_value(span)
            builder.emit_value(Operation.ByteSliceToRaw(acc, bv.slot), expected, span)
        } else if let present(chain) = unwrap_byte_list_chain(checked, p) {
            var cur_v = if is_pl { inner } else {
                try builder.address(inner, span)
                try builder.pop_value(span)
            }
            var ci = 0usize
            while ci + 1usize < chain.len() {
                let outer = chain[ci]
                let inner_p = chain[ci + 1usize]
                builder.emit_value(Operation.ProjectStorage(outer, 0usize, cur_v.slot), checked[0usize].types.place(Pointee.Product(inner_p), PointerAccess.Read), span)
                cur_v = try builder.pop_value(span)
                ci += 1usize
            }
            let list_p = chain[chain.len() - 1usize]
            let ptr_dt = try field_data_type(checked[0usize].types, checked[list_p.module_index].products[list_p.index].fields[0usize].field_type, span)
            builder.emit_value(Operation.LoadField(list_p, 0usize, cur_v.slot), ptr_dt, span)
            let p_v = try builder.pop_value(span)
            builder.emit_value(Operation.LoadField(list_p, 1usize, cur_v.slot), DataType.from_scalar(Scalar.Usize), span)
            let l_v = try builder.pop_value(span)
            builder.emit_value(Operation.Ext(ExtOp.make(8u8, DataType.TrackedSlice(SliceElement.Byte, SliceBacking.Anonymous), p_v.slot, l_v.slot)), DataType.TrackedSlice(SliceElement.Byte, SliceBacking.Anonymous), span)
            let b_v = try builder.pop_value(span)
            builder.emit_value(Operation.ByteSliceToRaw(acc, b_v.slot), expected, span)
        } else if !is_pl {
            let pfields = read checked[p.module_index].products[p.index].fields
            if pfields.len() == 2usize,
                let present(fp0) = checked[0usize].types.field_pointer_of(pfields[0usize].field_type),
                let Pointee.Scalar(Scalar.U8) = fp0.pointee,
                let FieldType.Scalar(Scalar.Usize) = pfields[1usize].field_type {
                let ptr_dt = try field_data_type(checked[0usize].types, pfields[0usize].field_type, span)
                builder.emit_value(Operation.Project(p, 0usize, inner.slot), ptr_dt, span)
                let pv = try builder.pop_value(span)
                builder.emit_value(Operation.Project(p, 1usize, inner.slot), DataType.from_scalar(Scalar.Usize), span)
                let lv = try builder.pop_value(span)
                builder.emit_value(Operation.Ext(ExtOp.make(8u8, DataType.TrackedSlice(SliceElement.Byte, SliceBacking.Anonymous), pv.slot, lv.slot)), DataType.TrackedSlice(SliceElement.Byte, SliceBacking.Anonymous), span)
                let bv = try builder.pop_value(span)
                builder.emit_value(Operation.ByteSliceToRaw(acc, bv.slot), expected, span)
            } else {
                throw LoweringError.Inconsistent(span)
            }
        } else {
            throw LoweringError.Inconsistent(span)
        }
    } else {
        throw LoweringError.Inconsistent(span)
    }
    let _ = try builder.pop_value(span)
    let jyes = builder.edge(joined)
    builder.close(Terminator.Jump(take jyes))
    builder.enter(joined)
    try builder.pop_value(span)
}

// Whether `actual` coerces to a place `expected` over `pointee` with `access`.
fn compatible_place_coercion(read types: mettle_types.TypeStore, pointee: Pointee, access: PointerAccess, actual: DataType): bool {
    let pointer = types.pointer_of(actual)
    let place = types.place_of(actual)
    match pointee {
        Pointee.Product(ep) => {
            if let present(pt) = pointer { return if let Pointee.Product(ap) = pt.pointee { ep.is(ap) } else { false } }
            if let present(ap) = types.read_byte_product_of(actual) { return ep.is(ap) }
            if let present((ap, actual_access)) = types.product_place(actual) {
                return ep.is(ap) && (if let PointerAccess.Mut = access { if let PointerAccess.Read = actual_access { true } else { false } } else { true })
            }
            if let PointerAccess.Read = access {
                if let present(ap) = types.product_of(actual) { return ep.is(ap) }
                if let DataType.RegionProduct(ap, _) = actual { return ep.is(ap) }
            }
            false
        },
        Pointee.Array(ea) => {
            if let PointerAccess.Read = access { return false }
            if let present((aa, actual_access)) = types.array_place(actual), let PointerAccess.Read = actual_access { return ea.is(aa) }
            false
        },
        Pointee.Scalar(es) => {
            if let present(pt) = pointer { return pt.is_scalar_pointee(es) }
            let present((as_, actual_access)) = types.scalar_place(actual) else { return false }
            es.is(as_) && match access {
                PointerAccess.Read => if let PointerAccess.Mut = actual_access { true } else { false },
                PointerAccess.Mut => if let PointerAccess.Read = actual_access { true } else { false }
            }
        },
        Pointee.Enumeration(ee) => {
            if let PointerAccess.Mut = access { return false }
            if let present(pt) = pointer { return if let Pointee.Enumeration(ae) = pt.pointee { ee.is(ae) } else { false } }
            if place.is_present() { return false }
            if let present(ae) = types.enumeration_of(actual) { ee.is(ae) } else { false }
        },
        _ => false
    }
}

fn is_compatible_coercion(read types: mettle_types.TypeStore, expected: DataType, actual: DataType): bool {
    if expected.accepts(actual) { return true }
    if types.is_read_place(expected), let present(stored) = types.stored_type(actual),
        let present(read_place) = types.as_read_place(stored), read_place.is(expected) { return true }
    if types.is_thin_pointer(expected) {
        return types.is_thin_pointer(actual) || (if let present((pointee, access)) = types.place_of(actual) {
            match pointee {
                Pointee.Product(_) | Pointee.Scalar(_) | Pointee.Array(_) => true,
                Pointee.Enumeration(_) => if let PointerAccess.Read = access { true } else { false },
                _ => false
            }
        } else if types.optional_cell_of(actual).is_present() { true } else { false })
    }
    if let present((pointee, access)) = types.place_of(expected) {
        return compatible_place_coercion(types, pointee, access, actual)
    }
    if let present(ee) = types.enumeration_of(expected) {
        return if let present(ae) = types.read_enumeration_place(actual) { ee.is(ae) } else { false }
    }
    if let present(ep) = types.product_of(expected) {
        return if let present((ap, _)) = types.product_place(actual) { ep.is(ap) }
            else if let present(ap) = types.read_byte_product_of(actual) { ep.is(ap) }
            else if let DataType.RegionProduct(ap, _) = actual { ep.is(ap) } else { false }
    }
    let array_place = types.array_place(actual)
    if let present(exp_access) = types.byte_slice_pointer_of(expected) {
        return match exp_access {
            PointerAccess.Read =>
                actual.is_byte_view() || actual.is_text() || actual.slice().is_present() || types.is_receiver_borrow(actual) || types.stored_type(actual).is_present() ||
                types.is_thin_pointer(actual) || types.byte_slice_pointer_of(actual).is_present() || (if let DataType.MutableBytes(_) = actual { true } else { false }),
            PointerAccess.Mut =>
                (if let present((_, access)) = array_place, let PointerAccess.Mut = access { true }
                else if types.mut_product_place(actual).is_present() { true }
                else if let DataType.MutableBytes(_) = actual { true }
                else if let present(PointerAccess.Mut) = types.byte_slice_pointer_of(actual) { true } else { false })
        }
    }
    if let present(ep) = types.read_byte_product_of(expected) {
        return (if let present(ap) = types.product_or_place(actual) { ep.is(ap) }
            else if let DataType.RegionProduct(ap, _) = actual { ep.is(ap) } else { false })
    }
    match expected {
        DataType.MutableBytes(_) =>
            (if let present((_, access)) = array_place, let PointerAccess.Mut = access { true }
            else if types.mut_product_place(actual).is_present() { true }
            else if let DataType.MutableBytes(_) = actual { true }
            else if let present(PointerAccess.Mut) = types.byte_slice_pointer_of(actual) { true } else { false }),
        DataType.TrackedSlice(SliceElement.Byte, SliceBacking.Static) => false,
        DataType.TrackedSlice(SliceElement.Byte, _) =>
            actual.is_byte_view() || (if let present(arr) = types.array_or_place(actual) { arr.element.is(Scalar.U8) } else { false }) ||
            types.byte_slice_pointer_of(actual).is_present() || match actual {
                DataType.MutableBytes(_) | DataType.TrackedSlice(SliceElement.Scalar(Scalar.U8), _) => true,
                _ => false
            },
        DataType.TrackedSlice(SliceElement.Product(ep), SliceBacking.Anonymous) =>
            if types.byte_slice_pointer_of(actual).is_present() { true } else { match actual {
                DataType.TrackedSlice(SliceElement.Product(ap), _) => ep.is(ap),
                _ => false
            } },
        DataType.TrackedSlice(el, _) =>
            (if let present(arr) = types.array_or_place(actual) { types.slice_element_value_type(el).is_scalar(arr.element) } else { false }) ||
            types.byte_slice_pointer_of(actual).is_present() || match actual {
                DataType.TrackedSlice(al, _) => el.is(al) || types.slice_element_value_type(el).is(types.slice_element_value_type(al)),
                DataType.MutableBytes(_) => types.slice_element_value_type(el).is_scalar(Scalar.U8),
                _ => false
            },
        DataType.Array(ea) => if let present((aa, _)) = array_place { ea.is(aa) } else { false },
        DataType.Optional(CopyPayload.Product(ep)) =>
            if let present((ap, _)) = types.optional_cell_of(actual) { ep.is(ap) }
            else { match actual {
                DataType.Optional(CopyPayload.ReadProduct(ap)) => ep.is(ap),
                _ => false
            } },
        DataType.Optional(CopyPayload.ReadProduct(ep)) =>
            (if let DataType.Optional(CopyPayload.Product(ap)) = actual { ep.is(ap) } else { false }),
        DataType.Optional(CopyPayload.Enumeration(ee)) =>
            (if let DataType.Optional(CopyPayload.ReadEnumeration(ae)) = actual { ee.is(ae) } else { false }),
        DataType.Optional(CopyPayload.ReadEnumeration(ee)) =>
            (if let DataType.Optional(CopyPayload.Enumeration(ae)) = actual { ee.is(ae) } else { false }),
        _ => false
    }
}

pub parent fn coerce_call_arg<region r>(mut builder: Builder<region r>, read checked: List<CheckedModule>, value: Value, pty: DataType,
    site: u32, span: Span, mut temp_forget_roots: List<usize>): Value? throws LoweringError {
    if value.value_type.is(pty) { return none }
    if let present(_) = checked[0usize].types.pointer_of(pty), let present(_) = checked[0usize].types.pointer_of(value.value_type) {
        builder.emit_value(Operation.Ext(ExtOp.make(3u8, pty, value.slot)), pty, span)
        return present(try builder.pop_value(span))
    }
    if let DataType.Optional(ep) = pty,
        let DataType.Optional(CopyPayload.Scalar(Scalar.Usize)) = value.value_type,
        value.root.is_none(), !checked[0usize].types.copy_value_type(ep).is(DataType.from_scalar(Scalar.Usize)) {
        return present(try optional_usize_to_optional(mut builder, checked, value, ep, pty, span))
    }
    if let present(ep) = checked[0usize].types.product_of(pty), let present(ap) = checked[0usize].types.product_of(value.value_type), !ep.is(ap) {
        let efields = read checked[ep.module_index].products[ep.index].fields
        let afields = read checked[ap.module_index].products[ap.index].fields
        if efields.len() == afields.len() {
            let raw = try builder.take_value(value, span)
            var parts = with_capacity<usize>(efields.len())
            for fi in 0usize..efields.len() {
                let fdt = try field_data_type(checked[0usize].types, afields[fi].field_type, span)
                builder.emit_value(Operation.Project(ap, fi, raw.slot), fdt, span)
                let pv = try builder.pop_value(span)
                let efdt = try field_data_type(checked[0usize].types, efields[fi].field_type, span)
                if !pv.value_type.is(efdt) {
                    if let present(c) = try coerce_call_arg(mut builder, checked, pv, efdt, site, span, mut temp_forget_roots) {
                        parts.push(c.slot)
                    } else if efdt.accepts(pv.value_type) {
                        parts.push(pv.slot)
                    } else {
                        let c = try coerce_value_to(mut builder, checked, pv, efdt, span)
                        parts.push(c.slot)
                    }
                } else {
                    parts.push(pv.slot)
                }
            }
            builder.emit_value(Operation.Construct(ep, take parts), pty, span)
            return present(try builder.pop_value(span))
        }
    }
    let scalar_arr = if let present((arr, _)) = checked[0usize].types.array_place(value.value_type) { present((arr, true)) } else { match value.value_type {
        DataType.Array(arr) => present((arr, false)),
        _ => none,
    } }
    if let present((arr, is_pl)) = scalar_arr, !arr.element.is(Scalar.U8),
        let DataType.TrackedSlice(SliceElement.Scalar(el), _) = pty, el.is(arr.element) {
        let addr = if is_pl { value } else {
            try builder.address(value, span)
            try builder.pop_value(span)
        }
        let ptr_ty = checked[0usize].types.thin_pointer(mettle_types.ThinPointer(mettle_types.PointerAccess.Read, Pointee.Scalar(arr.element)))
        builder.emit_value(Operation.Ext(ExtOp.make(3u8, ptr_ty, addr.slot)), ptr_ty, span)
        let pv = try builder.pop_value(span)
        builder.emit(Operation.Integer(Scalar.Usize, arr.count as u128), Scalar.Usize, span)
        let lv = try builder.pop_value(span)
        builder.emit_value(Operation.Ext(ExtOp.make(8u8, pty, pv.slot, lv.slot)), pty, span)
        return present(try builder.pop_value(span))
    }
    let is_byte_arr = if let present((arr, place_access)) = checked[0usize].types.array_place(value.value_type), let PointerAccess.Mut = place_access { if arr.element.is(Scalar.U8) { present((arr.count, true, true)) } else { none } } else if let present((arr, place_access)) = checked[0usize].types.array_place(value.value_type), let PointerAccess.Read = place_access { if arr.element.is(Scalar.U8) { present((arr.count, true, false)) } else { none } } else { match value.value_type {
        DataType.Array(arr) => if arr.element.is(Scalar.U8) { present((arr.count, false, false)) } else { none },
        _ => none,
    } }
    if let present((arr_len, is_place, arr_mut)) = is_byte_arr {
        let want_bytes = checked[0usize].types.byte_slice_pointer_of(pty).is_present() || match pty {
            DataType.TrackedSlice(SliceElement.Byte, SliceBacking.Anonymous) | DataType.MutableBytes(_) => true,
            _ => false
        }
        if want_bytes {
            let want_mut = (if let present(mettle_types.PointerAccess.Mut) = checked[0usize].types.byte_slice_pointer_of(pty) { true } else { false }) || match pty {
                DataType.MutableBytes(_) => true,
                _ => false
            }
            let addr = if is_place { value } else {
                try builder.address(value, span)
                try builder.pop_value(span)
            }
            let view_mut = want_mut && (!is_place || arr_mut)
            let view_ty = SliceBacking.Temporary(site).byte_view(view_mut)
            builder.emit_value(Operation.ByteArrayView(site, arr_len, addr.slot, view_mut, none), view_ty, span)
            let view_v = try builder.pop_value(span)
            if let present(acc) = checked[0usize].types.byte_slice_pointer_of(pty) {
                builder.emit_value(Operation.ByteSliceToRaw(acc, view_v.slot), pty, span)
                return present(try builder.pop_value(span))
            }
            return present(view_v)
        }
    }
    if checked[0usize].types.byte_slice_pointer_of(value.value_type).is_present() {
        if pty.is(DataType.TrackedSlice(SliceElement.Byte, SliceBacking.Anonymous)) || pty.is(DataType.TrackedSlice(SliceElement.Byte, SliceBacking.Static)) {
            builder.emit_value(Operation.RawToByteSlice(value.slot), DataType.TrackedSlice(SliceElement.Byte, SliceBacking.Anonymous), span)
            return present(try builder.pop_value(span))
        }
        if let DataType.MutableBytes(_) = pty {
            builder.emit_value(Operation.Ext(ExtOp.make(3u8, pty, value.slot)), pty, span)
            return present(try builder.pop_value(span))
        }
    }
    if let present(acc) = checked[0usize].types.byte_slice_pointer_of(pty) {
        if let DataType.Optional(CopyPayload.Scalar(Scalar.Usize)) = value.value_type, value.root.is_none() {
            return present(try optional_to_byte_slice_pointer(mut builder, checked, value, acc, pty, span))
        }
        if value.value_type.is_byte_view() || value.value_type.is_text() || (if let DataType.MutableBytes(_) = value.value_type { true } else { false }) {
            let src = if value.value_type.is_text() {
                builder.emit_value(Operation.TextBytes(value.slot), DataType.TrackedSlice(SliceElement.Byte, SliceBacking.Anonymous), span)
                try builder.pop_value(span)
            } else { value }
            builder.emit_value(Operation.ByteSliceToRaw(acc, src.slot), pty, span)
            return present(try builder.pop_value(span))
        }
        if let present(src_bp) = checked[0usize].types.read_byte_product_of(value.value_type) {
            builder.emit_value(Operation.ProjectByteTail(src_bp, value.slot), DataType.TrackedSlice(SliceElement.Byte, SliceBacking.Anonymous), span)
            let bv = try builder.pop_value(span)
            builder.emit_value(Operation.ByteSliceToRaw(acc, bv.slot), pty, span)
            return present(try builder.pop_value(span))
        }
        let prod_opt: (ProductId, bool)? = if let present((p, _)) = checked[0usize].types.product_place(value.value_type) { present((p, true)) } else if let present(p) = checked[0usize].types.product_of(value.value_type) { present((p, false)) } else { none }
        if let present((p, is_pl)) = prod_opt, let present(chain) = unwrap_byte_list_chain(checked, p) {
            var cur_v = if value.root.is_present() { try builder.read_value(value, span, false) }
                else if is_pl { value }
                else {
                    try builder.address(value, span)
                    try builder.pop_value(span)
                }
            var ci = 0usize
            while ci + 1usize < chain.len() {
                let outer = chain[ci]
                let inner = chain[ci + 1usize]
                builder.emit_value(Operation.ProjectStorage(outer, 0usize, cur_v.slot), checked[0usize].types.place(Pointee.Product(inner), PointerAccess.Read), span)
                cur_v = try builder.pop_value(span)
                ci += 1usize
            }
            let list_p = chain[chain.len() - 1usize]
            let ptr_dt = try field_data_type(checked[0usize].types, checked[list_p.module_index].products[list_p.index].fields[0usize].field_type, span)
            builder.emit_value(Operation.LoadField(list_p, 0usize, cur_v.slot), ptr_dt, span)
            let p_v = try builder.pop_value(span)
            builder.emit_value(Operation.LoadField(list_p, 1usize, cur_v.slot), DataType.from_scalar(Scalar.Usize), span)
            let l_v = try builder.pop_value(span)
            builder.emit_value(Operation.Ext(ExtOp.make(8u8, DataType.TrackedSlice(SliceElement.Byte, SliceBacking.Anonymous), p_v.slot, l_v.slot)), DataType.TrackedSlice(SliceElement.Byte, SliceBacking.Anonymous), span)
            let b_v = try builder.pop_value(span)
            builder.emit_value(Operation.ByteSliceToRaw(acc, b_v.slot), pty, span)
            return present(try builder.pop_value(span))
        }
    }
    if let present(bp) = checked[0usize].types.read_byte_product_of(pty) {
        if let present(pt) = checked[0usize].types.pointer_of(value.value_type), let Pointee.Product(pp) = pt.pointee, pp.is(bp) {
            builder.emit_value(Operation.Ext(ExtOp.make(5u8, pty, value.slot)), pty, span)
            return present(try builder.pop_value(span))
        }
        if let present((pp, _)) = checked[0usize].types.product_place(value.value_type), pp.is(bp) {
            builder.emit_value(Operation.Ext(ExtOp.make(3u8, pty, value.slot)), pty, span)
            return present(try builder.pop_value(span))
        }
        if value.value_type.is_text() {
            builder.emit_value(Operation.TextBytes(value.slot), DataType.TrackedSlice(SliceElement.Byte, SliceBacking.Anonymous), span)
            let bv = try builder.pop_value(span)
            builder.emit_value(Operation.Ext(ExtOp.make(3u8, pty, bv.slot)), pty, span)
            return present(try builder.pop_value(span))
        }
        if value.value_type.is_byte_view() || checked[0usize].types.byte_slice_pointer_of(value.value_type).is_present() {
            builder.emit_value(Operation.Ext(ExtOp.make(3u8, pty, value.slot)), pty, span)
            return present(try builder.pop_value(span))
        }
        let prod_opt: (ProductId, bool)? = if let present((p, _)) = checked[0usize].types.product_place(value.value_type) { present((p, true)) } else if let present(p) = checked[0usize].types.product_of(value.value_type) { present((p, false)) } else { none }
        if let present((p, is_pl)) = prod_opt, let present(chain) = unwrap_byte_list_chain(checked, p) {
            var cur_v = if value.root.is_present() { try builder.read_value(value, span, false) }
                else if is_pl { value }
                else {
                    try builder.address(value, span)
                    try builder.pop_value(span)
                }
            var ci = 0usize
            while ci + 1usize < chain.len() {
                let outer = chain[ci]
                let inner = chain[ci + 1usize]
                builder.emit_value(Operation.ProjectStorage(outer, 0usize, cur_v.slot), checked[0usize].types.place(Pointee.Product(inner), PointerAccess.Read), span)
                cur_v = try builder.pop_value(span)
                ci += 1usize
            }
            let list_p = chain[chain.len() - 1usize]
            let ptr_dt = try field_data_type(checked[0usize].types, checked[list_p.module_index].products[list_p.index].fields[0usize].field_type, span)
            builder.emit_value(Operation.LoadField(list_p, 0usize, cur_v.slot), ptr_dt, span)
            let p_v = try builder.pop_value(span)
            builder.emit_value(Operation.LoadField(list_p, 1usize, cur_v.slot), DataType.from_scalar(Scalar.Usize), span)
            let l_v = try builder.pop_value(span)
            builder.emit_value(Operation.Ext(ExtOp.make(8u8, DataType.TrackedSlice(SliceElement.Byte, SliceBacking.Anonymous), p_v.slot, l_v.slot)), DataType.TrackedSlice(SliceElement.Byte, SliceBacking.Anonymous), span)
            let b_v = try builder.pop_value(span)
            let rbp_ty = checked[0usize].types.read_byte_product(bp)
            builder.emit_value(Operation.Ext(ExtOp.make(3u8, rbp_ty, b_v.slot)), rbp_ty, span)
            return present(try builder.pop_value(span))
        }
    }
    if let present(src_bp) = checked[0usize].types.read_byte_product_of(value.value_type) {
        if pty.is_byte_view() {
            builder.emit_value(Operation.ProjectByteTail(src_bp, value.slot), DataType.TrackedSlice(SliceElement.Byte, SliceBacking.Anonymous), span)
            let bv = try builder.pop_value(span)
            if pty.is(DataType.TrackedSlice(SliceElement.Byte, SliceBacking.Anonymous)) { return present(bv) }
            builder.emit_value(Operation.Ext(ExtOp.make(3u8, pty, bv.slot)), pty, span)
            return present(try builder.pop_value(span))
        }
        if pty.is_text() {
            builder.emit_value(Operation.ProjectByteTail(src_bp, value.slot), DataType.TrackedSlice(SliceElement.Byte, SliceBacking.Anonymous), span)
            let bv = try builder.pop_value(span)
            builder.emit_value(Operation.Ext(ExtOp.make(3u8, pty, bv.slot)), pty, span)
            return present(try builder.pop_value(span))
        }
        if let present(dst_bp) = checked[0usize].types.read_byte_product_of(pty), !src_bp.is(dst_bp) {
            builder.emit_value(Operation.ProjectByteTail(src_bp, value.slot), DataType.TrackedSlice(SliceElement.Byte, SliceBacking.Anonymous), span)
            let bv = try builder.pop_value(span)
            builder.emit_value(Operation.Ext(ExtOp.make(3u8, pty, bv.slot)), pty, span)
            return present(try builder.pop_value(span))
        }
    }
    if value.value_type.is_text() && pty.is_byte_view() {
        builder.emit_value(Operation.TextBytes(value.slot), DataType.TrackedSlice(SliceElement.Byte, SliceBacking.Anonymous), span)
        let bv = try builder.pop_value(span)
        if pty.is(DataType.TrackedSlice(SliceElement.Byte, SliceBacking.Anonymous)) { return present(bv) }
        builder.emit_value(Operation.Ext(ExtOp.make(3u8, pty, bv.slot)), pty, span)
        return present(try builder.pop_value(span))
    }
    if value.value_type.is_byte_view() && pty.is_text() {
        builder.emit_value(Operation.Ext(ExtOp.make(3u8, pty, value.slot)), pty, span)
        return present(try builder.pop_value(span))
    }
    if pty.is_byte_view() || pty.is_text() || (if let DataType.MutableBytes(_) | DataType.TrackedSlice(_, _) = pty { !pty.is_borrowed_products() } else { false }) {
        let prod_opt: (ProductId, bool)? = if let present((p, _)) = checked[0usize].types.product_place(value.value_type) { present((p, true)) } else if let present(p) = checked[0usize].types.product_of(value.value_type) { present((p, false)) } else { none }
        if let present((p, is_pl)) = prod_opt {
            if let present(chain) = unwrap_byte_list_chain(checked, p) {
                var cur_v = if value.root.is_present() { try builder.read_value(value, span, false) }
                    else if is_pl { value }
                    else {
                        try builder.address(value, span)
                        try builder.pop_value(span)
                    }
                var ci = 0usize
                while ci + 1usize < chain.len() {
                    let outer = chain[ci]
                    let inner = chain[ci + 1usize]
                    builder.emit_value(Operation.ProjectStorage(outer, 0usize, cur_v.slot), checked[0usize].types.place(Pointee.Product(inner), PointerAccess.Read), span)
                    cur_v = try builder.pop_value(span)
                    ci += 1usize
                }
                let list_p = chain[chain.len() - 1usize]
                let ptr_dt = try field_data_type(checked[0usize].types, checked[list_p.module_index].products[list_p.index].fields[0usize].field_type, span)
                builder.emit_value(Operation.LoadField(list_p, 0usize, cur_v.slot), ptr_dt, span)
                let p_v = try builder.pop_value(span)
                builder.emit_value(Operation.LoadField(list_p, 1usize, cur_v.slot), DataType.from_scalar(Scalar.Usize), span)
                let l_v = try builder.pop_value(span)
                builder.emit_value(Operation.Ext(ExtOp.make(8u8, pty, p_v.slot, l_v.slot)), pty, span)
                return present(try builder.pop_value(span))
            }
            throw LoweringError.Inconsistent(span)
        }
    }
    let raw_cell_val = if let DataType.Optional(CopyPayload.Product(prod)) = value.value_type,
        let DataType.Optional(CopyPayload.ReadProduct(dst_p)) = pty, prod.is(dst_p), value.root.is_present() {
        try builder.borrow_owned_optional(value, span)
        present(try builder.pop_value(span))
    } else if let present((_, acc)) = checked[0usize].types.optional_cell_of(value.value_type), let PointerAccess.Mut = acc {
        present(value)
    } else { none }
    if let present(cell_v) = raw_cell_val, let present((prod, acc)) = checked[0usize].types.optional_cell_of(cell_v.value_type), let PointerAccess.Mut = acc,
        let DataType.Optional(CopyPayload.ReadProduct(dst_p)) = pty, prod.is(dst_p) {
        let opt_ty = DataType.Optional(CopyPayload.ReadProduct(dst_p))
        builder.emit_value(Operation.Ext(ExtOp(26u8, 0u8, 1u8, Scalar.Unit, dst_p.module_index, dst_p.index, cell_v.slot, prod.module_index, prod.index)), opt_ty, span)
        return present(try builder.pop_value(span))
    }
    if let DataType.Optional(CopyPayload.Enumeration(src_e)) = value.value_type,
        let DataType.Optional(CopyPayload.ReadEnumeration(dst_e)) = pty, src_e.is(dst_e),
        let present(root) = value.root {
        builder.emit_value(Operation.BorrowOwned(root, false), value.value_type, span)
        let bv = try builder.pop_value(span)
        let opt_ty = DataType.Optional(CopyPayload.ReadEnumeration(dst_e))
        builder.emit_value(Operation.Ext(ExtOp(26u8, 1u8, 1u8, Scalar.Unit, dst_e.module_index, dst_e.index, bv.slot, src_e.module_index, src_e.index)), opt_ty, span)
        return present(try builder.pop_value(span))
    }
    if let present(pt) = checked[0usize].types.pointer_of(pty), let Pointee.Product(target_p) = pt.pointee {
        if let present(src_p) = checked[0usize].types.read_byte_product_of(value.value_type), src_p.is(target_p) {
            builder.emit_value(Operation.LocalStorage(checked[0usize].types.product_data(src_p), value.slot), checked[0usize].types.place(Pointee.Product(src_p), PointerAccess.Mut), span)
            let addr = try builder.pop_value(span)
            builder.emit_value(Operation.Ext(ExtOp.make(3u8, pty, addr.slot)), pty, span)
            return present(try builder.pop_value(span))
        }
    }
    if let present((target_p, _)) = checked[0usize].types.product_place(pty) {
        if let present(src_p) = checked[0usize].types.read_byte_product_of(value.value_type), src_p.is(target_p) {
            if checked[0usize].types.is_read_place(pty) { return present(value) }
            builder.emit_value(Operation.LocalStorage(checked[0usize].types.product_data(src_p), value.slot), checked[0usize].types.place(Pointee.Product(src_p), PointerAccess.Mut), span)
            return present(try builder.pop_value(span))
        }
        if let present(pt) = checked[0usize].types.pointer_of(value.value_type), let Pointee.Product(ap) = pt.pointee, ap.is(target_p) {
            builder.emit_value(Operation.Ext(ExtOp.make(3u8, pty, value.slot)), pty, span)
            return present(try builder.pop_value(span))
        }
        if let DataType.RegionProduct(src_p, _) = value.value_type, src_p.is(target_p) {
            builder.emit_value(Operation.LocalStorage(checked[0usize].types.product_data(src_p), value.slot), checked[0usize].types.place(Pointee.Product(src_p), PointerAccess.Mut), span)
            return present(try builder.pop_value(span))
        }
        let src_info: (ProductId, bool)? = if let present((p, _)) = checked[0usize].types.product_place(value.value_type) { present((p, true)) } else if let present(p) = checked[0usize].types.product_of(value.value_type) { present((p, false)) } else { none }
        if let present((src_p, is_pl)) = src_info, !src_p.is(target_p) {
            let sfields = read checked[src_p.module_index].products[src_p.index].fields
            for fi in 0usize..sfields.len() {
                if let present(fpt) = checked[0usize].types.field_pointer_of(sfields[fi].field_type),
                    let Pointee.Product(fp) = fpt.pointee, fp.is(target_p) {
                    let cur_v = if value.root.is_present() { try builder.read_value(value, span, false) } else { value }
                    let ptr_dt = try field_data_type(checked[0usize].types, sfields[fi].field_type, span)
                    if is_pl || value.root.is_present() {
                        builder.emit_value(Operation.LoadField(src_p, fi, cur_v.slot), ptr_dt, span)
                    } else {
                        builder.emit_value(Operation.Project(src_p, fi, cur_v.slot), ptr_dt, span)
                    }
                    let pv = try builder.pop_value(span)
                    builder.emit_value(Operation.Ext(ExtOp.make(3u8, pty, pv.slot)), pty, span)
                    return present(try builder.pop_value(span))
                }
                if let FieldType.Product(fp) = sfields[fi].field_type, fp.is(target_p) {
                    let cur_v = if value.root.is_present() { try builder.read_value(value, span, !checked[0usize].types.is_read_place(pty)) }
                        else if is_pl { value }
                        else {
                            try builder.address(value, span)
                            try builder.pop_value(span)
                        }
                    builder.emit_value(Operation.ProjectStorage(src_p, fi, cur_v.slot), pty, span)
                    return present(try builder.pop_value(span))
                }
            }
        }
    }
    if pty.is_byte_view() || pty.is_text() {
        let prod_opt: (ProductId, bool)? = if let present((p, _)) = checked[0usize].types.product_place(value.value_type) { present((p, true)) } else if let present(p) = checked[0usize].types.product_of(value.value_type) { present((p, false)) } else { none }
        if let present((p, is_pl)) = prod_opt, let present(chain) = unwrap_byte_list_chain(checked, p) {
            var cur_v = if value.root.is_present() { try builder.read_value(value, span, false) }
                else if is_pl { value }
                else {
                    try builder.address(value, span)
                    try builder.pop_value(span)
                }
            var ci = 0usize
            while ci + 1usize < chain.len() {
                let outer = chain[ci]
                let inner = chain[ci + 1usize]
                builder.emit_value(Operation.ProjectStorage(outer, 0usize, cur_v.slot), checked[0usize].types.place(Pointee.Product(inner), PointerAccess.Read), span)
                cur_v = try builder.pop_value(span)
                ci += 1usize
            }
            let list_p = chain[chain.len() - 1usize]
            let ptr_dt = try field_data_type(checked[0usize].types, checked[list_p.module_index].products[list_p.index].fields[0usize].field_type, span)
            builder.emit_value(Operation.LoadField(list_p, 0usize, cur_v.slot), ptr_dt, span)
            let p_v = try builder.pop_value(span)
            builder.emit_value(Operation.LoadField(list_p, 1usize, cur_v.slot), DataType.from_scalar(Scalar.Usize), span)
            let l_v = try builder.pop_value(span)
            builder.emit_value(Operation.Ext(ExtOp.make(8u8, DataType.TrackedSlice(SliceElement.Byte, SliceBacking.Anonymous), p_v.slot, l_v.slot)), DataType.TrackedSlice(SliceElement.Byte, SliceBacking.Anonymous), span)
            let b_v = try builder.pop_value(span)
            if pty.is_text() || !b_v.value_type.is(pty) {
                builder.emit_value(Operation.Ext(ExtOp.make(3u8, pty, b_v.slot)), pty, span)
                return present(try builder.pop_value(span))
            }
            return present(b_v)
        }
    }
    if let present(str_id) = checked[0usize].types.read_product_place(pty),
        value.value_type.is_text() || value.value_type.is_byte_view(),
        let present(chain) = unwrap_byte_list_chain(checked, str_id) {
        let bv = if value.value_type.is_text() {
            builder.emit_value(Operation.TextBytes(value.slot), DataType.TrackedSlice(SliceElement.Byte, SliceBacking.Anonymous), span)
            try builder.pop_value(span)
        } else { value }
        let list_p = chain[chain.len() - 1usize]
        let list_fields = read checked[list_p.module_index].products[list_p.index].fields
        let ptr_dt = try field_data_type(checked[0usize].types, list_fields[0usize].field_type, span)
        let alloc_dt = try field_data_type(checked[0usize].types, list_fields[3usize].field_type, span)
        builder.emit_value(Operation.Ext(ExtOp.make(25u8, ptr_dt, bv.slot)), ptr_dt, span)
        let ptr_v = try builder.pop_value(span)
        builder.emit(Operation.SliceLength(bv.slot), Scalar.Usize, span)
        let len_v = try builder.pop_value(span)
        let alloc_v = try emit_zero_value(mut builder, checked, alloc_dt, span)
        builder.emit_value(Operation.Construct(list_p, alloc.vec.from_array([ptr_v.slot, len_v.slot, len_v.slot, alloc_v.slot])), checked[0usize].types.product_data(list_p), span)
        var cur = try builder.pop_value(span)
        var ci = chain.len() - 1usize
        while ci > 0usize {
            ci -= 1usize
            let outer = chain[ci]
            builder.emit_value(Operation.Construct(outer, alloc.vec.from_array([cur.slot])), checked[0usize].types.product_data(outer), span)
            cur = try builder.pop_value(span)
        }
        let root_v = builder.new_root(checked[0usize].types.product_data(str_id))
        let present(r_idx) = root_v.root else { throw LoweringError.Inconsistent(span) }
        builder.blocks[builder.current].instructions.push(Instruction(Operation.InitOwned(r_idx, cur.slot), span))
        temp_forget_roots.push(r_idx)
        let borrowed = try builder.read_value(root_v, span, false)
        return present(borrowed)
    }
    none
}

pub parent fn callee_param_names(read sources: List<SourceModule>, read checked: List<CheckedModule>, mod_idx: usize, fn_idx: usize): List<List<u8>> {
    let callee = read checked[mod_idx].functions[fn_idx]
    let src = source_file(sources, mod_idx)
    let decl = src.syntax.nodes[callee.declaration.index as usize]
    var raw_names = List<List<u8>>()
    for ci in decl.children.begin..decl.children.end {
        let ch = src.syntax.nodes[src.syntax.children[ci as usize].index as usize]
        if ch.kind.is(NodeKind.Parameters) {
            for pi in ch.children.begin..ch.children.end {
                let pnode = src.syntax.nodes[src.syntax.children[pi as usize].index as usize]
                if !pnode.kind.is(NodeKind.Parameter) { continue }
                var found = List<u8>()
                for ni in pnode.children.begin..pnode.children.end {
                    let nn = src.syntax.nodes[src.syntax.children[ni as usize].index as usize]
                    if nn.kind.is(NodeKind.Name) {
                        let sp = read src.bytes.as_slice()[nn.span.begin as usize..nn.span.end as usize]
                        found = sp.to_vec()
                        break
                    }
                }
                raw_names.push(take found)
            }
            break
        }
    }
    var names = List<List<u8>>()
    let prefix = if callee.parameters.len() > raw_names.len() { callee.parameters.len() - raw_names.len() } else { 0usize }
    for _ in 0usize..prefix { names.push(b"self".to_vec()) }
    for n in take raw_names { names.push(take n) }
    names
}

fn store_matches_data_type(read checked: List<CheckedModule>, id: TypeId, other: DataType): bool {
    if checked.is_empty() || !checked[0usize].types.contains(id) { return false }
    let store = read checked[0usize].types
    let dt = DataType.Store(id)
    if store.byte_slice_pointer_of(dt).is_present() || store.read_atomic_of(dt).is_present() || store.is_ordering(dt) ||
        store.callable_of(dt).is_present() || store.erased_of(dt).is_present() || store.read_byte_product_of(dt).is_present() ||
        store.optional_cell_of(dt).is_present() || store.is_raw_byte_pointer(dt) { return false }
    if let present(_) = checked[0usize].types.pointer_of(other) { store.is_pointer(id) } else { match other {
        DataType.Store(oid) => id.same(oid),
        DataType.TrackedSlice(el, _) => {
            if let present(eid) = store.slice_element(id) {
                match el {
                    SliceElement.Store(sel) => eid.same(sel),
                    SliceElement.Scalar(sc) => if let present(bsc) = store_builtin_scalar(eid) { bsc.is(sc) } else { false },
                    SliceElement.Byte => eid.same(TypeId.u8()),
                    _ => false
                }
            } else { false }
        },
        DataType.Optional(cp) => {
            if let present(pid) = store.optional_payload(id) {
                match cp {
                    CopyPayload.Store(sp) => pid.same(sp),
                    CopyPayload.Scalar(sc) => if let present(bsc) = store_builtin_scalar(pid) { bsc.is(sc) } else { false },
                    _ => false
                }
            } else { false }
        },
        _ => false,
    } }
}

pub parent fn coerce_value_to<region r>(mut builder: Builder<region r>, read checked: List<CheckedModule>, value: Value, raw_expected: DataType,
    span: Span): Value throws LoweringError {
    if value.value_type.is(raw_expected) { return value }
    let expected = if let present(coro) = builder.async_state.as_view(), raw_expected.is(builder.types.enumeration_data(coro.poll_enum)) {
        coro.body_result
    } else { raw_expected }
    if expected.accepts(value.value_type) { return value }
    if let DataType.Store(eid) = expected, store_matches_data_type(checked, eid, value.value_type) {
        builder.emit_value(Operation.Ext(ExtOp.make(3u8, expected, value.slot)), expected, span)
        return try builder.pop_value(span)
    }
    if let DataType.Store(aid) = value.value_type, store_matches_data_type(checked, aid, expected) {
        builder.emit_value(Operation.Ext(ExtOp.make(3u8, expected, value.slot)), expected, span)
        return try builder.pop_value(span)
    }
    if let DataType.Optional(ep) = expected,
        let DataType.Optional(CopyPayload.Scalar(Scalar.Usize)) = value.value_type,
        value.root.is_none(), !checked[0usize].types.copy_value_type(ep).is(DataType.from_scalar(Scalar.Usize)) {
        return try optional_usize_to_optional(mut builder, checked, value, ep, expected, span)
    }
    if let present(st) = checked[0usize].types.stored_type(value.value_type), st.is(expected), !owns_value(checked, expected) {
        return try builder.load(value, span)
    }
    if (checked[0usize].types.byte_slice_pointer_of(expected).is_present() || (if let DataType.MutableBytes(_) | DataType.TrackedSlice(_, _) = expected { true } else { false })) && !expected.is_plain_view() {
        if let present(ap) = checked[0usize].types.product_of(value.value_type), value.root.is_none() {
            let afields = read checked[ap.module_index].products[ap.index].fields
            if afields.len() == 2usize,
                checked[0usize].types.field_pointer_of(afields[0usize].field_type).is_present(),
                let FieldType.Scalar(Scalar.Usize) = afields[1usize].field_type {
                let ptr_dt = try field_data_type(checked[0usize].types, afields[0usize].field_type, span)
                builder.emit_value(Operation.Project(ap, 0usize, value.slot), ptr_dt, span)
                let pv = try builder.pop_value(span)
                builder.emit_value(Operation.Project(ap, 1usize, value.slot), DataType.from_scalar(Scalar.Usize), span)
                let lv = try builder.pop_value(span)
                builder.emit_value(Operation.Ext(ExtOp.make(8u8, expected, pv.slot, lv.slot)), expected, span)
                return try builder.pop_value(span)
            }
        }
    }
    if expected.is_byte_view() || expected.is_text() {
        if let present(ap) = checked[0usize].types.product_of(value.value_type), value.root.is_none() {
            let afields = read checked[ap.module_index].products[ap.index].fields
            if afields.len() == 2usize,
                checked[0usize].types.field_pointer_of(afields[0usize].field_type).is_present(),
                let FieldType.Scalar(Scalar.Usize) = afields[1usize].field_type {
                let ptr_dt = try field_data_type(checked[0usize].types, afields[0usize].field_type, span)
                builder.emit_value(Operation.Project(ap, 0usize, value.slot), ptr_dt, span)
                let pv = try builder.pop_value(span)
                builder.emit_value(Operation.Project(ap, 1usize, value.slot), DataType.from_scalar(Scalar.Usize), span)
                let lv = try builder.pop_value(span)
                builder.emit_value(Operation.Ext(ExtOp.make(8u8, expected, pv.slot, lv.slot)), expected, span)
                return try builder.pop_value(span)
            }
        }
    }
    if let present(acc) = checked[0usize].types.byte_slice_pointer_of(expected) {
        if let DataType.TrackedSlice(_, _) = value.value_type, !value.value_type.is_static_bytes(), !value.value_type.is(DataType.TrackedSlice(SliceElement.Byte, SliceBacking.Anonymous)) {
            builder.emit_value(Operation.Ext(ExtOp.make(3u8, expected, value.slot)), expected, span)
            return try builder.pop_value(span)
        }
        if value.value_type.is_byte_view() || (if let DataType.MutableBytes(_) = value.value_type { true } else { false }) {
            builder.emit_value(Operation.ByteSliceToRaw(acc, value.slot), expected, span)
            return try builder.pop_value(span)
        }
        if value.value_type.is_text() {
            builder.emit_value(Operation.TextBytes(value.slot), DataType.TrackedSlice(SliceElement.Byte, SliceBacking.Anonymous), span)
            let bv = try builder.pop_value(span)
            builder.emit_value(Operation.ByteSliceToRaw(acc, bv.slot), expected, span)
            return try builder.pop_value(span)
        }
        if let present(src_bp) = checked[0usize].types.read_byte_product_of(value.value_type) {
            builder.emit_value(Operation.ProjectByteTail(src_bp, value.slot), DataType.TrackedSlice(SliceElement.Byte, SliceBacking.Anonymous), span)
            let bv = try builder.pop_value(span)
            builder.emit_value(Operation.ByteSliceToRaw(acc, bv.slot), expected, span)
            return try builder.pop_value(span)
        }
        if let DataType.Optional(_) = value.value_type {
            return try optional_to_byte_slice_pointer(mut builder, checked, value, acc, expected, span)
        }
    }
    if let present(_) = checked[0usize].types.pointer_of(expected), let present(_) = checked[0usize].types.pointer_of(value.value_type), !value.value_type.is(expected) {
        builder.emit_value(Operation.Ext(ExtOp.make(3u8, expected, value.slot)), expected, span)
        return try builder.pop_value(span)
    }
    if let DataType.RegionProduct(ep, _) = expected {
        let same_p = if let present((ap, _)) = checked[0usize].types.product_place(value.value_type) { ep.is(ap) } else if let present(pt) = checked[0usize].types.pointer_of(value.value_type) { if let Pointee.Product(ap) = pt.pointee { ep.is(ap) } else { false } } else if let present(ap) = checked[0usize].types.product_of(value.value_type) { ep.is(ap) } else { false }
        if same_p {
            builder.emit_value(Operation.Ext(ExtOp.make(3u8, expected, value.slot)), expected, span)
            return try builder.pop_value(span)
        }
    }
    if let DataType.Optional(CopyPayload.ReadProduct(dst_p)) = expected,
        let present((src_p, acc)) = checked[0usize].types.optional_cell_of(value.value_type), let PointerAccess.Mut = acc, src_p.is(dst_p) {
        let opt_ty = DataType.Optional(CopyPayload.ReadProduct(dst_p))
        builder.emit_value(Operation.Ext(ExtOp(26u8, 0u8, 1u8, Scalar.Unit, dst_p.module_index, dst_p.index, value.slot, src_p.module_index, src_p.index)), opt_ty, span)
        return try builder.pop_value(span)
    }
    if let present((ep, _)) = checked[0usize].types.product_place(expected) {
        if value.value_type.is(checked[0usize].types.product_data(ep)) {
            if value.root.is_present() {
                return try builder.read_value(value, span, !checked[0usize].types.is_read_place(expected))
            }
            try builder.address(value, span)
            return try builder.pop_value(span)
        }
        if let present(pt) = checked[0usize].types.pointer_of(value.value_type), let Pointee.Product(ap) = pt.pointee, ap.is(ep) {
            builder.emit_value(Operation.Ext(ExtOp.make(3u8, expected, value.slot)), expected, span)
            return try builder.pop_value(span)
        }
        if let DataType.RegionProduct(ap, _) = value.value_type, ap.is(ep) {
            builder.emit_value(Operation.LocalStorage(checked[0usize].types.product_data(ap), value.slot), checked[0usize].types.place(Pointee.Product(ap), PointerAccess.Mut), span)
            return try builder.pop_value(span)
        }
    }
    if let present(ep) = checked[0usize].types.product_of(expected) {
        if let present(st) = checked[0usize].types.stored_type(value.value_type), st.is(expected), !owns_value(checked, expected) {
            return try builder.load(value, span)
        }
        if let present(ap) = checked[0usize].types.product_of(value.value_type), !ep.is(ap) {
            let efields = read checked[ep.module_index].products[ep.index].fields
            let afields = read checked[ap.module_index].products[ap.index].fields
            if efields.len() == afields.len() {
                let raw = try builder.take_value(value, span)
                var parts = with_capacity<usize>(efields.len())
                for fi in 0usize..efields.len() {
                    let fdt = try field_data_type(checked[0usize].types, afields[fi].field_type, span)
                    builder.emit_value(Operation.Project(ap, fi, raw.slot), fdt, span)
                    let pv = try builder.pop_value(span)
                    let efdt = try field_data_type(checked[0usize].types, efields[fi].field_type, span)
                    let coerced = try coerce_value_to(mut builder, checked, pv, efdt, span)
                    parts.push(coerced.slot)
                }
                builder.emit_value(Operation.Construct(ep, take parts), expected, span)
                if owns_value(checked, expected) { try builder.protect(expected, span) }
                return try builder.pop_value(span)
            }
        }
    }
    if let present(src_bp) = checked[0usize].types.read_byte_product_of(value.value_type) {
        if expected.is_byte_view() {
            builder.emit_value(Operation.ProjectByteTail(src_bp, value.slot), DataType.TrackedSlice(SliceElement.Byte, SliceBacking.Anonymous), span)
            let bv = try builder.pop_value(span)
            if expected.is(DataType.TrackedSlice(SliceElement.Byte, SliceBacking.Anonymous)) { return bv }
            builder.emit_value(Operation.Ext(ExtOp.make(3u8, expected, bv.slot)), expected, span)
            return try builder.pop_value(span)
        }
        if expected.is_text() || (if let present(dst_bp) = checked[0usize].types.read_byte_product_of(expected) { !src_bp.is(dst_bp) } else { false }) {
            builder.emit_value(Operation.ProjectByteTail(src_bp, value.slot), DataType.TrackedSlice(SliceElement.Byte, SliceBacking.Anonymous), span)
            let bv = try builder.pop_value(span)
            builder.emit_value(Operation.Ext(ExtOp.make(3u8, expected, bv.slot)), expected, span)
            return try builder.pop_value(span)
        }
    }
    if checked[0usize].types.read_byte_product_of(expected).is_present() {
        if value.value_type.is_text() {
            builder.emit_value(Operation.TextBytes(value.slot), DataType.TrackedSlice(SliceElement.Byte, SliceBacking.Anonymous), span)
            let bv = try builder.pop_value(span)
            builder.emit_value(Operation.Ext(ExtOp.make(3u8, expected, bv.slot)), expected, span)
            return try builder.pop_value(span)
        }
        if value.value_type.is_byte_view() || checked[0usize].types.byte_slice_pointer_of(value.value_type).is_present() {
            builder.emit_value(Operation.Ext(ExtOp.make(3u8, expected, value.slot)), expected, span)
            return try builder.pop_value(span)
        }
    }
    if value.value_type.is_text() && expected.is_byte_view() {
        builder.emit_value(Operation.TextBytes(value.slot), DataType.TrackedSlice(SliceElement.Byte, SliceBacking.Anonymous), span)
        let bv = try builder.pop_value(span)
        if expected.is(DataType.TrackedSlice(SliceElement.Byte, SliceBacking.Anonymous)) { return bv }
        builder.emit_value(Operation.Ext(ExtOp.make(3u8, expected, bv.slot)), expected, span)
        return try builder.pop_value(span)
    }
    if value.value_type.is_byte_view() && expected.is_text() {
        builder.emit_value(Operation.Ext(ExtOp.make(3u8, expected, value.slot)), expected, span)
        return try builder.pop_value(span)
    }
    if checked[0usize].types.byte_slice_pointer_of(value.value_type).is_present(), expected.is_byte_view() {
        builder.emit_value(Operation.RawToByteSlice(value.slot), DataType.TrackedSlice(SliceElement.Byte, SliceBacking.Anonymous), span)
        let bv = try builder.pop_value(span)
        if expected.is(DataType.TrackedSlice(SliceElement.Byte, SliceBacking.Anonymous)) { return bv }
        builder.emit_value(Operation.Ext(ExtOp.make(3u8, expected, bv.slot)), expected, span)
        return try builder.pop_value(span)
    }
    if is_compatible_coercion(checked[0usize].types, expected, value.value_type) { return value }
    throw LoweringError.Inconsistent(span)
}
