import alloc.vec.{ List }
import nylon_foundation.{ Span }
import nylon_frontend.{ CheckedModule }
import nylon_ir.{ ExtOp, Operation }
import nylon_types.{ Pointee, PointerAccess, Scalar, SliceBacking, SliceElement }
import super.super.{ Builder, LoweringError, UnsupportedReason, Value, unwrap_byte_list_chain, value_type }
import super.super.patterns.{ field_data_type }
import alloc.vec.{ with_capacity }
import nylon_ir.{ Arithmetic, Bitwise, Comparison, Terminator }
import nylon_types.{ CopyPayload, DataType, FieldType }
import super.super.{ lower_bytes_eq, owns_value, spill_store_value, store_builtin_scalar }
import super.super.places.{ lower_read_slice_element }


pub parent fn comparison_bytes<region r>(mut builder: Builder<region r>, read checked: List<CheckedModule>, operand: Value,
    at: Span): Value? throws LoweringError {
    if builder.types.is_byte_view_data(operand.value_type) || builder.types.is_text_data(operand.value_type) { return present(operand) }
    if let present(rp) = builder.types.read_byte_product_of(operand.value_type) {
        let anon_bytes = builder.types.tracked_slice(SliceElement.Byte, SliceBacking.Anonymous)
        builder.emit_value(Operation.ProjectByteTail(rp, operand.slot), anon_bytes, at)
        return present(try builder.pop_value(at))
    }
    let present(id) = builder.types.product_or_place(operand.value_type) else { return none }
    let present(chain) = take unwrap_byte_list_chain(checked, builder.types, id) else { return none }
    var place = try builder.read_value(operand, at)
    if builder.types.stored_type(place.value_type).is_none() {
        try builder.address(place, at)
        place = try builder.pop_value(at)
    }
    for index in 1usize..chain.len() {
        let outer = chain[index - 1usize]
        let inner = chain[index]
        builder.emit_value(Operation.ProjectStorage(outer, 0usize, place.slot), builder.types.place(Pointee.Product(inner), PointerAccess.Read), at)
        place = try builder.pop_value(at)
    }
    let list = chain[chain.len() - 1usize]
    let pointer = try field_data_type(mut builder.types, checked[list.module_index].products[list.index].fields[0usize].field_type, at)
    builder.emit_value(Operation.LoadField(list, 0usize, place.slot), pointer, at)
    let bytes = try builder.pop_value(at)
    builder.emit(Operation.LoadField(list, 1usize, place.slot), Scalar.Usize, at)
    let length = try builder.pop_value(at)
    let anon_bytes = builder.types.tracked_slice(SliceElement.Byte, SliceBacking.Anonymous)
    builder.emit_value(Operation.Ext(ExtOp.make(8u8, anon_bytes, bytes.slot, length.slot)), anon_bytes, at)
    present(try builder.pop_value(at))
}

pub parent fn finish_byte_comparison<region r>(mut builder: Builder<region r>, left: Value, right: Value, at: Span): Unit throws LoweringError {
    let result = try builder.pop_value(at)
    for operand in [right, left] {
        if operand.root.is_none() { continue }
        var bound = false
        for binding in builder.locals.as_slice() {
            if binding.value.root == operand.root { bound = true; break }
        }
        if !bound { builder.drop_value(operand, at) }
    }
    builder.values.push(result)
}

