import alloc.vec.{ List, with_capacity }
import mettle_foundation.{ Span }
import mettle_frontend.{ CheckedModule, SourceModule, source_file }
import mettle_ir.{ Edge, ExtOp, Instruction, Operation, Terminator }
import mettle_syntax.{ NodeKind }
import mettle_types.{ CopyPayload, DataType, FieldType, Pointee, PointerAccess, ProductId, Scalar, SliceBacking, SliceElement, TypeId }
import mettle_frontend as frontend
import super.{ Builder, LoweringError, Value, emit_zero_value, owns_value, store_builtin_scalar, unwrap_byte_list_chain }
import super.patterns.{ field_data_type }
import super.places.cell_like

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
    let exp_owned = owns_value(checked, builder.types, expected)
    let joined = builder.continuation(present(expected), span, exp_owned)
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
    let ep_ty = builder.types.copy_value_type(ep)
    let coerced = try coerce_value_to(mut builder, checked, inner, ep_ty, span)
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

fn product_has_byte_tail(read types: mettle_types.TypeStore, read checked: List<CheckedModule>, p: ProductId): bool {
    let product = read checked[p.module_index].products[p.index]
    if !(product.layout.is_none() && product.fields.len() == 1usize) { return false }
    var cur_ft = product.fields[0usize].field_type
    var depth = 0usize
    while depth < 8usize {
        if types.is_byte_tail_field(cur_ft) { return true }
        let ftid = cur_ft.id()
        if let present(inner) = types.product_of(DataType.Store(ftid)) {
            let ip = read checked[inner.module_index].products[inner.index]
            if ip.fields.len() == 1usize { cur_ft = ip.fields[0usize].field_type; depth += 1usize }
            else { return false }
        } else { return false }
    }
    false
}