internal fn lower_value_eq<region r>(mut builder: Builder<region r>, read checked: List<CheckedModule>, left_in: Value, right_in: Value,
    want_eq: bool, at: Span): Unit throws LoweringError {
    var left = left_in
    var right = right_in
    if let present(lbytes) = try comparison_bytes(mut builder, checked, left, at),
        let present(rbytes) = try comparison_bytes(mut builder, checked, right, at) {
        try lower_bytes_eq(mut builder, lbytes, rbytes, want_eq, at)
        try finish_byte_comparison(mut builder, left, right, at)
        return
    }
    if let present(st) = builder.types.stored_type(left.value_type), !owns_value(checked, builder.types, st) {
        left = try builder.load(left, at)
    }
    if let present(st) = builder.types.stored_type(right.value_type), !owns_value(checked, builder.types, st) {
        right = try builder.load(right, at)
    }
    if let present(sc) = left.value_type.scalar() {
        let cmp = if want_eq { Comparison.Equal } else { Comparison.NotEqual }
        builder.emit(Operation.Compare(cmp, sc, left.slot, right.slot), Scalar.Bool, at)
        return
    }
    if let present(_) = builder.types.pointer_of(left.value_type) {
        builder.emit(Operation.PointerEqual(want_eq, left.slot, right.slot), Scalar.Bool, at)
        return
    }
    if let present(owner) = builder.types.enumeration_or_read_place(left.value_type) {
        let enum_def = read checked[owner.module_index].enumerations[owner.index]
        if !enum_def.has_payloads {
            if let present(tag) = enum_def.representation.tag() {
                let cmp = if want_eq { Comparison.Equal } else { Comparison.NotEqual }
                let l_tag = try builder.read_value(left, at)
                let r_tag = try builder.read_value(right, at)
                builder.emit(Operation.Cast(tag, tag, l_tag.slot), tag, at)
                let lt = try builder.pop_value(at)
                builder.emit(Operation.Cast(tag, tag, r_tag.slot), tag, at)
                let rt = try builder.pop_value(at)
                builder.emit(Operation.Compare(cmp, tag, lt.slot, rt.slot), Scalar.Bool, at)
                try finish_byte_comparison(mut builder, left_in, right_in, at)
                return
            }
            builder.emit(Operation.Boolean(want_eq), Scalar.Bool, at)
            return
        }
        var l_ev = left
        if l_ev.root.is_present() { l_ev = try builder.read_value(l_ev, at, false) }
        var r_ev = right
        if r_ev.root.is_present() { r_ev = try builder.read_value(r_ev, at, false) }
        let l_is_read = if let present(_) = builder.types.read_enumeration_place(l_ev.value_type) { true } else { false }
        let r_is_read = if let present(_) = builder.types.read_enumeration_place(r_ev.value_type) { true } else { false }
        let done = builder.continuation(present(DataType.from_scalar(Scalar.Bool)), at)
        let mismatch = builder.continuation(none, at)
        let base_vals = builder.values.len()
        for ordinal in 0usize..enum_def.variants.len() {
            let vtypes = read enum_def.variants[ordinal].types
            let l_ev_slot = l_ev.slot
            let l_ev_c = l_ev
            let r_ev_c = r_ev
            builder.values.push(l_ev_c)
            builder.values.push(r_ev_c)
            let l_ok = if l_is_read {
                var l_fields_ty = with_capacity<DataType>(vtypes.len())
                for fty in vtypes.as_slice() { l_fields_ty.push(if owns_value(checked, builder.types, fty) { builder.types.borrowed_field(fty) } else { fty }) }
                builder.continuation(none, at, false, take l_fields_ty)
            } else {
                let blk = builder.continuation(none, at)
                for fty in vtypes.as_slice() { builder.blocks[blk].parameters.push(fty) }
                blk
            }
            let next_ord = builder.continuation(none, at)
            let yes_e = builder.edge(l_ok)
            let no_e = builder.edge(next_ord)
            builder.values.truncate(base_vals)
            if l_is_read {
                builder.close(Terminator.BranchReadVariant(owner, ordinal, l_ev_slot, take yes_e, take no_e))
            } else {
                builder.close(Terminator.BranchVariant(owner, ordinal, l_ev_slot, take yes_e, take no_e))
            }
            if l_is_read { builder.enter(l_ok, vtypes.len()) } else { builder.enter(l_ok) }
            var l_fields = with_capacity<Value>(vtypes.len())
            for _ in 0usize..vtypes.len() { l_fields.push(try builder.pop_value(at)) }
            l_fields.reverse()
            let r_cur = try builder.pop_value(at)
            let _ = try builder.pop_value(at)
            let r_cur_slot = r_cur.slot
            for lf in l_fields.as_slice() { builder.values.push(lf) }
            let r_ok = if r_is_read {
                var r_fields_ty = with_capacity<DataType>(vtypes.len())
                for fty in vtypes.as_slice() { r_fields_ty.push(if owns_value(checked, builder.types, fty) { builder.types.borrowed_field(fty) } else { fty }) }
                builder.continuation(none, at, false, take r_fields_ty)
            } else {
                let blk = builder.continuation(none, at)
                for fty in vtypes.as_slice() { builder.blocks[blk].parameters.push(fty) }
                blk
            }
            let r_yes = builder.edge(r_ok)
            builder.values.truncate(base_vals)
            let r_no = builder.edge(mismatch)
            if r_is_read {
                builder.close(Terminator.BranchReadVariant(owner, ordinal, r_cur_slot, take r_yes, take r_no))
            } else {
                builder.close(Terminator.BranchVariant(owner, ordinal, r_cur_slot, take r_yes, take r_no))
            }
            if r_is_read { builder.enter(r_ok, vtypes.len()) } else { builder.enter(r_ok) }
            var r_fields = with_capacity<Value>(vtypes.len())
            for _ in 0usize..vtypes.len() { r_fields.push(try builder.pop_value(at)) }
            r_fields.reverse()
            var l_cur_fields = with_capacity<Value>(vtypes.len())
            for _ in 0usize..vtypes.len() { l_cur_fields.push(try builder.pop_value(at)) }
            l_cur_fields.reverse()
            var acc: Value? = none
            for fi in 0usize..vtypes.len() {
                let lf = l_cur_fields[fi]
                let rf = r_fields[fi]
                let rem = vtypes.len() - fi - 1usize
                for k in (fi + 1usize)..vtypes.len() {
                    let lk = l_cur_fields[k]
                    let rk = r_fields[k]
                    builder.values.push(lk)
                    builder.values.push(rk)
                }
                let has_prev = acc.is_present()
                if let present(prev) = acc { builder.values.push(prev) }
                try lower_value_eq(mut builder, checked, lf, rf, true, at)
                let feq = try builder.pop_value(at)
                if has_prev {
                    let prev = try builder.pop_value(at)
                    builder.emit(Operation.Bitwise(Bitwise.And, Scalar.Bool, prev.slot, feq.slot), Scalar.Bool, at)
                    acc = present(try builder.pop_value(at))
                } else {
                    acc = present(feq)
                }
                var rev_idx = vtypes.len()
                for _ in 0usize..rem {
                    rev_idx -= 1usize
                    r_fields[rev_idx] = try builder.pop_value(at)
                    l_cur_fields[rev_idx] = try builder.pop_value(at)
                }
            }
            if let present(eq_v) = acc {
                if want_eq {
                    builder.values.push(eq_v)
                } else {
                    builder.emit(Operation.Boolean(false), Scalar.Bool, at)
                    let f_v = try builder.pop_value(at)
                    builder.emit(Operation.Compare(Comparison.Equal, Scalar.Bool, eq_v.slot, f_v.slot), Scalar.Bool, at)
                }
            } else {
                builder.emit(Operation.Boolean(want_eq), Scalar.Bool, at)
            }
            let j_done = builder.edge(done)
            builder.close(Terminator.Jump(take j_done))
            builder.enter(next_ord)
            r_ev = try builder.pop_value(at)
            l_ev = try builder.pop_value(at)
            if ordinal + 1usize == enum_def.variants.len() {
                builder.emit(Operation.Boolean(!want_eq), Scalar.Bool, at)
                let j_last = builder.edge(done)
                builder.close(Terminator.Jump(take j_last))
            }
        }
        builder.enter(mismatch)
        builder.values.truncate(base_vals)
        builder.emit(Operation.Boolean(!want_eq), Scalar.Bool, at)
        let j_mis = builder.edge(done)
        builder.close(Terminator.Jump(take j_mis))
        builder.enter(done)
        for operand in [right_in, left_in] {
            if operand.root.is_none() { continue }
            var bound = false
            for binding in builder.locals.as_slice() {
                if binding.value.root == operand.root { bound = true; break }
            }
            if !bound { builder.drop_value(operand, at) }
        }
        return
    }
    if (builder.types.optional_payload_of(left.value_type).is_present() || (if let present((_, acc)) = builder.types.optional_cell_of(left.value_type), let PointerAccess.Mut = acc { true } else { false })) {
        var l_opt = left
        if l_opt.root.is_present(), let present(lp) = builder.types.optional_payload_of(l_opt.value_type) {
            if let CopyPayload.Product(_) = lp {
                try builder.borrow_owned_optional(l_opt, at)
                l_opt = try builder.pop_value(at)
            } else if let CopyPayload.Enumeration(eid) = lp, !checked[eid.module_index].enumerations[eid.index].copyable,
                let present(lr) = l_opt.root {
                builder.emit_value(Operation.BorrowOwned(lr, false), l_opt.value_type, at)
                let bv = try builder.pop_value(at)
                let re_ty = builder.types.optional_data(CopyPayload.ReadEnumeration(eid))
                builder.emit_value(Operation.Ext(ExtOp(26u8, 1u8, 1u8, Scalar.Unit, eid.module_index, eid.index, bv.slot, eid.module_index, eid.index)), re_ty, at)
                l_opt = try builder.pop_value(at)
            } else if let present(lr) = l_opt.root {
                builder.emit_value(Operation.BorrowOwned(lr, false), l_opt.value_type, at)
                let bv = try builder.pop_value(at)
                builder.emit_value(Operation.Ext(ExtOp.make(5u8, l_opt.value_type, bv.slot)), l_opt.value_type, at)
                l_opt = try builder.pop_value(at)
            }
        }
        var r_opt = right
        if r_opt.root.is_present(), let present(rp) = builder.types.optional_payload_of(r_opt.value_type) {
            if let CopyPayload.Product(_) = rp {
                try builder.borrow_owned_optional(r_opt, at)
                r_opt = try builder.pop_value(at)
            } else if let CopyPayload.Enumeration(eid) = rp, !checked[eid.module_index].enumerations[eid.index].copyable,
                let present(rr) = r_opt.root {
                builder.emit_value(Operation.BorrowOwned(rr, false), r_opt.value_type, at)
                let bv = try builder.pop_value(at)
                let re_ty = builder.types.optional_data(CopyPayload.ReadEnumeration(eid))
                builder.emit_value(Operation.Ext(ExtOp(26u8, 1u8, 1u8, Scalar.Unit, eid.module_index, eid.index, bv.slot, eid.module_index, eid.index)), re_ty, at)
                r_opt = try builder.pop_value(at)
            } else if let present(rr) = r_opt.root {
                builder.emit_value(Operation.BorrowOwned(rr, false), r_opt.value_type, at)
                let bv = try builder.pop_value(at)
                builder.emit_value(Operation.Ext(ExtOp.make(5u8, r_opt.value_type, bv.slot)), r_opt.value_type, at)
                r_opt = try builder.pop_value(at)
            }
        }
        if let present((lp, acc)) = builder.types.optional_cell_of(l_opt.value_type), let PointerAccess.Mut = acc, let present(CopyPayload.ReadProduct(rp)) = builder.types.optional_payload_of(r_opt.value_type) {
            let opt_ty = builder.types.optional_data(CopyPayload.ReadProduct(lp))
            builder.emit_value(Operation.Ext(ExtOp(26u8, 0u8, 1u8, Scalar.Unit, lp.module_index, lp.index, l_opt.slot, lp.module_index, lp.index)), opt_ty, at)
            l_opt = try builder.pop_value(at)
        }
        if let present((rp, acc)) = builder.types.optional_cell_of(r_opt.value_type), let PointerAccess.Mut = acc, let present(CopyPayload.ReadProduct(lp)) = builder.types.optional_payload_of(l_opt.value_type) {
            let opt_ty = builder.types.optional_data(CopyPayload.ReadProduct(rp))
            builder.emit_value(Operation.Ext(ExtOp(26u8, 0u8, 1u8, Scalar.Unit, rp.module_index, rp.index, r_opt.slot, rp.module_index, rp.index)), opt_ty, at)
            r_opt = try builder.pop_value(at)
        }
        let done = builder.continuation(present(DataType.from_scalar(Scalar.Bool)), at)
        let base_vals = builder.values.len()
        builder.values.push(r_opt)
        let l_some = if let present((prod, acc)) = builder.types.optional_cell_of(l_opt.value_type), let PointerAccess.Mut = acc {
            builder.continuation(none, at, false, alloc.vec.from_array([builder.types.place(Pointee.Product(prod), PointerAccess.Read)]))
        } else if let present(lp) = builder.types.optional_payload_of(l_opt.value_type) {
            builder.continuation(present(builder.types.copy_value_type(lp)), at)
        } else { throw LoweringError.Inconsistent(at) }
        let l_none = builder.continuation(none, at)
        let l_some_e = builder.edge(l_some)
        let l_none_e = builder.edge(l_none)
        builder.values.truncate(base_vals)
        if let present((prod, acc)) = builder.types.optional_cell_of(l_opt.value_type), let PointerAccess.Mut = acc {
            builder.close(Terminator.BranchOptionalCell(prod, l_opt.slot, take l_some_e, take l_none_e))
        } else if let present(lp) = builder.types.optional_payload_of(l_opt.value_type) {
            builder.close(Terminator.SwitchOptional(lp, l_opt.slot, take l_some_e, take l_none_e))
        } else { throw LoweringError.Inconsistent(at) }
        builder.enter(l_none)
        let rn0 = builder.values[base_vals]
        builder.values.truncate(base_vals)
        let rn_some = if let present((prod, acc)) = builder.types.optional_cell_of(rn0.value_type), let PointerAccess.Mut = acc {
            builder.continuation(none, at, false, alloc.vec.from_array([builder.types.place(Pointee.Product(prod), PointerAccess.Read)]))
        } else if let present(rp) = builder.types.optional_payload_of(rn0.value_type) {
            builder.continuation(present(builder.types.copy_value_type(rp)), at)
        } else { throw LoweringError.Inconsistent(at) }
        let rn_none = builder.continuation(none, at)
        let e_rns = builder.edge(rn_some)
        let e_rnn = builder.edge(rn_none)
        if let present((prod, acc)) = builder.types.optional_cell_of(rn0.value_type), let PointerAccess.Mut = acc {
            builder.close(Terminator.BranchOptionalCell(prod, rn0.slot, take e_rns, take e_rnn))
        } else if let present(rp) = builder.types.optional_payload_of(rn0.value_type) {
            builder.close(Terminator.SwitchOptional(rp, rn0.slot, take e_rns, take e_rnn))
        } else { throw LoweringError.Inconsistent(at) }
        builder.enter(rn_some)
        let _ = try builder.pop_value(at)
        builder.emit(Operation.Boolean(!want_eq), Scalar.Bool, at)
        let j1 = builder.edge(done)
        builder.close(Terminator.Jump(take j1))
        builder.enter(rn_none)
        builder.emit(Operation.Boolean(want_eq), Scalar.Bool, at)
        let j2 = builder.edge(done)
        builder.close(Terminator.Jump(take j2))
        if let present((_, acc)) = builder.types.optional_cell_of(l_opt.value_type), let PointerAccess.Mut = acc { builder.enter(l_some, 1usize) } else { builder.enter(l_some) }
        let lv = try builder.pop_value(at)
        let rs0 = builder.values[base_vals]
        builder.values.truncate(base_vals)
        let rs_none = builder.continuation(none, at)
        builder.values.push(lv)
        let rs_some = if let present((prod, acc)) = builder.types.optional_cell_of(rs0.value_type), let PointerAccess.Mut = acc {
            builder.continuation(none, at, false, alloc.vec.from_array([builder.types.place(Pointee.Product(prod), PointerAccess.Read)]))
        } else if let present(rp) = builder.types.optional_payload_of(rs0.value_type) {
            builder.continuation(present(builder.types.copy_value_type(rp)), at)
        } else { throw LoweringError.Inconsistent(at) }
        let e_rss = builder.edge(rs_some)
        builder.values.truncate(base_vals)
        let e_rsn = builder.edge(rs_none)
        if let present((prod, acc)) = builder.types.optional_cell_of(rs0.value_type), let PointerAccess.Mut = acc {
            builder.close(Terminator.BranchOptionalCell(prod, rs0.slot, take e_rss, take e_rsn))
        } else if let present(rp) = builder.types.optional_payload_of(rs0.value_type) {
            builder.close(Terminator.SwitchOptional(rp, rs0.slot, take e_rss, take e_rsn))
        } else { throw LoweringError.Inconsistent(at) }
        builder.enter(rs_none)
        builder.emit(Operation.Boolean(!want_eq), Scalar.Bool, at)
        let j3 = builder.edge(done)
        builder.close(Terminator.Jump(take j3))
        if let present((_, acc)) = builder.types.optional_cell_of(rs0.value_type), let PointerAccess.Mut = acc { builder.enter(rs_some, 1usize) } else { builder.enter(rs_some) }
        let rv = try builder.pop_value(at)
        let lv2 = builder.values[base_vals]
        builder.values.truncate(base_vals)
        try lower_value_eq(mut builder, checked, lv2, rv, want_eq, at)
        let j4 = builder.edge(done)
        builder.close(Terminator.Jump(take j4))
        builder.enter(done)
        for operand in [right_in, left_in] {
            if operand.root.is_none() { continue }
            var bound = false
            for binding in builder.locals.as_slice() {
                if binding.value.root == operand.root { bound = true; break }
            }
            if !bound { builder.drop_value(operand, at) }
        }
        return
    }
    if let present(out_ty) = builder.types.outcome_of(left.value_type) {
        var l_out = left
        if let present(lr) = l_out.root {
            builder.emit_value(Operation.BorrowOwned(lr, false), l_out.value_type, at)
            let bv = try builder.pop_value(at)
            builder.emit_value(Operation.Ext(ExtOp.make(5u8, l_out.value_type, bv.slot)), l_out.value_type, at)
            l_out = try builder.pop_value(at)
        }
        var r_out = right
        if let present(rr) = r_out.root {
            builder.emit_value(Operation.BorrowOwned(rr, false), r_out.value_type, at)
            let bv = try builder.pop_value(at)
            builder.emit_value(Operation.Ext(ExtOp.make(5u8, r_out.value_type, bv.slot)), r_out.value_type, at)
            r_out = try builder.pop_value(at)
        }
        let ok_ty = builder.types.effect_value_type(out_ty.ok)
        let err_ty = builder.types.effect_value_type(out_ty.err)
        let done = builder.continuation(present(DataType.from_scalar(Scalar.Bool)), at)
        let base_vals = builder.values.len()
        builder.values.push(r_out)
        let l_ok = builder.continuation(present(ok_ty), at)
        let l_err = builder.continuation(present(err_ty), at)
        let e_lok = builder.edge(l_ok)
        let e_lerr = builder.edge(l_err)
        builder.values.truncate(base_vals)
        builder.close(Terminator.SwitchOutcome(out_ty, l_out.slot, take e_lok, take e_lerr))
        builder.enter(l_ok)
        let lok_v = try builder.pop_value(at)
        let ro_0 = builder.values[base_vals]
        builder.values.truncate(base_vals)
        builder.values.push(lok_v)
        let rok_blk = builder.continuation(present(ok_ty), at)
        let rerr_blk = builder.continuation(present(err_ty), at)
        let e_rok = builder.edge(rok_blk)
        builder.values.truncate(base_vals)
        let e_rerr = builder.edge(rerr_blk)
        builder.close(Terminator.SwitchOutcome(out_ty, ro_0.slot, take e_rok, take e_rerr))
        builder.enter(rerr_blk)
        let _ = try builder.pop_value(at)
        builder.emit(Operation.Boolean(!want_eq), Scalar.Bool, at)
        let j_o1 = builder.edge(done)
        builder.close(Terminator.Jump(take j_o1))
        builder.enter(rok_blk)
        let rok_v = try builder.pop_value(at)
        let lok_v2 = builder.values[base_vals]
        builder.values.truncate(base_vals)
        try lower_value_eq(mut builder, checked, lok_v2, rok_v, want_eq, at)
        let j_o2 = builder.edge(done)
        builder.close(Terminator.Jump(take j_o2))
        builder.enter(l_err)
        let lerr_v = try builder.pop_value(at)
        let ro_1 = builder.values[base_vals]
        builder.values.truncate(base_vals)
        builder.values.push(lerr_v)
        let rok_blk2 = builder.continuation(present(ok_ty), at)
        let rerr_blk2 = builder.continuation(present(err_ty), at)
        let e_rok2 = builder.edge(rok_blk2)
        builder.values.truncate(base_vals)
        let e_rerr2 = builder.edge(rerr_blk2)
        builder.close(Terminator.SwitchOutcome(out_ty, ro_1.slot, take e_rok2, take e_rerr2))
        builder.enter(rok_blk2)
        let _ = try builder.pop_value(at)
        builder.emit(Operation.Boolean(!want_eq), Scalar.Bool, at)
        let j_e1 = builder.edge(done)
        builder.close(Terminator.Jump(take j_e1))
        builder.enter(rerr_blk2)
        let rerr_v = try builder.pop_value(at)
        let lerr_v2 = builder.values[base_vals]
        builder.values.truncate(base_vals)
        try lower_value_eq(mut builder, checked, lerr_v2, rerr_v, want_eq, at)
        let j_e2 = builder.edge(done)
        builder.close(Terminator.Jump(take j_e2))
        builder.enter(done)
        for operand in [right_in, left_in] {
            if operand.root.is_none() { continue }
            var bound = false
            for binding in builder.locals.as_slice() {
                if binding.value.root == operand.root { bound = true; break }
            }
            if !bound { builder.drop_value(operand, at) }
        }
        return
    }
    if let present(arr) = builder.types.array_or_place(left.value_type) {
        if arr.count == 0usize {
            builder.emit(Operation.Boolean(want_eq), Scalar.Bool, at)
            return
        }
        builder.emit(Operation.Integer(Scalar.Usize, arr.count as u128), Scalar.Usize, at)
        let total = try builder.pop_value(at)
        builder.emit(Operation.Integer(Scalar.Usize, 0u128), Scalar.Usize, at)
        let zero = try builder.pop_value(at)
        let done = builder.continuation(present(DataType.from_scalar(Scalar.Bool)), at)
        let mismatch = builder.continuation(none, at)
        let base_vals = builder.values.len()
        builder.values.push(zero)
        builder.values.push(total)
        builder.values.push(left)
        builder.values.push(right)
        let header = builder.continuation(none, at)
        let go_hdr = builder.edge(header)
        builder.close(Terminator.Jump(take go_hdr))
        builder.enter(header)
        let cur_i = builder.values[base_vals]
        let cur_n = builder.values[base_vals + 1usize]
        builder.emit(Operation.Compare(Comparison.Less, Scalar.Usize, cur_i.slot, cur_n.slot), Scalar.Bool, at)
        let in_b = try builder.pop_value(at)
        let step_blk = builder.continuation(none, at)
        let go_step = builder.edge(step_blk)
        builder.values.truncate(base_vals)
        let eq_blk = builder.continuation(none, at)
        let go_eq = builder.edge(eq_blk)
        builder.close(Terminator.Branch(in_b.slot, take go_step, take go_eq))
        builder.enter(step_blk)
        let s_i = builder.values[base_vals]
        let s_n = builder.values[base_vals + 1usize]
        let s_lhs = builder.values[base_vals + 2usize]
        let s_rhs = builder.values[base_vals + 3usize]
        builder.emit_value(Operation.SliceIndex(s_lhs.slot, s_i.slot, Scalar.Usize, DataType.from_scalar(arr.element), false), DataType.from_scalar(arr.element), at)
        let lv = try builder.pop_value(at)
        builder.emit_value(Operation.SliceIndex(s_rhs.slot, s_i.slot, Scalar.Usize, DataType.from_scalar(arr.element), false), DataType.from_scalar(arr.element), at)
        let rv = try builder.pop_value(at)
        builder.emit(Operation.Compare(Comparison.Equal, arr.element, lv.slot, rv.slot), Scalar.Bool, at)
        let b_eq = try builder.pop_value(at)
        builder.emit(Operation.Integer(Scalar.Usize, 1u128), Scalar.Usize, at)
        let one = try builder.pop_value(at)
        builder.emit(Operation.Arithmetic(Arithmetic.Add, Scalar.Usize, s_i.slot, one.slot), Scalar.Usize, at)
        let next_i = try builder.pop_value(at)
        builder.values.truncate(base_vals)
        let go_bad = builder.edge(mismatch)
        builder.values.push(next_i)
        builder.values.push(s_n)
        builder.values.push(s_lhs)
        builder.values.push(s_rhs)
        let go_next = builder.edge(header)
        builder.close(Terminator.Branch(b_eq.slot, take go_next, take go_bad))
        builder.enter(mismatch)
        builder.emit(Operation.Boolean(!want_eq), Scalar.Bool, at)
        let e1 = builder.edge(done)
        builder.close(Terminator.Jump(take e1))
        builder.enter(eq_blk)
        builder.emit(Operation.Boolean(want_eq), Scalar.Bool, at)
        let e2 = builder.edge(done)
        builder.close(Terminator.Jump(take e2))
        builder.enter(done)
        return
    }
    if let present(acc) = builder.types.byte_slice_pointer_of(left.value_type) {
        let ptr_ty = nylon_types.ThinPointer(acc, Pointee.Scalar(Scalar.U8))
        let ptr_dt = builder.types.thin_pointer(ptr_ty)
        builder.emit_value(Operation.Ext(ExtOp.make(25u8, ptr_dt, left.slot)), ptr_dt, at)
        let lp = try builder.pop_value(at)
        builder.emit_value(Operation.Ext(ExtOp.make(25u8, ptr_dt, right.slot)), ptr_dt, at)
        let rp = try builder.pop_value(at)
        builder.emit_value(Operation.NullPointer(ptr_ty), ptr_dt, at)
        let np = try builder.pop_value(at)
        builder.emit(Operation.PointerEqual(true, lp.slot, np.slot), Scalar.Bool, at)
        let l_null = try builder.pop_value(at)
        builder.emit(Operation.PointerEqual(true, rp.slot, np.slot), Scalar.Bool, at)
        let r_null = try builder.pop_value(at)
        let done = builder.continuation(present(DataType.from_scalar(Scalar.Bool)), at)
        let base_vals = builder.values.len()
        builder.values.push(r_null)
        builder.values.push(left)
        builder.values.push(right)
        let l_null_blk = builder.continuation(none, at)
        let l_nonnull_blk = builder.continuation(none, at)
        let go_ln = builder.edge(l_null_blk)
        let go_lnn = builder.edge(l_nonnull_blk)
        builder.values.truncate(base_vals)
        builder.close(Terminator.Branch(l_null.slot, take go_ln, take go_lnn))
        builder.enter(l_null_blk)
        let rn1 = builder.values[base_vals]
        builder.values.truncate(base_vals)
        let both_null = builder.continuation(none, at)
        let one_null = builder.continuation(none, at)
        let go_bn = builder.edge(both_null)
        let go_on = builder.edge(one_null)
        builder.close(Terminator.Branch(rn1.slot, take go_bn, take go_on))
        builder.enter(both_null)
        builder.emit(Operation.Boolean(want_eq), Scalar.Bool, at)
        let e_bn = builder.edge(done)
        builder.close(Terminator.Jump(take e_bn))
        builder.enter(l_nonnull_blk)
        let rn2 = builder.values[base_vals]
        let l2 = builder.values[base_vals + 1usize]
        let r2 = builder.values[base_vals + 2usize]
        builder.values.truncate(base_vals)
        builder.values.push(l2)
        builder.values.push(r2)
        let both_nonnull = builder.continuation(none, at)
        let go_bnn = builder.edge(both_nonnull)
        builder.values.truncate(base_vals)
        let go_on2 = builder.edge(one_null)
        builder.close(Terminator.Branch(rn2.slot, take go_on2, take go_bnn))
        builder.enter(one_null)
        builder.emit(Operation.Boolean(!want_eq), Scalar.Bool, at)
        let e_on = builder.edge(done)
        builder.close(Terminator.Jump(take e_on))
        builder.enter(both_nonnull)
        let lb_raw = try builder.pop_value(at)
        let rb_raw = try builder.pop_value(at)
        let anon_bytes = builder.types.tracked_slice(SliceElement.Byte, SliceBacking.Anonymous)
        builder.emit_value(Operation.RawToByteSlice(lb_raw.slot), anon_bytes, at)
        let lb_s = try builder.pop_value(at)
        builder.emit_value(Operation.RawToByteSlice(rb_raw.slot), anon_bytes, at)
        let rb_s = try builder.pop_value(at)
        try lower_bytes_eq(mut builder, lb_s, rb_s, want_eq, at)
        let e_bnn = builder.edge(done)
        builder.close(Terminator.Jump(take e_bnn))
        builder.enter(done)
        return
    }
    if let present(elem_ty) = builder.types.slice_element_of(left.value_type) {
        builder.emit(Operation.SliceLength(left.slot), Scalar.Usize, at)
        let llen = try builder.pop_value(at)
        builder.emit(Operation.SliceLength(right.slot), Scalar.Usize, at)
        let rlen = try builder.pop_value(at)
        builder.emit(Operation.Compare(Comparison.Equal, Scalar.Usize, llen.slot, rlen.slot), Scalar.Bool, at)
        let same_len = try builder.pop_value(at)
        let done = builder.continuation(present(DataType.from_scalar(Scalar.Bool)), at)
        let mismatch = builder.continuation(none, at)
        builder.emit(Operation.Integer(Scalar.Usize, 0u128), Scalar.Usize, at)
        let zero = try builder.pop_value(at)
        let base_vals = builder.values.len()
        let no_len = builder.edge(mismatch)
        builder.values.push(zero)
        builder.values.push(llen)
        builder.values.push(left)
        builder.values.push(right)
        let header = builder.continuation(none, at)
        let go_loop = builder.edge(header)
        builder.close(Terminator.Branch(same_len.slot, take go_loop, take no_len))
        builder.enter(header)
        let cur_i = builder.values[base_vals]
        let cur_len = builder.values[base_vals + 1usize]
        builder.emit(Operation.Compare(Comparison.Less, Scalar.Usize, cur_i.slot, cur_len.slot), Scalar.Bool, at)
        let in_bounds = try builder.pop_value(at)
        let step_blk = builder.continuation(none, at)
        let go_step = builder.edge(step_blk)
        builder.values.truncate(base_vals)
        let eq_blk = builder.continuation(none, at)
        let go_eq = builder.edge(eq_blk)
        builder.close(Terminator.Branch(in_bounds.slot, take go_step, take go_eq))
        builder.enter(step_blk)
        let s_i = builder.values[base_vals]
        let s_len = builder.values[base_vals + 1usize]
        let s_lhs = builder.values[base_vals + 2usize]
        let s_rhs = builder.values[base_vals + 3usize]
        let (li, ri) = if let present(ep) = builder.types.product_of(elem_ty) {
            builder.emit_value(Operation.Ext(ExtOp(21u8, 0u8, 1u8, Scalar.Unit, ep.module_index, ep.index, s_lhs.slot, s_i.slot, 0usize)), builder.types.place(Pointee.Product(ep), PointerAccess.Read), at)
            let lv = try builder.pop_value(at)
            builder.emit_value(Operation.Ext(ExtOp(21u8, 0u8, 1u8, Scalar.Unit, ep.module_index, ep.index, s_rhs.slot, s_i.slot, 0usize)), builder.types.place(Pointee.Product(ep), PointerAccess.Read), at)
            (lv, try builder.pop_value(at))
        } else if owns_value(checked, builder.types, elem_ty),
            builder.types.enumeration_of(elem_ty).is_none(),
            (if let present(CopyPayload.Store(_)) = builder.types.optional_payload_of(elem_ty) { true }
             else if builder.types.array_of(elem_ty).is_none() && builder.types.optional_payload_of(elem_ty).is_none() && builder.types.outcome_of(elem_ty).is_none() &&
                 builder.types.text_backing_of(elem_ty).is_none() && builder.types.mutable_bytes_of(elem_ty).is_none() &&
                 builder.types.tracked_slice_of(elem_ty).is_none() && builder.types.region_product_of(elem_ty).is_none() &&
                 builder.types.exclusive_byte_descriptor_of(elem_ty).is_none(), let DataType.Store(_) = elem_ty { true }
             else { false }) {
            try lower_read_slice_element(mut builder, checked, s_lhs, s_i, elem_ty, at)
            let lv = try builder.pop_value(at)
            try lower_read_slice_element(mut builder, checked, s_rhs, s_i, elem_ty, at)
            (lv, try builder.pop_value(at))
        } else {
            let read_ty = if owns_value(checked, builder.types, elem_ty) { builder.types.borrowed_field(elem_ty) } else { elem_ty }
            builder.emit_value(Operation.SliceIndex(s_lhs.slot, s_i.slot, Scalar.Usize, read_ty, false), read_ty, at)
            let lv = try builder.pop_value(at)
            builder.emit_value(Operation.SliceIndex(s_rhs.slot, s_i.slot, Scalar.Usize, read_ty, false), read_ty, at)
            (lv, try builder.pop_value(at))
        }
        try lower_value_eq(mut builder, checked, li, ri, true, at)
        let b_eq = try builder.pop_value(at)
        builder.emit(Operation.Integer(Scalar.Usize, 1u128), Scalar.Usize, at)
        let one = try builder.pop_value(at)
        builder.emit(Operation.Arithmetic(Arithmetic.Add, Scalar.Usize, s_i.slot, one.slot), Scalar.Usize, at)
        let next_i = try builder.pop_value(at)
        builder.values.truncate(base_vals)
        let go_bad = builder.edge(mismatch)
        builder.values.push(next_i)
        builder.values.push(s_len)
        builder.values.push(s_lhs)
        builder.values.push(s_rhs)
        let go_next = builder.edge(header)
        builder.close(Terminator.Branch(b_eq.slot, take go_next, take go_bad))
        builder.enter(mismatch)
        builder.emit(Operation.Boolean(!want_eq), Scalar.Bool, at)
        let e1 = builder.edge(done)
        builder.close(Terminator.Jump(take e1))
        builder.enter(eq_blk)
        builder.emit(Operation.Boolean(want_eq), Scalar.Bool, at)
        let e2 = builder.edge(done)
        builder.close(Terminator.Jump(take e2))
        builder.enter(done)
        return
    }
    if let present(p) = builder.types.product_or_place(left.value_type) {
        let fields = read checked[p.module_index].products[p.index].fields
        if checked[p.module_index].products[p.index].name.as_slice() == b"List" && fields.len() == 4usize &&
            fields[0usize].name.as_slice() == b"ptr" && fields[1usize].name.as_slice() == b"len" &&
            fields[2usize].name.as_slice() == b"cap" && fields[3usize].name.as_slice() == b"a",
            let present(fpt) = builder.types.field_pointer_of(fields[0usize].field_type),
            let FieldType.Store(ft1) = fields[1usize].field_type, DataType.Store(ft1).is_scalar(Scalar.Usize),
            let FieldType.Store(ft2) = fields[2usize].field_type, DataType.Store(ft2).is_scalar(Scalar.Usize) {
            let elem_pt = fpt.pointee
            var l_pl = try builder.read_value(left, at)
            if builder.types.stored_type(l_pl.value_type).is_none() {
                try builder.address(l_pl, at)
                l_pl = try builder.pop_value(at)
            }
            var r_pl = try builder.read_value(right, at)
            if builder.types.stored_type(r_pl.value_type).is_none() {
                try builder.address(r_pl, at)
                r_pl = try builder.pop_value(at)
            }
            let ptr_dt = try field_data_type(mut builder.types, fields[0usize].field_type, at)
            builder.emit_value(Operation.LoadField(p, 0usize, l_pl.slot), ptr_dt, at)
            let l_ptr = try builder.pop_value(at)
            builder.emit_value(Operation.LoadField(p, 1usize, l_pl.slot), DataType.from_scalar(Scalar.Usize), at)
            let l_len = try builder.pop_value(at)
            builder.emit_value(Operation.LoadField(p, 0usize, r_pl.slot), ptr_dt, at)
            let r_ptr = try builder.pop_value(at)
            builder.emit_value(Operation.LoadField(p, 1usize, r_pl.slot), DataType.from_scalar(Scalar.Usize), at)
            let r_len = try builder.pop_value(at)
            builder.emit(Operation.Compare(Comparison.Equal, Scalar.Usize, l_len.slot, r_len.slot), Scalar.Bool, at)
            let same_len = try builder.pop_value(at)
            let done = builder.continuation(present(DataType.from_scalar(Scalar.Bool)), at)
            let mismatch = builder.continuation(none, at)
            builder.emit(Operation.Integer(Scalar.Usize, 0u128), Scalar.Usize, at)
            let zero = try builder.pop_value(at)
            let base_vals = builder.values.len()
            let no_len = builder.edge(mismatch)
            builder.values.push(zero)
            builder.values.push(l_len)
            builder.values.push(l_ptr)
            builder.values.push(r_ptr)
            let header = builder.continuation(none, at)
            let go_loop = builder.edge(header)
            builder.close(Terminator.Branch(same_len.slot, take go_loop, take no_len))
            builder.enter(header)
            let cur_i = builder.values[base_vals]
            let cur_len = builder.values[base_vals + 1usize]
            builder.emit(Operation.Compare(Comparison.Less, Scalar.Usize, cur_i.slot, cur_len.slot), Scalar.Bool, at)
            let in_bounds = try builder.pop_value(at)
            let step_blk = builder.continuation(none, at)
            let go_step = builder.edge(step_blk)
            builder.values.truncate(base_vals)
            let eq_blk = builder.continuation(none, at)
            let go_eq = builder.edge(eq_blk)
            builder.close(Terminator.Branch(in_bounds.slot, take go_step, take go_eq))
            builder.enter(step_blk)
            let s_i = builder.values[base_vals]
            let s_len = builder.values[base_vals + 1usize]
            let s_lp = builder.values[base_vals + 2usize]
            let s_rp = builder.values[base_vals + 3usize]
            let elem_ty = builder.types.pointee_value_type(elem_pt)
            builder.emit_value(Operation.Ext(ExtOp.make(4u8, elem_ty, s_lp.slot, s_i.slot)), ptr_dt, at)
            let lep = try builder.pop_value(at)
            builder.emit_value(Operation.Ext(ExtOp.make(4u8, elem_ty, s_rp.slot, s_i.slot)), ptr_dt, at)
            let rep = try builder.pop_value(at)
            let (li, ri) = if let present(ep) = builder.types.product_of(elem_ty) {
                let rp_ty = builder.types.place(Pointee.Product(ep), PointerAccess.Read)
                builder.emit_value(Operation.Ext(ExtOp.make(3u8, rp_ty, lep.slot)), rp_ty, at)
                let lv = try builder.pop_value(at)
                builder.emit_value(Operation.Ext(ExtOp.make(3u8, rp_ty, rep.slot)), rp_ty, at)
                (lv, try builder.pop_value(at))
            } else if let present(ee) = builder.types.enumeration_of(elem_ty), owns_value(checked, builder.types, elem_ty) {
                let re_ty = builder.types.place(Pointee.Enumeration(ee), PointerAccess.Read)
                builder.emit_value(Operation.Ext(ExtOp.make(3u8, re_ty, lep.slot)), re_ty, at)
                let lv = try builder.pop_value(at)
                builder.emit_value(Operation.Ext(ExtOp.make(3u8, re_ty, rep.slot)), re_ty, at)
                (lv, try builder.pop_value(at))
            } else {
                builder.emit_value(Operation.Ext(ExtOp.make(5u8, elem_ty, lep.slot)), elem_ty, at)
                let lv = try builder.pop_value(at)
                builder.emit_value(Operation.Ext(ExtOp.make(5u8, elem_ty, rep.slot)), elem_ty, at)
                (lv, try builder.pop_value(at))
            }
            try lower_value_eq(mut builder, checked, li, ri, true, at)
            let b_eq = try builder.pop_value(at)
            builder.emit(Operation.Integer(Scalar.Usize, 1u128), Scalar.Usize, at)
            let one = try builder.pop_value(at)
            builder.emit(Operation.Arithmetic(Arithmetic.Add, Scalar.Usize, s_i.slot, one.slot), Scalar.Usize, at)
            let next_i = try builder.pop_value(at)
            builder.values.truncate(base_vals)
            let go_bad = builder.edge(mismatch)
            builder.values.push(next_i)
            builder.values.push(s_len)
            builder.values.push(s_lp)
            builder.values.push(s_rp)
            let go_next = builder.edge(header)
            builder.close(Terminator.Branch(b_eq.slot, take go_next, take go_bad))
            builder.enter(mismatch)
            builder.emit(Operation.Boolean(!want_eq), Scalar.Bool, at)
            let e1 = builder.edge(done)
            builder.close(Terminator.Jump(take e1))
            builder.enter(eq_blk)
            builder.emit(Operation.Boolean(want_eq), Scalar.Bool, at)
            let e2 = builder.edge(done)
            builder.close(Terminator.Jump(take e2))
            builder.enter(done)
            return
        }
        if fields.is_empty() {
            builder.emit(Operation.Boolean(want_eq), Scalar.Bool, at)
            return
        }
        var l_base = try builder.read_value(left, at)
        if builder.types.stored_type(l_base.value_type).is_none() && !checked[p.module_index].products[p.index].copyable {
            try builder.address(l_base, at)
            l_base = try builder.pop_value(at)
        }
        let l_is_place = builder.types.stored_type(l_base.value_type).is_present()
        var r_base = try builder.read_value(right, at)
        if builder.types.stored_type(r_base.value_type).is_none() && !checked[p.module_index].products[p.index].copyable {
            try builder.address(r_base, at)
            r_base = try builder.pop_value(at)
        }
        let r_is_place = builder.types.stored_type(r_base.value_type).is_present()
        var acc: Value? = none
        for fi in 0usize..fields.len() {
            let fdt = try field_data_type(mut builder.types, fields[fi].field_type, at)
            let lf = if l_is_place {
                if let present(fp) = builder.types.product_of(fdt), !checked[fp.module_index].products[fp.index].copyable {
                    builder.emit_value(Operation.ProjectStorage(p, fi, l_base.slot), builder.types.place(Pointee.Product(fp), PointerAccess.Read), at)
                    try builder.pop_value(at)
                } else if let present(fe) = builder.types.enumeration_of(fdt), !checked[fe.module_index].enumerations[fe.index].copyable {
                    builder.emit_value(Operation.ProjectStorage(p, fi, l_base.slot), builder.types.place(Pointee.Enumeration(fe), PointerAccess.Read), at)
                    try builder.pop_value(at)
                } else if let present(arr) = builder.types.array_of(fdt) {
                    builder.emit_value(Operation.ProjectStorage(p, fi, l_base.slot), builder.types.place(Pointee.Array(arr), PointerAccess.Read), at)
                    try builder.pop_value(at)
                } else if let present(CopyPayload.Product(op)) = builder.types.optional_payload_of(fdt), !checked[op.module_index].products[op.index].copyable {
                    builder.emit_value(Operation.ProjectOptionalField(op, p, fi, l_base.slot), builder.types.optional_cell(op, PointerAccess.Mut), at)
                    try builder.pop_value(at)
                } else {
                    builder.emit_value(Operation.LoadField(p, fi, l_base.slot), fdt, at)
                    try builder.pop_value(at)
                }
            } else {
                builder.emit_value(Operation.Project(p, fi, l_base.slot), fdt, at)
                try builder.pop_value(at)
            }
            let rf = if r_is_place {
                if let present(fp) = builder.types.product_of(fdt), !checked[fp.module_index].products[fp.index].copyable {
                    builder.emit_value(Operation.ProjectStorage(p, fi, r_base.slot), builder.types.place(Pointee.Product(fp), PointerAccess.Read), at)
                    try builder.pop_value(at)
                } else if let present(fe) = builder.types.enumeration_of(fdt), !checked[fe.module_index].enumerations[fe.index].copyable {
                    builder.emit_value(Operation.ProjectStorage(p, fi, r_base.slot), builder.types.place(Pointee.Enumeration(fe), PointerAccess.Read), at)
                    try builder.pop_value(at)
                } else if let present(arr) = builder.types.array_of(fdt) {
                    builder.emit_value(Operation.ProjectStorage(p, fi, r_base.slot), builder.types.place(Pointee.Array(arr), PointerAccess.Read), at)
                    try builder.pop_value(at)
                } else if let present(CopyPayload.Product(op)) = builder.types.optional_payload_of(fdt), !checked[op.module_index].products[op.index].copyable {
                    builder.emit_value(Operation.ProjectOptionalField(op, p, fi, r_base.slot), builder.types.optional_cell(op, PointerAccess.Mut), at)
                    try builder.pop_value(at)
                } else {
                    builder.emit_value(Operation.LoadField(p, fi, r_base.slot), fdt, at)
                    try builder.pop_value(at)
                }
            } else {
                builder.emit_value(Operation.Project(p, fi, r_base.slot), fdt, at)
                try builder.pop_value(at)
            }
            let base_vals = builder.values.len()
            if let present(prev) = acc { builder.values.push(prev) }
            builder.values.push(l_base)
            builder.values.push(r_base)
            try lower_value_eq(mut builder, checked, lf, rf, true, at)
            let feq = try builder.pop_value(at)
            r_base = try builder.pop_value(at)
            l_base = try builder.pop_value(at)
            let prev_opt = if builder.values.len() > base_vals { present(try builder.pop_value(at)) } else { none }
            acc = if let present(prev) = prev_opt {
                builder.emit(Operation.Bitwise(Bitwise.And, Scalar.Bool, prev.slot, feq.slot), Scalar.Bool, at)
                present(try builder.pop_value(at))
            } else { present(feq) }
        }
        let eq_val = acc.or_panic()
        if want_eq {
            builder.values.push(eq_val)
        } else {
            builder.emit(Operation.Boolean(false), Scalar.Bool, at)
            let f_v = try builder.pop_value(at)
            builder.emit(Operation.Compare(Comparison.Equal, Scalar.Bool, eq_val.slot, f_v.slot), Scalar.Bool, at)
        }
        for operand in [right, left] {
            if operand.root.is_none() { continue }
            var bound = false
            for binding in builder.locals.as_slice() {
                if binding.value.root == operand.root { bound = true; break }
            }
            if !bound { builder.drop_value(operand, at) }
        }
        return
    }
    if builder.types.product_of(left.value_type).is_none() && builder.types.enumeration_of(left.value_type).is_none() &&
        builder.types.read_atomic_of(left.value_type).is_none() && !builder.types.is_ordering(left.value_type) &&
        builder.types.callable_of(left.value_type).is_none() && builder.types.erased_of(left.value_type).is_none() &&
        builder.types.read_byte_product_of(left.value_type).is_none() && builder.types.optional_cell_of(left.value_type).is_none() &&
        !builder.types.is_raw_byte_pointer(left.value_type) &&
        builder.types.array_of(left.value_type).is_none() && builder.types.optional_payload_of(left.value_type).is_none() &&
        builder.types.outcome_of(left.value_type).is_none() &&
        builder.types.text_backing_of(left.value_type).is_none() && builder.types.mutable_bytes_of(left.value_type).is_none() &&
        builder.types.tracked_slice_of(left.value_type).is_none() && builder.types.region_product_of(left.value_type).is_none() &&
        builder.types.exclusive_byte_descriptor_of(left.value_type).is_none(),
        let DataType.Store(id) = left.value_type {
        if checked.is_empty() || !builder.types.contains(id) { throw LoweringError.Inconsistent(at) }
        if let present(sc) = store_builtin_scalar(id) {
            if sc.is(Scalar.Unit) || sc.is(Scalar.Never) {
                builder.emit(Operation.Boolean(want_eq), Scalar.Bool, at)
                return
            }
            let st = DataType.from_scalar(sc)
            builder.emit_value(Operation.Ext(ExtOp.make(3u8, st, left.slot)), st, at)
            let ls = try builder.pop_value(at)
            builder.emit_value(Operation.Ext(ExtOp.make(3u8, st, right.slot)), st, at)
            let rs = try builder.pop_value(at)
            let cmp = if want_eq { Comparison.Equal } else { Comparison.NotEqual }
            builder.emit(Operation.Compare(cmp, sc, ls.slot, rs.slot), Scalar.Bool, at)
            return
        }
        if builder.types.is_pointer(id) {
            let pty = builder.types.thin_pointer(nylon_types.ThinPointer(nylon_types.PointerAccess.Read, Pointee.Scalar(Scalar.U8)))
            builder.emit_value(Operation.Ext(ExtOp.make(3u8, pty, left.slot)), pty, at)
            let lp = try builder.pop_value(at)
            builder.emit_value(Operation.Ext(ExtOp.make(3u8, pty, right.slot)), pty, at)
            let rp = try builder.pop_value(at)
            builder.emit(Operation.PointerEqual(want_eq, lp.slot, rp.slot), Scalar.Bool, at)
            return
        }
        if builder.types.is_slice(id), let present(elem_id) = builder.types.slice_element(id) {
            let sty = builder.types.tracked_slice(SliceElement.Store(elem_id), SliceBacking.Anonymous)
            builder.emit_value(Operation.Ext(ExtOp.make(3u8, sty, left.slot)), sty, at)
            let ls = try builder.pop_value(at)
            builder.emit_value(Operation.Ext(ExtOp.make(3u8, sty, right.slot)), sty, at)
            let rs = try builder.pop_value(at)
            try lower_value_eq(mut builder, checked, ls, rs, want_eq, at)
            return
        }
        let present(lay) = nylon_types.store.layout.object_layout(builder.types, id) else { throw LoweringError.Unsupported(at, UnsupportedReason.LayoutUnavailable) }
        if lay.size == 0u64 {
            builder.emit(Operation.Boolean(want_eq), Scalar.Bool, at)
            return
        }
        let (l_place, sz) = try spill_store_value(mut builder, checked, left, at)
        let (r_place, _) = try spill_store_value(mut builder, checked, right, at)
        if builder.types.is_array(id), let present((elem_id, count)) = builder.types.array_parts(id) {
            let eptr_ty = builder.types.ensure_thin_pointer(nylon_types.ThinPointer(nylon_types.PointerAccess.Read, Pointee.Store(elem_id)))
            let sty = builder.types.tracked_slice(SliceElement.Store(elem_id), SliceBacking.Anonymous)
            builder.emit_value(Operation.Ext(ExtOp.make(3u8, eptr_ty, l_place.slot)), eptr_ty, at)
            let lp = try builder.pop_value(at)
            builder.emit_value(Operation.Ext(ExtOp.make(3u8, eptr_ty, r_place.slot)), eptr_ty, at)
            let rp = try builder.pop_value(at)
            builder.emit(Operation.Integer(Scalar.Usize, count as u128), Scalar.Usize, at)
            let len_v = try builder.pop_value(at)
            builder.emit_value(Operation.Ext(ExtOp.make(8u8, sty, lp.slot, len_v.slot)), sty, at)
            let ls = try builder.pop_value(at)
            builder.emit_value(Operation.Ext(ExtOp.make(8u8, sty, rp.slot, len_v.slot)), sty, at)
            let rs = try builder.pop_value(at)
            try lower_value_eq(mut builder, checked, ls, rs, want_eq, at)
            return
        }
        let u8_ptr = builder.types.thin_pointer(nylon_types.ThinPointer(nylon_types.PointerAccess.Read, Pointee.Scalar(Scalar.U8)))
        builder.emit_value(Operation.Ext(ExtOp.make(3u8, u8_ptr, l_place.slot)), u8_ptr, at)
        var l_bytes_ptr = try builder.pop_value(at)
        builder.emit_value(Operation.Ext(ExtOp.make(3u8, u8_ptr, r_place.slot)), u8_ptr, at)
        var r_bytes_ptr = try builder.pop_value(at)
        if builder.types.is_product(id) && !builder.types.is_sum(id) {
            var field_tys = List<nylon_types.TypeId>()
            for f in builder.types.product(id).fields.as_slice() { let copied = f.ty; field_tys.push(copied) }
            if !field_tys.is_empty() && lay.fields.len() == field_tys.len() {
                builder.emit(Operation.Boolean(true), Scalar.Bool, at)
                var eq_val = try builder.pop_value(at)
                for fi in 0usize..field_tys.len() {
                    let fty = DataType.Store(field_tys[fi])
                    builder.emit(Operation.Integer(Scalar.Usize, lay.fields[fi] as u128), Scalar.Usize, at)
                    let off_v = try builder.pop_value(at)
                    builder.emit_value(Operation.Ext(ExtOp.make(4u8, DataType.from_scalar(Scalar.U8), l_bytes_ptr.slot, off_v.slot)), u8_ptr, at)
                    let lfp = try builder.pop_value(at)
                    builder.emit_value(Operation.Ext(ExtOp.make(5u8, fty, lfp.slot)), fty, at)
                    let lfv = try builder.pop_value(at)
                    builder.emit_value(Operation.Ext(ExtOp.make(4u8, DataType.from_scalar(Scalar.U8), r_bytes_ptr.slot, off_v.slot)), u8_ptr, at)
                    let rfp = try builder.pop_value(at)
                    builder.emit_value(Operation.Ext(ExtOp.make(5u8, fty, rfp.slot)), fty, at)
                    let rfv = try builder.pop_value(at)
                    builder.values.push(l_bytes_ptr)
                    builder.values.push(r_bytes_ptr)
                    builder.values.push(eq_val)
                    try lower_value_eq(mut builder, checked, lfv, rfv, true, at)
                    let feq = try builder.pop_value(at)
                    let prev_eq = try builder.pop_value(at)
                    r_bytes_ptr = try builder.pop_value(at)
                    l_bytes_ptr = try builder.pop_value(at)
                    builder.emit(Operation.Bitwise(Bitwise.And, Scalar.Bool, prev_eq.slot, feq.slot), Scalar.Bool, at)
                    eq_val = try builder.pop_value(at)
                }
                if want_eq {
                    builder.values.push(eq_val)
                } else {
                    builder.emit(Operation.Boolean(false), Scalar.Bool, at)
                    let f_v = try builder.pop_value(at)
                    builder.emit(Operation.Compare(Comparison.Equal, Scalar.Bool, eq_val.slot, f_v.slot), Scalar.Bool, at)
                }
                return
            }
        }
        builder.emit(Operation.Integer(Scalar.Usize, sz as u128), Scalar.Usize, at)
        let sz_v = try builder.pop_value(at)
        let anon_bytes = builder.types.tracked_slice(SliceElement.Byte, SliceBacking.Anonymous)
        builder.emit_value(Operation.Ext(ExtOp.make(8u8, anon_bytes, l_bytes_ptr.slot, sz_v.slot)), anon_bytes, at)
        let l_bs = try builder.pop_value(at)
        builder.emit_value(Operation.Ext(ExtOp.make(8u8, anon_bytes, r_bytes_ptr.slot, sz_v.slot)), anon_bytes, at)
        let r_bs = try builder.pop_value(at)
        try lower_bytes_eq(mut builder, l_bs, r_bs, want_eq, at)
        return
    }
    throw LoweringError.Unsupported(at, UnsupportedReason.ComparisonOperand)
}