fn optional_to_byte_slice_pointer<region r>(mut builder: Builder<region r>, read checked: List<CheckedModule>, value: Value, acc: PointerAccess,
    expected: DataType, span: Span): Value throws LoweringError {
    let present(payload) = builder.types.optional_payload_of(value.value_type) else { throw LoweringError.Inconsistent(span) }
    if value.root.is_none() && is_known_empty_optional(builder, value.slot) {
        return try emit_null_byte_slice_pointer(mut builder, acc, expected, span)
    }
    let pay_ty = builder.types.copy_value_type(payload)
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
    let anon_bytes = builder.types.tracked_slice(SliceElement.Byte, SliceBacking.Anonymous)
    if builder.types.is_byte_view_data(inner.value_type) || builder.types.mutable_bytes_of(inner.value_type).is_present() {
        builder.emit_value(Operation.ByteSliceToRaw(acc, inner.slot), expected, span)
    } else if builder.types.is_text_data(inner.value_type) {
        builder.emit_value(Operation.TextBytes(inner.slot), anon_bytes, span)
        let bv = try builder.pop_value(span)
        builder.emit_value(Operation.ByteSliceToRaw(acc, bv.slot), expected, span)
    } else if let present(src_bp) = builder.types.read_byte_product_of(inner.value_type) {
        builder.emit_value(Operation.ProjectByteTail(src_bp, inner.slot), anon_bytes, span)
        let bv = try builder.pop_value(span)
        builder.emit_value(Operation.ByteSliceToRaw(acc, bv.slot), expected, span)
    } else if let present(p) = builder.types.product_or_place(inner.value_type) {
        let is_pl = builder.types.product_of(inner.value_type).is_none()
        if product_has_byte_tail(builder.types, checked, p) {
            builder.emit_value(Operation.ProjectByteTail(p, inner.slot), anon_bytes, span)
            let bv = try builder.pop_value(span)
            builder.emit_value(Operation.ByteSliceToRaw(acc, bv.slot), expected, span)
        } else if let present(chain) = unwrap_byte_list_chain(checked, builder.types, p) {
            var cur_v = if is_pl { inner } else {
                try builder.address(inner, span)
                try builder.pop_value(span)
            }
            var ci = 0usize
            while ci + 1usize < chain.len() {
                let outer = chain[ci]
                let inner_p = chain[ci + 1usize]
                builder.emit_value(Operation.ProjectStorage(outer, 0usize, cur_v.slot), builder.types.place(Pointee.Product(inner_p), PointerAccess.Read), span)
                cur_v = try builder.pop_value(span)
                ci += 1usize
            }
            let list_p = chain[chain.len() - 1usize]
            let ptr_dt = try field_data_type(mut builder.types, checked[list_p.module_index].products[list_p.index].fields[0usize].field_type, span)
            builder.emit_value(Operation.LoadField(list_p, 0usize, cur_v.slot), ptr_dt, span)
            let p_v = try builder.pop_value(span)
            builder.emit_value(Operation.LoadField(list_p, 1usize, cur_v.slot), DataType.from_scalar(Scalar.Usize), span)
            let l_v = try builder.pop_value(span)
            builder.emit_value(Operation.Ext(ExtOp.make(8u8, anon_bytes, p_v.slot, l_v.slot)), anon_bytes, span)
            let b_v = try builder.pop_value(span)
            builder.emit_value(Operation.ByteSliceToRaw(acc, b_v.slot), expected, span)
        } else if !is_pl {
            let pfields = read checked[p.module_index].products[p.index].fields
            if pfields.len() == 2usize,
                let present(fp0) = builder.types.field_pointer_of(pfields[0usize].field_type),
                let Pointee.Scalar(Scalar.U8) = fp0.pointee,
                let FieldType.Store(ft1) = pfields[1usize].field_type, DataType.Store(ft1).is_scalar(Scalar.Usize) {
                let ptr_dt = try field_data_type(mut builder.types, pfields[0usize].field_type, span)
                builder.emit_value(Operation.Project(p, 0usize, inner.slot), ptr_dt, span)
                let pv = try builder.pop_value(span)
                builder.emit_value(Operation.Project(p, 1usize, inner.slot), DataType.from_scalar(Scalar.Usize), span)
                let lv = try builder.pop_value(span)
                builder.emit_value(Operation.Ext(ExtOp.make(8u8, anon_bytes, pv.slot, lv.slot)), anon_bytes, span)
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
    let read_expected = if let PointerAccess.Read = access { true } else { false }
    let pointer = types.pointer_of(actual)
    let place = types.place_of(actual)
    match pointee {
        Pointee.Product(ep) => {
            if let present((ap, actual_access)) = types.product_place(actual) {
                let actual_read = if let PointerAccess.Read = actual_access { true } else { false }
                return read_expected && !actual_read && ep.is(ap)
            }
            if let present(pt) = pointer {
                return if let Pointee.Product(ap) = pt.pointee {
                    (read_expected || (if let PointerAccess.Mut = pt.access { true } else { false })) && ep.is(ap)
                } else { false }
            }
            if !read_expected { return false }
            if let present(ap) = types.read_byte_product_of(actual) { return ep.is(ap) }
            if let present(ap) = types.product_of(actual) { return ep.is(ap) }
            if let present((ap, _)) = types.region_product_of(actual) { return ep.is(ap) }
            false
        },
        Pointee.Array(ea) => {
            if !read_expected { return false }
            if let present((aa, actual_access)) = types.array_place(actual), let PointerAccess.Mut = actual_access { return ea.is(aa) }
            false
        },
        Pointee.Scalar(es) => {
            if let present((as_, actual_access)) = types.scalar_place(actual) {
                let actual_read = if let PointerAccess.Read = actual_access { true } else { false }
                return read_expected && !actual_read && es.is(as_)
            }
            if let present(pt) = pointer {
                return (read_expected || (if let PointerAccess.Mut = pt.access { true } else { false })) && pt.is_scalar_pointee(es)
            }
            false
        },
        Pointee.Enumeration(ee) => {
            if !read_expected { return false }
            if let present(pt) = pointer { return if let Pointee.Enumeration(ae) = pt.pointee { ee.is(ae) } else { false } }
            if place.is_present() { return false }
            if let present(ae) = types.enumeration_of(actual) { ee.is(ae) } else { false }
        },
        _ => false
    }
}

fn is_compatible_coercion(read types: mettle_types.TypeStore, expected: DataType, actual: DataType): bool {
    if types.data_accepts(expected, actual) { return true }
    if types.is_read_place(expected), let present(stored) = types.stored_type(actual),
        let present(read_place) = types.as_read_place(stored), read_place.is(expected) { return true }
    if let present(ep) = types.pointer_of(expected) {
        if let present(ap) = types.pointer_of(actual) {
            let access_ok = match ep.access {
                PointerAccess.Read => true,
                PointerAccess.Mut => if let PointerAccess.Mut = ap.access { true } else { false }
            }
            if !access_ok { return false }
            if ep.pointee.identity_key() == ap.pointee.identity_key() ||
                types.pointee_value_type(ep.pointee).is(types.pointee_value_type(ap.pointee)) { return true }
            let raw_expected = match ep.pointee { Pointee.Scalar(Scalar.U8) | Pointee.Scalar(Scalar.Unit) => true, _ => false }
            let raw_actual = match ap.pointee { Pointee.Scalar(Scalar.U8) | Pointee.Scalar(Scalar.Unit) => true, _ => false }
            return raw_expected || raw_actual
        }
        if let present((pointee, access)) = types.place_of(actual) {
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
    if let present((pointee, access)) = types.place_of(expected) {
        return compatible_place_coercion(types, pointee, access, actual)
    }
    if let present(ee) = types.enumeration_of(expected) {
        return if let present(ae) = types.read_enumeration_place(actual) { ee.is(ae) } else { false }
    }
    if let present(ep) = types.product_of(expected) {
        return if let present((ap, _)) = types.product_place(actual) { ep.is(ap) }
            else if let present(ap) = types.read_byte_product_of(actual) { ep.is(ap) }
            else if let present((ap, _)) = types.region_product_of(actual) { ep.is(ap) } else { false }
    }
    let array_place = types.array_place(actual)
    if let present(exp_access) = types.byte_slice_pointer_of(expected) {
        return match exp_access {
            PointerAccess.Read =>
                types.is_byte_view_data(actual) || types.is_text_data(actual) || types.slice_of(actual).is_present() || types.is_receiver_borrow(actual) || types.stored_type(actual).is_present() ||
                types.is_thin_pointer(actual) || types.byte_slice_pointer_of(actual).is_present() || types.mutable_bytes_of(actual).is_present(),
            PointerAccess.Mut =>
                (if let present((_, access)) = array_place, let PointerAccess.Mut = access { true }
                else if types.mut_product_place(actual).is_present() { true }
                else if types.mutable_bytes_of(actual).is_present() { true }
                else if let present(PointerAccess.Mut) = types.byte_slice_pointer_of(actual) { true } else { false })
        }
    }
    if let present(ep) = types.read_byte_product_of(expected) {
        return (if let present(ap) = types.product_or_place(actual) { ep.is(ap) }
            else if let present((ap, _)) = types.region_product_of(actual) { ep.is(ap) } else { false })
    }
    if let present(ea) = types.array_of(expected) {
        return if let present((aa, _)) = array_place { ea.is(aa) } else { false }
    }
    if let present(ep_cp) = types.optional_payload_of(expected) {
        return match ep_cp {
            CopyPayload.Product(ep) =>
                if let present((ap, _)) = types.optional_cell_of(actual) { ep.is(ap) }
                else if let present(CopyPayload.ReadProduct(ap)) = types.optional_payload_of(actual) { ep.is(ap) }
                else { false },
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
        return (if let present((_, access)) = array_place, let PointerAccess.Mut = access { true }
            else if types.mut_product_place(actual).is_present() { true }
            else if types.mutable_bytes_of(actual).is_present() { true }
            else if let present(PointerAccess.Mut) = types.byte_slice_pointer_of(actual) { true } else { false })
    }
    if let present((el, backing)) = types.tracked_slice_of(expected) {
        if let SliceElement.Byte = el {
            if let SliceBacking.Static = backing { return false }
            return types.is_byte_view_data(actual) || (if let present(arr) = types.array_or_place(actual) { arr.element.is(Scalar.U8) } else { false }) ||
                types.byte_slice_pointer_of(actual).is_present() || types.mutable_bytes_of(actual).is_present() ||
                (if let present((al, _)) = types.tracked_slice_of(actual), let SliceElement.Scalar(Scalar.U8) = al { true } else { false })
        }
        if let SliceElement.Product(ep) = el, let SliceBacking.Anonymous = backing {
            if types.byte_slice_pointer_of(actual).is_present() { return true }
            return if let present((al, _)) = types.tracked_slice_of(actual), let SliceElement.Product(ap) = al { ep.is(ap) } else { false }
        }
        return (if let present(arr) = types.array_or_place(actual) { types.slice_element_value_type(el).is_scalar(arr.element) } else { false }) ||
            types.byte_slice_pointer_of(actual).is_present() ||
            (if let present((al, _)) = types.tracked_slice_of(actual) { el.is(al) || types.slice_element_value_type(el).is(types.slice_element_value_type(al)) }
             else if types.mutable_bytes_of(actual).is_present() { types.slice_element_value_type(el).is_scalar(Scalar.U8) }
             else { false })
    }
    false
}

pub parent fn coerce_call_arg<region r>(mut builder: Builder<region r>, read checked: List<CheckedModule>, value: Value, pty: DataType,
    site: u32, span: Span, mut temp_forget_roots: List<usize>): Value? throws LoweringError {
    if value.value_type.is(pty) { return none }
    if builder.types.is_text_data(value.value_type),
        let present((msg_prod, _)) = builder.types.region_product_of(pty) {
        let mod_fns = read checked[msg_prod.module_index].functions
        for fi in 0usize..mod_fns.len() {
            let f = read mod_fns[fi]
            if f.parameters.len() == 1usize && builder.types.is_text_data(f.parameters[0usize]),
                let present((rp, _)) = builder.types.region_product_of(f.result), rp.is(msg_prod) {
                var call_args = List<usize>()
                call_args.push(value.slot)
                builder.emit_value(Operation.Call(mettle_ir.FunctionId(msg_prod.module_index, fi), take call_args), pty, span)
                return present(try builder.pop_value(span))
            }
        }
    }
    if let present(_) = builder.types.pointer_of(pty), let present(_) = builder.types.pointer_of(value.value_type) {
        builder.emit_value(Operation.Ext(ExtOp.make(3u8, pty, value.slot)), pty, span)
        return present(try builder.pop_value(span))
    }
    // A `read x` / `mut x` place passed where a thin pointer is stored or expected (a scalar view field such
    // as `v: read i32 from r`, or a view generic argument) is the place's address, not its loaded value.
    // A callable value passed to a foreign code-pointer parameter.
    if builder.types.pointer_of(pty).is_present(), builder.types.callable_of(value.value_type).is_present() {
        builder.emit_value(Operation.Ext(ExtOp.make(3u8, pty, value.slot)), pty, span)
        return present(try builder.pop_value(span))
    }
    if let present(tp) = builder.types.pointer_of(pty) {
        let writable = if let PointerAccess.Mut = tp.access { true } else { false }
        let src: Value? = if value.root.is_present() {
            let cand = if writable { builder.types.as_place(value.value_type) } else { builder.types.as_read_place(value.value_type) }
            if let present(c) = cand, let present((cp, _)) = builder.types.place_of(c), cp.identity_key() == tp.pointee.identity_key() {
                present(try builder.read_value(value, span, writable))
            } else { none }
        } else if let present((vp, vacc)) = builder.types.place_of(value.value_type), vp.identity_key() == tp.pointee.identity_key() {
            if writable, let PointerAccess.Read = vacc { none } else { present(value) }
        } else { none }
        if let present(s) = src {
            builder.emit_value(Operation.Ext(ExtOp.make(3u8, pty, s.slot)), pty, span)
            return present(try builder.pop_value(span))
        }
    }
    if let present(ep) = builder.types.optional_payload_of(pty),
        let present(CopyPayload.Scalar(Scalar.Usize)) = builder.types.optional_payload_of(value.value_type),
        value.root.is_none(), !builder.types.copy_value_type(ep).is(DataType.from_scalar(Scalar.Usize)) {
        return present(try optional_usize_to_optional(mut builder, checked, value, ep, pty, span))
    }
    if let present(ep) = builder.types.product_of(pty), let present(ap) = builder.types.product_of(value.value_type), !ep.is(ap) {
        let efields = read checked[ep.module_index].products[ep.index].fields
        let afields = read checked[ap.module_index].products[ap.index].fields
        if efields.len() == afields.len() {
            let raw = try builder.take_value(value, span)
            var parts = with_capacity<usize>(efields.len())
            for fi in 0usize..efields.len() {
                let fdt = try field_data_type(mut builder.types, afields[fi].field_type, span)
                builder.emit_value(Operation.Project(ap, fi, raw.slot), fdt, span)
                let pv = try builder.pop_value(span)
                let efdt = try field_data_type(mut builder.types, efields[fi].field_type, span)
                if !pv.value_type.is(efdt) {
                    if let present(c) = try coerce_call_arg(mut builder, checked, pv, efdt, site, span, mut temp_forget_roots) {
                        parts.push(c.slot)
                    } else if builder.types.data_accepts(efdt, pv.value_type) {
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
    let scalar_arr = if let present((arr, _)) = builder.types.array_place(value.value_type) { present((arr, true)) }
        else if let present(arr) = builder.types.array_of(value.value_type) { present((arr, false)) }
        else { none }
    if let present((arr, is_pl)) = scalar_arr, !arr.element.is(Scalar.U8),
        let present((se_pty, _)) = builder.types.tracked_slice_of(pty), let SliceElement.Scalar(el) = se_pty, el.is(arr.element) {
        let addr = if is_pl { value } else {
            try builder.address(value, span)
            try builder.pop_value(span)
        }
        let ptr_ty = builder.types.thin_pointer(mettle_types.ThinPointer(mettle_types.PointerAccess.Read, Pointee.Scalar(arr.element)))
        builder.emit_value(Operation.Ext(ExtOp.make(3u8, ptr_ty, addr.slot)), ptr_ty, span)
        let pv = try builder.pop_value(span)
        builder.emit(Operation.Integer(Scalar.Usize, arr.count as u128), Scalar.Usize, span)
        let lv = try builder.pop_value(span)
        builder.emit_value(Operation.Ext(ExtOp.make(8u8, pty, pv.slot, lv.slot)), pty, span)
        return present(try builder.pop_value(span))
    }
    let is_byte_arr = if let present((arr, place_access)) = builder.types.array_place(value.value_type), let PointerAccess.Mut = place_access { if arr.element.is(Scalar.U8) { present((arr.count, true, true)) } else { none } } else if let present((arr, place_access)) = builder.types.array_place(value.value_type), let PointerAccess.Read = place_access { if arr.element.is(Scalar.U8) { present((arr.count, true, false)) } else { none } } else if let present(arr) = builder.types.array_of(value.value_type) { if arr.element.is(Scalar.U8) { present((arr.count, false, false)) } else { none } } else { none }
    if let present((arr_len, is_place, arr_mut)) = is_byte_arr {
        let want_bytes = builder.types.byte_slice_pointer_of(pty).is_present() ||
            (if let present((SliceElement.Byte, SliceBacking.Anonymous)) = builder.types.tracked_slice_of(pty) { true } else { false }) ||
            builder.types.mutable_bytes_of(pty).is_present()
        if want_bytes {
            let want_mut = (if let present(mettle_types.PointerAccess.Mut) = builder.types.byte_slice_pointer_of(pty) { true } else { false }) ||
                builder.types.mutable_bytes_of(pty).is_present()
            let addr = if is_place { value } else {
                try builder.address(value, span)
                try builder.pop_value(span)
            }
            let view_mut = want_mut && (!is_place || arr_mut)
            let view_ty = builder.types.backing_byte_view(SliceBacking.Temporary(site), view_mut)
            builder.emit_value(Operation.ByteArrayView(site, arr_len, addr.slot, view_mut, none), view_ty, span)
            let view_v = try builder.pop_value(span)
            if let present(acc) = builder.types.byte_slice_pointer_of(pty) {
                builder.emit_value(Operation.ByteSliceToRaw(acc, view_v.slot), pty, span)
                return present(try builder.pop_value(span))
            }
            return present(view_v)
        }
    }
    if builder.types.byte_slice_pointer_of(value.value_type).is_present() {
        let anon_bytes = builder.types.tracked_slice(SliceElement.Byte, SliceBacking.Anonymous)
        let static_bytes = builder.types.tracked_slice(SliceElement.Byte, SliceBacking.Static)
        if pty.is(anon_bytes) || pty.is(static_bytes) {
            builder.emit_value(Operation.RawToByteSlice(value.slot), anon_bytes, span)
            return present(try builder.pop_value(span))
        }
        if builder.types.mutable_bytes_of(pty).is_present() {
            builder.emit_value(Operation.Ext(ExtOp.make(3u8, pty, value.slot)), pty, span)
            return present(try builder.pop_value(span))
        }
    }
    if let present(acc) = builder.types.byte_slice_pointer_of(pty) {
        if let present(CopyPayload.Scalar(Scalar.Usize)) = builder.types.optional_payload_of(value.value_type), value.root.is_none() {
            return present(try optional_to_byte_slice_pointer(mut builder, checked, value, acc, pty, span))
        }
        if builder.types.is_byte_view_data(value.value_type) || builder.types.is_text_data(value.value_type) || builder.types.mutable_bytes_of(value.value_type).is_present() {
            let src = if builder.types.is_text_data(value.value_type) {
                let anon_bytes = builder.types.tracked_slice(SliceElement.Byte, SliceBacking.Anonymous)
                builder.emit_value(Operation.TextBytes(value.slot), anon_bytes, span)
                try builder.pop_value(span)
            } else { value }
            builder.emit_value(Operation.ByteSliceToRaw(acc, src.slot), pty, span)
            return present(try builder.pop_value(span))
        }
        if let present(src_bp) = builder.types.read_byte_product_of(value.value_type) {
            let anon_bytes = builder.types.tracked_slice(SliceElement.Byte, SliceBacking.Anonymous)
            builder.emit_value(Operation.ProjectByteTail(src_bp, value.slot), anon_bytes, span)
            let bv = try builder.pop_value(span)
            builder.emit_value(Operation.ByteSliceToRaw(acc, bv.slot), pty, span)
            return present(try builder.pop_value(span))
        }
        let prod_opt: (ProductId, bool)? = if let present((p, _)) = builder.types.product_place(value.value_type) { present((p, true)) } else if let present(p) = builder.types.product_of(value.value_type) { present((p, false)) } else { none }
        if let present((p, is_pl)) = prod_opt, let present(chain) = unwrap_byte_list_chain(checked, builder.types, p) {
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
                builder.emit_value(Operation.ProjectStorage(outer, 0usize, cur_v.slot), builder.types.place(Pointee.Product(inner), PointerAccess.Read), span)
                cur_v = try builder.pop_value(span)
                ci += 1usize
            }
            let list_p = chain[chain.len() - 1usize]
            let ptr_dt = try field_data_type(mut builder.types, checked[list_p.module_index].products[list_p.index].fields[0usize].field_type, span)
            builder.emit_value(Operation.LoadField(list_p, 0usize, cur_v.slot), ptr_dt, span)
            let p_v = try builder.pop_value(span)
            builder.emit_value(Operation.LoadField(list_p, 1usize, cur_v.slot), DataType.from_scalar(Scalar.Usize), span)
            let l_v = try builder.pop_value(span)
            let anon_bytes = builder.types.tracked_slice(SliceElement.Byte, SliceBacking.Anonymous)
            builder.emit_value(Operation.Ext(ExtOp.make(8u8, anon_bytes, p_v.slot, l_v.slot)), anon_bytes, span)
            let b_v = try builder.pop_value(span)
            builder.emit_value(Operation.ByteSliceToRaw(acc, b_v.slot), pty, span)
            return present(try builder.pop_value(span))
        }
    }
    if let present(bp) = builder.types.read_byte_product_of(pty) {
        if let present(pt) = builder.types.pointer_of(value.value_type), let Pointee.Product(pp) = pt.pointee, pp.is(bp) {
            builder.emit_value(Operation.Ext(ExtOp.make(5u8, pty, value.slot)), pty, span)
            return present(try builder.pop_value(span))
        }
        if let present((pp, _)) = builder.types.product_place(value.value_type), pp.is(bp) {
            builder.emit_value(Operation.Ext(ExtOp.make(3u8, pty, value.slot)), pty, span)
            return present(try builder.pop_value(span))
        }
        if builder.types.is_text_data(value.value_type) {
            let anon_bytes = builder.types.tracked_slice(SliceElement.Byte, SliceBacking.Anonymous)
            builder.emit_value(Operation.TextBytes(value.slot), anon_bytes, span)
            let bv = try builder.pop_value(span)
            builder.emit_value(Operation.Ext(ExtOp.make(3u8, pty, bv.slot)), pty, span)
            return present(try builder.pop_value(span))
        }
        if builder.types.is_byte_view_data(value.value_type) || builder.types.byte_slice_pointer_of(value.value_type).is_present() {
            builder.emit_value(Operation.Ext(ExtOp.make(3u8, pty, value.slot)), pty, span)
            return present(try builder.pop_value(span))
        }
        let prod_opt: (ProductId, bool)? = if let present((p, _)) = builder.types.product_place(value.value_type) { present((p, true)) } else if let present(p) = builder.types.product_of(value.value_type) { present((p, false)) } else { none }
        if let present((p, is_pl)) = prod_opt, let present(chain) = unwrap_byte_list_chain(checked, builder.types, p) {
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
                builder.emit_value(Operation.ProjectStorage(outer, 0usize, cur_v.slot), builder.types.place(Pointee.Product(inner), PointerAccess.Read), span)
                cur_v = try builder.pop_value(span)
                ci += 1usize
            }
            let list_p = chain[chain.len() - 1usize]
            let ptr_dt = try field_data_type(mut builder.types, checked[list_p.module_index].products[list_p.index].fields[0usize].field_type, span)
            builder.emit_value(Operation.LoadField(list_p, 0usize, cur_v.slot), ptr_dt, span)
            let p_v = try builder.pop_value(span)
            builder.emit_value(Operation.LoadField(list_p, 1usize, cur_v.slot), DataType.from_scalar(Scalar.Usize), span)
            let l_v = try builder.pop_value(span)
            let anon_bytes = builder.types.tracked_slice(SliceElement.Byte, SliceBacking.Anonymous)
            builder.emit_value(Operation.Ext(ExtOp.make(8u8, anon_bytes, p_v.slot, l_v.slot)), anon_bytes, span)
            let b_v = try builder.pop_value(span)
            let rbp_ty = builder.types.read_byte_product(bp)
            builder.emit_value(Operation.Ext(ExtOp.make(3u8, rbp_ty, b_v.slot)), rbp_ty, span)
            return present(try builder.pop_value(span))
        }
    }
    if let present(src_bp) = builder.types.read_byte_product_of(value.value_type) {
        let anon_bytes = builder.types.tracked_slice(SliceElement.Byte, SliceBacking.Anonymous)
        if builder.types.is_byte_view_data(pty) {
            builder.emit_value(Operation.ProjectByteTail(src_bp, value.slot), anon_bytes, span)
            let bv = try builder.pop_value(span)
            if pty.is(anon_bytes) { return present(bv) }
            builder.emit_value(Operation.Ext(ExtOp.make(3u8, pty, bv.slot)), pty, span)
            return present(try builder.pop_value(span))
        }
        if builder.types.is_text_data(pty) {
            builder.emit_value(Operation.ProjectByteTail(src_bp, value.slot), anon_bytes, span)
            let bv = try builder.pop_value(span)
            builder.emit_value(Operation.Ext(ExtOp.make(3u8, pty, bv.slot)), pty, span)
            return present(try builder.pop_value(span))
        }
        if let present(dst_bp) = builder.types.read_byte_product_of(pty), !src_bp.is(dst_bp) {
            builder.emit_value(Operation.ProjectByteTail(src_bp, value.slot), anon_bytes, span)
            let bv = try builder.pop_value(span)
            builder.emit_value(Operation.Ext(ExtOp.make(3u8, pty, bv.slot)), pty, span)
            return present(try builder.pop_value(span))
        }
    }
    if builder.types.is_text_data(value.value_type) && builder.types.is_byte_view_data(pty) {
        let anon_bytes = builder.types.tracked_slice(SliceElement.Byte, SliceBacking.Anonymous)
        builder.emit_value(Operation.TextBytes(value.slot), anon_bytes, span)
        let bv = try builder.pop_value(span)
        if pty.is(anon_bytes) { return present(bv) }
        builder.emit_value(Operation.Ext(ExtOp.make(3u8, pty, bv.slot)), pty, span)
        return present(try builder.pop_value(span))
    }
    if builder.types.is_byte_view_data(value.value_type) && builder.types.is_text_data(pty) {
        builder.emit_value(Operation.Ext(ExtOp.make(3u8, pty, value.slot)), pty, span)
        return present(try builder.pop_value(span))
    }
    if builder.types.is_byte_view_data(pty) || builder.types.is_text_data(pty) || builder.types.mutable_bytes_of(pty).is_present() ||
        (builder.types.tracked_slice_of(pty).is_present() && !builder.types.is_borrowed_products_data(pty)) {
        let prod_opt: (ProductId, bool)? = if let present((p, _)) = builder.types.product_place(value.value_type) { present((p, true)) } else if let present(p) = builder.types.product_of(value.value_type) { present((p, false)) } else { none }
        if let present((p, is_pl)) = prod_opt {
            if let present(chain) = unwrap_byte_list_chain(checked, builder.types, p) {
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
                    builder.emit_value(Operation.ProjectStorage(outer, 0usize, cur_v.slot), builder.types.place(Pointee.Product(inner), PointerAccess.Read), span)
                    cur_v = try builder.pop_value(span)
                    ci += 1usize
                }
                let list_p = chain[chain.len() - 1usize]
                let ptr_dt = try field_data_type(mut builder.types, checked[list_p.module_index].products[list_p.index].fields[0usize].field_type, span)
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
    let raw_cell_val = if let present(CopyPayload.Product(prod)) = builder.types.optional_payload_of(value.value_type),
        let present(CopyPayload.ReadProduct(dst_p)) = builder.types.optional_payload_of(pty), prod.is(dst_p), value.root.is_present() {
        try builder.borrow_owned_optional(value, span)
        present(try builder.pop_value(span))
    } else if let present((_, acc)) = builder.types.optional_cell_of(value.value_type), let PointerAccess.Mut = acc {
        present(value)
    } else { none }
    if let present(cell_v) = raw_cell_val, let present((prod, acc)) = builder.types.optional_cell_of(cell_v.value_type), let PointerAccess.Mut = acc,
        let present(CopyPayload.ReadProduct(dst_p)) = builder.types.optional_payload_of(pty), prod.is(dst_p) {
        let opt_ty = builder.types.optional_data(CopyPayload.ReadProduct(dst_p))
        builder.emit_value(Operation.Ext(ExtOp(26u8, 0u8, 1u8, Scalar.Unit, dst_p.module_index, dst_p.index, cell_v.slot, prod.module_index, prod.index)), opt_ty, span)
        return present(try builder.pop_value(span))
    }
    if let present(CopyPayload.Enumeration(src_e)) = builder.types.optional_payload_of(value.value_type),
        let present(CopyPayload.ReadEnumeration(dst_e)) = builder.types.optional_payload_of(pty), src_e.is(dst_e),
        let present(root) = value.root {
        builder.emit_value(Operation.BorrowOwned(root, false), value.value_type, span)
        let bv = try builder.pop_value(span)
        let opt_ty = builder.types.optional_data(CopyPayload.ReadEnumeration(dst_e))
        builder.emit_value(Operation.Ext(ExtOp(26u8, 1u8, 1u8, Scalar.Unit, dst_e.module_index, dst_e.index, bv.slot, src_e.module_index, src_e.index)), opt_ty, span)
        return present(try builder.pop_value(span))
    }
    if let present(pt) = builder.types.pointer_of(pty), let Pointee.Product(target_p) = pt.pointee {
        if let present(src_p) = builder.types.read_byte_product_of(value.value_type), src_p.is(target_p) {
            builder.emit_value(Operation.LocalStorage(builder.types.product_data(src_p), value.slot), builder.types.place(Pointee.Product(src_p), PointerAccess.Mut), span)
            let addr = try builder.pop_value(span)
            builder.emit_value(Operation.Ext(ExtOp.make(3u8, pty, addr.slot)), pty, span)
            return present(try builder.pop_value(span))
        }
    }
    if let present((target_p, _)) = builder.types.product_place(pty) {
        if let present(src_p) = builder.types.read_byte_product_of(value.value_type), src_p.is(target_p) {
            if builder.types.is_read_place(pty) { return present(value) }
            builder.emit_value(Operation.LocalStorage(builder.types.product_data(src_p), value.slot), builder.types.place(Pointee.Product(src_p), PointerAccess.Mut), span)
            return present(try builder.pop_value(span))
        }
        if let present(pt) = builder.types.pointer_of(value.value_type), let Pointee.Product(ap) = pt.pointee, ap.is(target_p) {
            builder.emit_value(Operation.Ext(ExtOp.make(3u8, pty, value.slot)), pty, span)
            return present(try builder.pop_value(span))
        }
        if let present((src_p, _)) = builder.types.region_product_of(value.value_type), src_p.is(target_p) {
            builder.emit_value(Operation.LocalStorage(builder.types.product_data(src_p), value.slot), builder.types.place(Pointee.Product(src_p), PointerAccess.Mut), span)
            return present(try builder.pop_value(span))
        }
        let src_info: (ProductId, bool)? = if let present((p, _)) = builder.types.product_place(value.value_type) { present((p, true)) } else if let present(p) = builder.types.product_of(value.value_type) { present((p, false)) } else { none }
        if let present((src_p, is_pl)) = src_info, !src_p.is(target_p) {
            let sfields = read checked[src_p.module_index].products[src_p.index].fields
            for fi in 0usize..sfields.len() {
                if let present(fpt) = builder.types.field_pointer_of(sfields[fi].field_type),
                    let Pointee.Product(fp) = fpt.pointee, fp.is(target_p) {
                    let cur_v = if value.root.is_present() { try builder.read_value(value, span, false) } else { value }
                    let ptr_dt = try field_data_type(mut builder.types, sfields[fi].field_type, span)
                    if is_pl || value.root.is_present() {
                        builder.emit_value(Operation.LoadField(src_p, fi, cur_v.slot), ptr_dt, span)
                    } else {
                        builder.emit_value(Operation.Project(src_p, fi, cur_v.slot), ptr_dt, span)
                    }
                    let pv = try builder.pop_value(span)
                    builder.emit_value(Operation.Ext(ExtOp.make(3u8, pty, pv.slot)), pty, span)
                    return present(try builder.pop_value(span))
                }
                let sft = sfields[fi].field_type.id()
                if let present(fp) = builder.types.product_of(DataType.Store(sft)), fp.is(target_p) {
                    let cur_v = if value.root.is_present() { try builder.read_value(value, span, !builder.types.is_read_place(pty)) }
                        else if is_pl && builder.types.is_read_place(value.value_type) && !builder.types.is_read_place(pty) && cell_like(builder, src_p) {
                            let writable = builder.types.place(Pointee.Product(src_p), PointerAccess.Mut)
                            builder.emit_value(Operation.Ext(ExtOp.make(3u8, writable, value.slot)), writable, span)
                            try builder.pop_value(span)
                        }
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
    if builder.types.is_byte_view_data(pty) || builder.types.is_text_data(pty) {
        let prod_opt: (ProductId, bool)? = if let present((p, _)) = builder.types.product_place(value.value_type) { present((p, true)) } else if let present(p) = builder.types.product_of(value.value_type) { present((p, false)) } else { none }
        if let present((p, is_pl)) = prod_opt, let present(chain) = unwrap_byte_list_chain(checked, builder.types, p) {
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
                builder.emit_value(Operation.ProjectStorage(outer, 0usize, cur_v.slot), builder.types.place(Pointee.Product(inner), PointerAccess.Read), span)
                cur_v = try builder.pop_value(span)
                ci += 1usize
            }
            let list_p = chain[chain.len() - 1usize]
            let ptr_dt = try field_data_type(mut builder.types, checked[list_p.module_index].products[list_p.index].fields[0usize].field_type, span)
            builder.emit_value(Operation.LoadField(list_p, 0usize, cur_v.slot), ptr_dt, span)
            let p_v = try builder.pop_value(span)
            builder.emit_value(Operation.LoadField(list_p, 1usize, cur_v.slot), DataType.from_scalar(Scalar.Usize), span)
            let l_v = try builder.pop_value(span)
            let anon_bytes = builder.types.tracked_slice(SliceElement.Byte, SliceBacking.Anonymous)
            builder.emit_value(Operation.Ext(ExtOp.make(8u8, anon_bytes, p_v.slot, l_v.slot)), anon_bytes, span)
            let b_v = try builder.pop_value(span)
            if builder.types.is_text_data(pty) || !b_v.value_type.is(pty) {
                builder.emit_value(Operation.Ext(ExtOp.make(3u8, pty, b_v.slot)), pty, span)
                return present(try builder.pop_value(span))
            }
            return present(b_v)
        }
    }
    if let present(str_id) = builder.types.read_product_place(pty),
        builder.types.is_text_data(value.value_type) || builder.types.is_byte_view_data(value.value_type),
        let present(chain) = unwrap_byte_list_chain(checked, builder.types, str_id) {
        let bv = if builder.types.is_text_data(value.value_type) {
            let anon_bytes = builder.types.tracked_slice(SliceElement.Byte, SliceBacking.Anonymous)
            builder.emit_value(Operation.TextBytes(value.slot), anon_bytes, span)
            try builder.pop_value(span)
        } else { value }
        let list_p = chain[chain.len() - 1usize]
        let list_fields = read checked[list_p.module_index].products[list_p.index].fields
        let ptr_dt = try field_data_type(mut builder.types, list_fields[0usize].field_type, span)
        let alloc_dt = try field_data_type(mut builder.types, list_fields[3usize].field_type, span)
        builder.emit_value(Operation.Ext(ExtOp.make(25u8, ptr_dt, bv.slot)), ptr_dt, span)
        let ptr_v = try builder.pop_value(span)
        builder.emit(Operation.SliceLength(bv.slot), Scalar.Usize, span)
        let len_v = try builder.pop_value(span)
        let alloc_v = try emit_zero_value(mut builder, checked, alloc_dt, span)
        builder.emit_value(Operation.Construct(list_p, alloc.vec.from_array([ptr_v.slot, len_v.slot, len_v.slot, alloc_v.slot])), builder.types.product_data(list_p), span)
        var cur = try builder.pop_value(span)
        var ci = chain.len() - 1usize
        while ci > 0usize {
            ci -= 1usize
            let outer = chain[ci]
            builder.emit_value(Operation.Construct(outer, alloc.vec.from_array([cur.slot])), builder.types.product_data(outer), span)
            cur = try builder.pop_value(span)
        }
        let root_v = builder.new_root(builder.types.product_data(str_id))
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

fn store_slice_element(read types: mettle_types.TypeStore, id: TypeId): TypeId? {
    if let present(eid) = types.slice_element(id) { return present(eid) }
    if let present((inner, _)) = types.pointee_of(id) { return types.slice_element(inner) }
    none
}

fn store_matches_data_type(read checked: List<CheckedModule>, read types: mettle_types.TypeStore, id: TypeId, other: DataType): bool {
    if checked.is_empty() || !types.contains(id) { return false }
    let dt = DataType.Store(id)
    if types.byte_slice_pointer_of(dt).is_present() || types.read_atomic_of(dt).is_present() || types.is_ordering(dt) ||
        types.callable_of(dt).is_present() || types.erased_of(dt).is_present() || types.read_byte_product_of(dt).is_present() ||
        types.optional_cell_of(dt).is_present() || types.is_raw_byte_pointer(dt) ||
        types.text_backing_of(dt).is_present() || types.mutable_bytes_of(dt).is_present() ||
        types.tracked_slice_of(dt).is_present() || types.region_product_of(dt).is_present() ||
        types.exclusive_byte_descriptor_of(dt).is_present() { return false }
    if types.pointer_of(other).is_present() { return types.is_pointer(id) }
    if let DataType.Store(oid) = other {
        if id.same(oid) { return true }
        if let present(eid) = store_slice_element(types, id) {
            if let present(oeid) = store_slice_element(types, oid), eid.same(oeid) {
                return true
            }
        }
    }
    if let present(cp) = types.optional_payload_of(other) {
        if let present(pid) = types.optional_payload(id) {
            return match cp {
                CopyPayload.Store(sp) => pid.same(sp),
                CopyPayload.Scalar(sc) => if let present(bsc) = store_builtin_scalar(pid) { bsc.is(sc) } else { false },
                _ => false
            }
        }
        return false
    }
    if let present((el, _)) = types.tracked_slice_of(other) {
        if let present(eid) = store_slice_element(types, id) {
            return match el {
                SliceElement.Store(sel) => eid.same(sel),
                SliceElement.Scalar(sc) => if let present(bsc) = store_builtin_scalar(eid) { bsc.is(sc) } else { false },
                SliceElement.Byte => eid.same(TypeId.u8()),
                _ => false
            }
        }
        return false
    }
    if types.byte_slice_pointer_of(other).is_present() || types.mutable_bytes_of(other).is_present() {
        return store_slice_element(types, id).is_present()
    }
    false
}

pub parent fn coerce_value_to<region r>(mut builder: Builder<region r>, read checked: List<CheckedModule>, value: Value, raw_expected: DataType,
    span: Span): Value throws LoweringError {
    if value.value_type.is(raw_expected) { return value }
    let expected = if let present(coro) = builder.async_state.as_view(), raw_expected.is(builder.types.enumeration_data(coro.poll_enum)) {
        coro.body_result
    } else { raw_expected }
    if builder.types.data_accepts(expected, value.value_type) { return value }
    if let DataType.Store(eid) = expected, store_matches_data_type(checked, builder.types, eid, value.value_type) {
        builder.emit_value(Operation.Ext(ExtOp.make(3u8, expected, value.slot)), expected, span)
        return try builder.pop_value(span)
    }
    if let DataType.Store(aid) = value.value_type, store_matches_data_type(checked, builder.types, aid, expected) {
        builder.emit_value(Operation.Ext(ExtOp.make(3u8, expected, value.slot)), expected, span)
        return try builder.pop_value(span)
    }
    if let present(ep) = builder.types.optional_payload_of(expected),
        let present(CopyPayload.Scalar(Scalar.Usize)) = builder.types.optional_payload_of(value.value_type),
        value.root.is_none(), !builder.types.copy_value_type(ep).is(DataType.from_scalar(Scalar.Usize)) {
        return try optional_usize_to_optional(mut builder, checked, value, ep, expected, span)
    }
    if let present(st) = builder.types.stored_type(value.value_type), st.is(expected), !owns_value(checked, builder.types, expected) {
        return try builder.load(value, span)
    }
    if (builder.types.byte_slice_pointer_of(expected).is_present() || builder.types.mutable_bytes_of(expected).is_present() || builder.types.tracked_slice_of(expected).is_present()) && !builder.types.is_plain_view_data(expected) {
        if let present(ap) = builder.types.product_of(value.value_type), value.root.is_none() {
            let afields = read checked[ap.module_index].products[ap.index].fields
            if afields.len() == 2usize,
                builder.types.field_pointer_of(afields[0usize].field_type).is_present(),
                let FieldType.Store(aft1) = afields[1usize].field_type, DataType.Store(aft1).is_scalar(Scalar.Usize) {
                let ptr_dt = try field_data_type(mut builder.types, afields[0usize].field_type, span)
                builder.emit_value(Operation.Project(ap, 0usize, value.slot), ptr_dt, span)
                let pv = try builder.pop_value(span)
                builder.emit_value(Operation.Project(ap, 1usize, value.slot), DataType.from_scalar(Scalar.Usize), span)
                let lv = try builder.pop_value(span)
                builder.emit_value(Operation.Ext(ExtOp.make(8u8, expected, pv.slot, lv.slot)), expected, span)
                return try builder.pop_value(span)
            }
        }
    }
    if builder.types.is_byte_view_data(expected) || builder.types.is_text_data(expected) {
        if let present(ap) = builder.types.product_of(value.value_type), value.root.is_none() {
            let afields = read checked[ap.module_index].products[ap.index].fields
            if afields.len() == 2usize,
                builder.types.field_pointer_of(afields[0usize].field_type).is_present(),
                let FieldType.Store(aft1) = afields[1usize].field_type, DataType.Store(aft1).is_scalar(Scalar.Usize) {
                let ptr_dt = try field_data_type(mut builder.types, afields[0usize].field_type, span)
                builder.emit_value(Operation.Project(ap, 0usize, value.slot), ptr_dt, span)
                let pv = try builder.pop_value(span)
                builder.emit_value(Operation.Project(ap, 1usize, value.slot), DataType.from_scalar(Scalar.Usize), span)
                let lv = try builder.pop_value(span)
                builder.emit_value(Operation.Ext(ExtOp.make(8u8, expected, pv.slot, lv.slot)), expected, span)
                return try builder.pop_value(span)
            }
        }
    }
    if let present(acc) = builder.types.byte_slice_pointer_of(expected) {
        if let present((el, backing)) = builder.types.tracked_slice_of(value.value_type) {
            let is_plain_bytes = match (el, backing) {
                (SliceElement.Byte, SliceBacking.Static) | (SliceElement.Byte, SliceBacking.Anonymous) => true,
                _ => false,
            }
            if !is_plain_bytes {
                builder.emit_value(Operation.Ext(ExtOp.make(3u8, expected, value.slot)), expected, span)
                return try builder.pop_value(span)
            }
        }
        if builder.types.is_byte_view_data(value.value_type) || builder.types.mutable_bytes_of(value.value_type).is_present() {
            builder.emit_value(Operation.ByteSliceToRaw(acc, value.slot), expected, span)
            return try builder.pop_value(span)
        }
        if builder.types.is_text_data(value.value_type) {
            let anon_bytes = builder.types.tracked_slice(SliceElement.Byte, SliceBacking.Anonymous)
            builder.emit_value(Operation.TextBytes(value.slot), anon_bytes, span)
            let bv = try builder.pop_value(span)
            builder.emit_value(Operation.ByteSliceToRaw(acc, bv.slot), expected, span)
            return try builder.pop_value(span)
        }
        if let present(src_bp) = builder.types.read_byte_product_of(value.value_type) {
            let anon_bytes = builder.types.tracked_slice(SliceElement.Byte, SliceBacking.Anonymous)
            builder.emit_value(Operation.ProjectByteTail(src_bp, value.slot), anon_bytes, span)
            let bv = try builder.pop_value(span)
            builder.emit_value(Operation.ByteSliceToRaw(acc, bv.slot), expected, span)
            return try builder.pop_value(span)
        }
        if builder.types.optional_payload_of(value.value_type).is_present() {
            return try optional_to_byte_slice_pointer(mut builder, checked, value, acc, expected, span)
        }
    }
    if let present(_) = builder.types.pointer_of(expected), let present(_) = builder.types.pointer_of(value.value_type), !value.value_type.is(expected) {
        builder.emit_value(Operation.Ext(ExtOp.make(3u8, expected, value.slot)), expected, span)
        return try builder.pop_value(span)
    }
    if let present((ep, _)) = builder.types.region_product_of(expected) {
        let same_p = if let present((ap, _)) = builder.types.product_place(value.value_type) { ep.is(ap) } else if let present(pt) = builder.types.pointer_of(value.value_type) { if let Pointee.Product(ap) = pt.pointee { ep.is(ap) } else { false } } else if let present(ap) = builder.types.product_of(value.value_type) { ep.is(ap) } else { false }
        if same_p {
            builder.emit_value(Operation.Ext(ExtOp.make(3u8, expected, value.slot)), expected, span)
            return try builder.pop_value(span)
        }
    }
    if let present(CopyPayload.ReadProduct(dst_p)) = builder.types.optional_payload_of(expected),
        let present((src_p, acc)) = builder.types.optional_cell_of(value.value_type), let PointerAccess.Mut = acc, src_p.is(dst_p) {
        let opt_ty = builder.types.optional_data(CopyPayload.ReadProduct(dst_p))
        builder.emit_value(Operation.Ext(ExtOp(26u8, 0u8, 1u8, Scalar.Unit, dst_p.module_index, dst_p.index, value.slot, src_p.module_index, src_p.index)), opt_ty, span)
        return try builder.pop_value(span)
    }
    if let present((ep, _)) = builder.types.product_place(expected) {
        if value.value_type.is(builder.types.product_data(ep)) {
            if value.root.is_present() {
                return try builder.read_value(value, span, !builder.types.is_read_place(expected))
            }
            try builder.address(value, span)
            return try builder.pop_value(span)
        }
        if let present(pt) = builder.types.pointer_of(value.value_type), let Pointee.Product(ap) = pt.pointee, ap.is(ep) {
            builder.emit_value(Operation.Ext(ExtOp.make(3u8, expected, value.slot)), expected, span)
            return try builder.pop_value(span)
        }
        if let present((ap, _)) = builder.types.region_product_of(value.value_type), ap.is(ep) {
            builder.emit_value(Operation.LocalStorage(builder.types.product_data(ap), value.slot), builder.types.place(Pointee.Product(ap), PointerAccess.Mut), span)
            return try builder.pop_value(span)
        }
    }
    if let present(ep) = builder.types.product_of(expected) {
        if let present(st) = builder.types.stored_type(value.value_type), st.is(expected), !owns_value(checked, builder.types, expected) {
            return try builder.load(value, span)
        }
        if let present(ap) = builder.types.product_of(value.value_type), !ep.is(ap) {
            let efields = read checked[ep.module_index].products[ep.index].fields
            let afields = read checked[ap.module_index].products[ap.index].fields
            if efields.len() == afields.len() {
                let raw = try builder.take_value(value, span)
                var parts = with_capacity<usize>(efields.len())
                for fi in 0usize..efields.len() {
                    let fdt = try field_data_type(mut builder.types, afields[fi].field_type, span)
                    builder.emit_value(Operation.Project(ap, fi, raw.slot), fdt, span)
                    let pv = try builder.pop_value(span)
                    let efdt = try field_data_type(mut builder.types, efields[fi].field_type, span)
                    let coerced = try coerce_value_to(mut builder, checked, pv, efdt, span)
                    parts.push(coerced.slot)
                }
                builder.emit_value(Operation.Construct(ep, take parts), expected, span)
                if owns_value(checked, builder.types, expected) { try builder.protect(expected, span) }
                return try builder.pop_value(span)
            }
        }
    }
    if let present(src_bp) = builder.types.read_byte_product_of(value.value_type) {
        let anon_bytes = builder.types.tracked_slice(SliceElement.Byte, SliceBacking.Anonymous)
        if builder.types.is_byte_view_data(expected) {
            builder.emit_value(Operation.ProjectByteTail(src_bp, value.slot), anon_bytes, span)
            let bv = try builder.pop_value(span)
            if expected.is(anon_bytes) { return bv }
            builder.emit_value(Operation.Ext(ExtOp.make(3u8, expected, bv.slot)), expected, span)
            return try builder.pop_value(span)
        }
        if builder.types.is_text_data(expected) || (if let present(dst_bp) = builder.types.read_byte_product_of(expected) { !src_bp.is(dst_bp) } else { false }) {
            builder.emit_value(Operation.ProjectByteTail(src_bp, value.slot), anon_bytes, span)
            let bv = try builder.pop_value(span)
            builder.emit_value(Operation.Ext(ExtOp.make(3u8, expected, bv.slot)), expected, span)
            return try builder.pop_value(span)
        }
    }
    if builder.types.read_byte_product_of(expected).is_present() {
        if builder.types.is_text_data(value.value_type) {
            let anon_bytes = builder.types.tracked_slice(SliceElement.Byte, SliceBacking.Anonymous)
            builder.emit_value(Operation.TextBytes(value.slot), anon_bytes, span)
            let bv = try builder.pop_value(span)
            builder.emit_value(Operation.Ext(ExtOp.make(3u8, expected, bv.slot)), expected, span)
            return try builder.pop_value(span)
        }
        if builder.types.is_byte_view_data(value.value_type) || builder.types.byte_slice_pointer_of(value.value_type).is_present() {
            builder.emit_value(Operation.Ext(ExtOp.make(3u8, expected, value.slot)), expected, span)
            return try builder.pop_value(span)
        }
    }
    if builder.types.is_text_data(value.value_type) && builder.types.is_byte_view_data(expected) {
        let anon_bytes = builder.types.tracked_slice(SliceElement.Byte, SliceBacking.Anonymous)
        builder.emit_value(Operation.TextBytes(value.slot), anon_bytes, span)
        let bv = try builder.pop_value(span)
        if expected.is(anon_bytes) { return bv }
        builder.emit_value(Operation.Ext(ExtOp.make(3u8, expected, bv.slot)), expected, span)
        return try builder.pop_value(span)
    }
    if builder.types.is_byte_view_data(value.value_type) && builder.types.is_text_data(expected) {
        builder.emit_value(Operation.Ext(ExtOp.make(3u8, expected, value.slot)), expected, span)
        return try builder.pop_value(span)
    }
    if builder.types.byte_slice_pointer_of(value.value_type).is_present() {
        if builder.types.is_byte_view_data(expected) {
            let anon_bytes = builder.types.tracked_slice(SliceElement.Byte, SliceBacking.Anonymous)
            builder.emit_value(Operation.RawToByteSlice(value.slot), anon_bytes, span)
            let bv = try builder.pop_value(span)
            if expected.is(anon_bytes) { return bv }
            builder.emit_value(Operation.Ext(ExtOp.make(3u8, expected, bv.slot)), expected, span)
            return try builder.pop_value(span)
        }
        if builder.types.mutable_bytes_of(expected).is_present() || builder.types.tracked_slice_of(expected).is_present() {
            builder.emit_value(Operation.Ext(ExtOp.make(3u8, expected, value.slot)), expected, span)
            return try builder.pop_value(span)
        }
    }
    if is_compatible_coercion(builder.types, expected, value.value_type) { return value }
    throw LoweringError.Inconsistent(span)
}
