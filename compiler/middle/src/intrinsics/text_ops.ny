import alloc.vec.{ List }
import nylon_foundation.{ Span }
import nylon_frontend.{ Binding, BodyFacts, CheckedModule, SourceFile }
import nylon_ir.{ Arithmetic, Bitwise, Comparison, ExtOp, Operation, Terminator }
import nylon_syntax.{ NodeId, NodeKind, Parsed }
import nylon_types.{ CopyPayload, DataType, Scalar, ScalarArray, SliceBacking, SliceElement }
import nylon_frontend as frontend
import super.super.{ Builder, LocalEvent, LoweringError, UnsupportedReason, Value, child, parameter_value, value_type }
import super.super.places.{ storage_place }
import super.super.patterns.{ field_data_type }
import super.byte_views.{ lower_byte_view_op }
import super.utf8_encoding.{ encode_char_utf8_bytes }

fn emit_is_ascii_ws<region r>(mut builder: Builder<region r>, b: Value, span: Span): Value throws LoweringError {
    builder.emit(Operation.Integer(Scalar.U8, 0x20u128), Scalar.U8, span)
    let sp = try builder.pop_value(span)
    builder.emit(Operation.Integer(Scalar.U8, 0x09u128), Scalar.U8, span)
    let tab = try builder.pop_value(span)
    builder.emit(Operation.Integer(Scalar.U8, 0x0au128), Scalar.U8, span)
    let nl = try builder.pop_value(span)
    builder.emit(Operation.Integer(Scalar.U8, 0x0cu128), Scalar.U8, span)
    let ff = try builder.pop_value(span)
    builder.emit(Operation.Integer(Scalar.U8, 0x0du128), Scalar.U8, span)
    let cr = try builder.pop_value(span)
    builder.emit(Operation.Compare(Comparison.Equal, Scalar.U8, b.slot, sp.slot), Scalar.Bool, span)
    let c0 = try builder.pop_value(span)
    builder.emit(Operation.Compare(Comparison.Equal, Scalar.U8, b.slot, tab.slot), Scalar.Bool, span)
    let c1 = try builder.pop_value(span)
    builder.emit(Operation.Compare(Comparison.Equal, Scalar.U8, b.slot, nl.slot), Scalar.Bool, span)
    let c2 = try builder.pop_value(span)
    builder.emit(Operation.Compare(Comparison.Equal, Scalar.U8, b.slot, ff.slot), Scalar.Bool, span)
    let c3 = try builder.pop_value(span)
    builder.emit(Operation.Compare(Comparison.Equal, Scalar.U8, b.slot, cr.slot), Scalar.Bool, span)
    let c4 = try builder.pop_value(span)
    builder.emit(Operation.Bitwise(Bitwise.Or, Scalar.Bool, c0.slot, c1.slot), Scalar.Bool, span)
    let o1 = try builder.pop_value(span)
    builder.emit(Operation.Bitwise(Bitwise.Or, Scalar.Bool, c2.slot, c3.slot), Scalar.Bool, span)
    let o2 = try builder.pop_value(span)
    builder.emit(Operation.Bitwise(Bitwise.Or, Scalar.Bool, o1.slot, o2.slot), Scalar.Bool, span)
    let o3 = try builder.pop_value(span)
    builder.emit(Operation.Bitwise(Bitwise.Or, Scalar.Bool, o3.slot, c4.slot), Scalar.Bool, span)
    try builder.pop_value(span)
}

pub parent fn field_type_at(mut types: nylon_types.TypeStore, read fields: List<frontend.ProductField>, index: usize, span: Span): DataType throws LoweringError {
    if index >= fields.len() { throw LoweringError.Unsupported(span, UnsupportedReason.FieldIndex) }
    try field_data_type(mut types, fields[index].field_type, span)
}

pub parent fn lower_text_split<region r>(mut builder: Builder<region r>, read checked: List<CheckedModule>, kind: u8, recv: Value, arg_opt: Value?, fact_res: DataType?, span: Span): Unit throws LoweringError {
    if kind == 3u8 {
        let present(pat_in) = arg_opt else { throw LoweringError.Inconsistent(span) }
        let present(fr_dt) = fact_res else { throw LoweringError.Inconsistent(span) }
        let present(CopyPayload.Product(tuple_id)) = builder.types.optional_payload_of(fr_dt) else { throw LoweringError.Inconsistent(span) }
        if tuple_id.module_index >= checked.len() || tuple_id.index >= checked[tuple_id.module_index].products.len() { throw LoweringError.Unsupported(span, UnsupportedReason.ProductMissing) }
        let tfields = read checked[tuple_id.module_index].products[tuple_id.index].fields
        let f0_ty = try field_type_at(mut builder.types, tfields, 0usize, span)
        let f1_ty = try field_type_at(mut builder.types, tfields, 1usize, span)
        let anon_bytes = builder.types.tracked_slice(SliceElement.Byte, SliceBacking.Anonymous)
        builder.emit_value(Operation.TextBytes(recv.slot), anon_bytes, span)
        let hay = try builder.pop_value(span)
        let pat_b = if pat_in.value_type.is_scalar(Scalar.Char) {
            try encode_char_utf8_bytes(mut builder, pat_in, span)
        } else if builder.types.is_text_data(pat_in.value_type) {
            builder.emit_value(Operation.TextBytes(pat_in.slot), anon_bytes, span)
            try builder.pop_value(span)
        } else if pat_in.value_type.is_scalar(Scalar.U8) {
            let arr_ty = ScalarArray(Scalar.U8, 4usize)
            builder.emit(Operation.Integer(Scalar.U8, 0u128), Scalar.U8, span)
            let z8 = try builder.pop_value(span)
            let arr_dt = builder.types.array_data(arr_ty)
            builder.emit_value(Operation.ConstructArray(arr_ty, alloc.vec.from_array([pat_in.slot, z8.slot, z8.slot, z8.slot])), arr_dt, span)
            let a1 = try builder.pop_value(span)
            builder.emit(Operation.Integer(Scalar.Usize, 0u128), Scalar.Usize, span)
            let z0 = try builder.pop_value(span)
            builder.emit(Operation.Integer(Scalar.Usize, 1u128), Scalar.Usize, span)
            let l1 = try builder.pop_value(span)
            builder.emit_value(Operation.SliceRange(a1.slot, z0.slot, present(l1.slot), false, DataType.from_scalar(Scalar.U8)), anon_bytes, span)
            try builder.pop_value(span)
        } else { pat_in }
        builder.emit(Operation.SliceLength(pat_b.slot), Scalar.Usize, span)
        let plen = try builder.pop_value(span)
        let base_vals = builder.values.len()
        let hay_c = hay
        let pat_b_c = pat_b
        builder.values.push(hay)
        builder.values.push(pat_b)
        builder.values.push(plen)
        try lower_byte_view_op(mut builder, hay_c, pat_b_c, 3u8, none, span)
        let idx_opt = try builder.pop_value(span)
        let res_ty = builder.types.optional_data(CopyPayload.Product(tuple_id))
        let matched = builder.continuation(present(DataType.from_scalar(Scalar.Usize)), span)
        let missed = builder.continuation(none, span)
        let e_hit = builder.edge(matched)
        let e_miss = builder.edge(missed)
        builder.values.truncate(base_vals)
        // Both arms consume the haystack, pattern and length before joining.
        let done = builder.continuation(present(res_ty), span)
        builder.close(Terminator.SwitchOptional(CopyPayload.Scalar(Scalar.Usize), idx_opt.slot, take e_hit, take e_miss))
        builder.enter(missed)
        let _ = try builder.pop_value(span)
        let _ = try builder.pop_value(span)
        let _ = try builder.pop_value(span)
        builder.emit_value(Operation.ConstructOptional(CopyPayload.Product(tuple_id), none), res_ty, span)
        let j1 = builder.edge(done)
        builder.close(Terminator.Jump(take j1))
        builder.enter(matched)
        let found_i = try builder.pop_value(span)
        let m_plen = try builder.pop_value(span)
        let _ = try builder.pop_value(span)
        let m_hay = try builder.pop_value(span)
        builder.emit(Operation.Integer(Scalar.Usize, 0u128), Scalar.Usize, span)
        let z0 = try builder.pop_value(span)
        let anon_bytes = builder.types.tracked_slice(SliceElement.Byte, SliceBacking.Anonymous)
        builder.emit_value(Operation.SliceRange(m_hay.slot, z0.slot, present(found_i.slot), false, DataType.from_scalar(Scalar.U8)), anon_bytes, span)
        let left_raw = try builder.pop_value(span)
        builder.emit(Operation.Arithmetic(Arithmetic.Add, Scalar.Usize, found_i.slot, m_plen.slot), Scalar.Usize, span)
        let tail_start = try builder.pop_value(span)
        builder.emit_value(Operation.SliceRange(m_hay.slot, tail_start.slot, none, false, DataType.from_scalar(Scalar.U8)), anon_bytes, span)
        let right_raw = try builder.pop_value(span)
        builder.emit_value(Operation.Ext(ExtOp.make(3u8, f0_ty, left_raw.slot)), f0_ty, span)
        let left_t = try builder.pop_value(span)
        builder.emit_value(Operation.Ext(ExtOp.make(3u8, f1_ty, right_raw.slot)), f1_ty, span)
        let right_t = try builder.pop_value(span)
        let tup_dt = builder.types.product_data(tuple_id)
        builder.emit_value(Operation.Construct(tuple_id, alloc.vec.from_array([left_t.slot, right_t.slot])), tup_dt, span)
        let tup_v = try builder.pop_value(span)
        builder.emit_value(Operation.ConstructOptional(CopyPayload.Product(tuple_id), present(tup_v.slot)), res_ty, span)
        let j2 = builder.edge(done)
        builder.close(Terminator.Jump(take j2))
        builder.enter(done)
        return
    }
    let present(vt_res) = fact_res else { throw LoweringError.Inconsistent(span) }
    let present((product, backing)) = builder.types.region_product_of(vt_res) else { throw LoweringError.Inconsistent(span) }
    let separator = if let present(arg) = arg_opt, builder.types.is_text_data(arg.value_type) { arg } else {
        let static_text = builder.types.text_data(SliceBacking.Static)
        builder.emit_value(Operation.StaticView(List<u8>(), true), static_text, span)
        try builder.pop_value(span)
    }
    let separator_char = if let present(arg) = arg_opt, arg.value_type.is_scalar(Scalar.Char) { arg } else {
        builder.emit(Operation.Integer(Scalar.Char, 0u128), Scalar.Char, span)
        try builder.pop_value(span)
    }
    let mode = if kind == 0u8, let present(arg) = arg_opt, arg.value_type.is_scalar(Scalar.Char) { 4u8 } else { kind }
    builder.emit(Operation.Integer(Scalar.U8, mode as u128), Scalar.U8, span)
    let mode_value = try builder.pop_value(span)
    builder.emit(Operation.Integer(Scalar.Usize, 0u128), Scalar.Usize, span)
    let start = try builder.pop_value(span)
    builder.emit(Operation.Boolean(false), Scalar.Bool, span)
    let done = try builder.pop_value(span)
    let ty = builder.types.region_product(product, backing)
    builder.emit_value(Operation.Construct(product, alloc.vec.from_array([recv.slot, separator.slot, separator_char.slot,
        mode_value.slot, start.slot, done.slot])), ty, span)
    try builder.protect(ty, span)
}

pub parent fn lower_text_iter_next<region r>(mut builder: Builder<region r>, read source: SourceFile, read parsed: Parsed, read checked: List<CheckedModule>,
    read expressions: BodyFacts, read signature: frontend.Function, recv_id: NodeId, span: Span): Unit throws LoweringError {
    var target_r = recv_id
    while parsed.nodes[target_r.index as usize].kind.is(NodeKind.Group) {
        target_r = child(parsed, parsed.nodes[target_r.index as usize], 0usize)
    }
    let rn = parsed.nodes[target_r.index as usize]
    var slot_opt: usize? = none
    var param_opt: usize? = none
    var place_opt: Value? = none
    var cur_val: Value? = none
    if rn.kind.is(NodeKind.Name), let present(rf) = expressions.expression(target_r) {
        match rf.binding {
            present(Binding.Local(slot)) => { slot_opt = present(slot) },
            present(Binding.Parameter(p_idx)) => {
                if builder.local_indices[signature.local_count + p_idx].is_present() {
                    slot_opt = present(signature.local_count + p_idx)
                } else {
                    param_opt = present(p_idx)
                }
            },
            _ => {}
        }
    }
    if let present(slot) = slot_opt {
        let pos = try builder.local_position(slot, span)
        let lv = builder.locals[pos].value
        builder.blocks[builder.current].locals.push(LocalEvent.Read(slot, rn.span))
        builder.blocks[builder.current].locals.push(LocalEvent.Initialize(slot))
        if builder.types.stored_type(lv.value_type).is_present() {
            place_opt = present(lv)
            cur_val = present(try builder.load(lv, span))
        } else {
            cur_val = present(lv)
        }
    } else if let present(p_idx) = param_opt {
        let pv = try parameter_value(mut builder, expressions, signature, p_idx, span)
        if builder.types.stored_type(pv.value_type).is_present() || (if let present(_) = builder.types.pointer_of(pv.value_type) { true } else { false }) {
            place_opt = present(pv)
            let val_ty = builder.types.stored_type(pv.value_type).or(pv.value_type)
            builder.emit_value(Operation.Ext(ExtOp.make(5u8, val_ty, pv.slot)), val_ty, span)
            cur_val = present(try builder.pop_value(span))
        } else {
            throw LoweringError.Inconsistent(span)
        }
    } else if rn.kind.is(NodeKind.Field) || rn.kind.is(NodeKind.Index) {
        let pl = try storage_place(mut builder, source, parsed, checked, expressions, signature, target_r, true)
        place_opt = present(pl)
        let val_ty = builder.types.stored_type(pl.value_type).or(pl.value_type)
        builder.emit_value(Operation.Ext(ExtOp.make(5u8, val_ty, pl.slot)), val_ty, span)
        cur_val = present(try builder.pop_value(span))
    } else {
        cur_val = present(try builder.pop_value(span))
    }
    let present(cur) = cur_val else { throw LoweringError.Inconsistent(span) }
    if let present((SliceElement.Text, _)) = builder.types.tracked_slice_of(cur.value_type) {
        let opt_ty = builder.types.optional_data(CopyPayload.Text)
        builder.emit(Operation.SliceLength(cur.slot), Scalar.Usize, span)
        let slen = try builder.pop_value(span)
        builder.emit(Operation.Integer(Scalar.Usize, 0u128), Scalar.Usize, span)
        let zero = try builder.pop_value(span)
        builder.emit(Operation.Compare(Comparison.Equal, Scalar.Usize, slen.slot, zero.slot), Scalar.Bool, span)
        let is_empty = try builder.pop_value(span)
        let empty_blk = builder.continuation(none, span)
        let non_empty_blk = builder.continuation(none, span)
        let done = builder.continuation(present(opt_ty), span)
        let base_vals = builder.values.len()
        let go_empty = builder.edge(empty_blk)
        let cur_ty = cur.value_type
        builder.values.push(cur)
        let go_non_empty = builder.edge(non_empty_blk)
        builder.values.truncate(base_vals)
        builder.close(Terminator.Branch(is_empty.slot, take go_empty, take go_non_empty))
        builder.enter(empty_blk)
        builder.emit_value(Operation.ConstructOptional(CopyPayload.Text, none), opt_ty, span)
        let j1 = builder.edge(done)
        builder.close(Terminator.Jump(take j1))
        builder.enter(non_empty_blk)
        let ne_cur = try builder.pop_value(span)
        builder.emit(Operation.Integer(Scalar.Usize, 0u128), Scalar.Usize, span)
        let z0 = try builder.pop_value(span)
        let anon_text = builder.types.text_data(SliceBacking.Anonymous)
        builder.emit_value(Operation.SliceIndex(ne_cur.slot, z0.slot, Scalar.Usize, anon_text, false), anon_text, span)
        let first = try builder.pop_value(span)
        builder.emit(Operation.Integer(Scalar.Usize, 1u128), Scalar.Usize, span)
        let one = try builder.pop_value(span)
        builder.emit_value(Operation.SliceRange(ne_cur.slot, one.slot, none, false, anon_text), cur_ty, span)
        let rest = try builder.pop_value(span)
        if let present(pl) = place_opt {
            builder.emit(Operation.Ext(ExtOp.make(6u8, cur_ty, pl.slot, rest.slot)), Scalar.Unit, span)
            let _ = try builder.pop_value(span)
        } else if let present(slot) = slot_opt {
            let pos = try builder.local_position(slot, span)
            builder.locals[pos].value = rest
        }
        builder.emit_value(Operation.ConstructOptional(CopyPayload.Text, present(first.slot)), opt_ty, span)
        let j2 = builder.edge(done)
        builder.close(Terminator.Jump(take j2))
        builder.enter(done)
        return
    }
    if let present(iter_prod) = if let present(p) = builder.types.product_of(cur.value_type) { present(p) } else if let present((p, _)) = builder.types.region_product_of(cur.value_type) { present(p) } else { none } {
        if iter_prod.module_index >= checked.len() || iter_prod.index >= checked[iter_prod.module_index].products.len() { throw LoweringError.Unsupported(span, UnsupportedReason.ProductMissing) }
        let iprod = read checked[iter_prod.module_index].products[iter_prod.index]
        let pname = iprod.name.as_slice()
        let opt_ty = builder.types.optional_data(CopyPayload.Text)
        if pname == b"SplitWhitespace" && iprod.fields.len() == 2usize {
            let f0_ty = try field_type_at(mut builder.types, iprod.fields, 0usize, span)
            builder.emit_value(Operation.Project(iter_prod, 0usize, cur.slot), f0_ty, span)
            let rest_t = try builder.pop_value(span)
            builder.emit_value(Operation.Project(iter_prod, 1usize, cur.slot), DataType.from_scalar(Scalar.Bool), span)
            let asc_v = try builder.pop_value(span)
            let anon_bytes = builder.types.tracked_slice(SliceElement.Byte, SliceBacking.Anonymous)
            builder.emit_value(Operation.TextBytes(rest_t.slot), anon_bytes, span)
            let hay = try builder.pop_value(span)
            builder.emit(Operation.SliceLength(hay.slot), Scalar.Usize, span)
            let hlen = try builder.pop_value(span)
            builder.emit(Operation.Integer(Scalar.Usize, 0u128), Scalar.Usize, span)
            let z0 = try builder.pop_value(span)
            let base_vals = builder.values.len()
            let done = builder.continuation(present(opt_ty), span)
            builder.values.push(z0)
            builder.values.push(hlen)
            builder.values.push(hay)
            builder.values.push(asc_v)
            let skip_hdr = builder.continuation(none, span)
            let go_skip = builder.edge(skip_hdr)
            builder.values.truncate(base_vals)
            builder.close(Terminator.Jump(take go_skip))
            builder.enter(skip_hdr)
            let s_i = builder.values[base_vals]
            let s_len = builder.values[base_vals + 1usize]
            builder.emit(Operation.Compare(Comparison.Less, Scalar.Usize, s_i.slot, s_len.slot), Scalar.Bool, span)
            let in_b = try builder.pop_value(span)
            let ws_chk = builder.continuation(none, span)
            let at_end = builder.continuation(none, span)
            let go_wsc = builder.edge(ws_chk)
            let go_end = builder.edge(at_end)
            builder.close(Terminator.Branch(in_b.slot, take go_wsc, take go_end))
            builder.enter(ws_chk)
            let wc_i = builder.values[base_vals]
            let wc_hay = builder.values[base_vals + 2usize]
            builder.emit_value(Operation.SliceIndex(wc_hay.slot, wc_i.slot, Scalar.Usize, DataType.from_scalar(Scalar.U8), false), DataType.from_scalar(Scalar.U8), span)
            let wb = try builder.pop_value(span)
            let is_ws = try emit_is_ascii_ws(mut builder, wb, span)
            let ws_adv = builder.continuation(none, span)
            let scan_word = builder.continuation(none, span)
            let go_wsa = builder.edge(ws_adv)
            let go_word = builder.edge(scan_word)
            builder.close(Terminator.Branch(is_ws.slot, take go_wsa, take go_word))
            builder.enter(ws_adv)
            let wa_i = builder.values[base_vals]
            builder.emit(Operation.Integer(Scalar.Usize, 1u128), Scalar.Usize, span)
            let one1 = try builder.pop_value(span)
            builder.emit(Operation.Arithmetic(Arithmetic.Add, Scalar.Usize, wa_i.slot, one1.slot), Scalar.Usize, span)
            builder.values[base_vals] = try builder.pop_value(span)
            let b_skip = builder.edge(skip_hdr)
            builder.close(Terminator.Jump(take b_skip))
            builder.enter(at_end)
            let ae_len = builder.values[base_vals + 1usize]
            let ae_hay = builder.values[base_vals + 2usize]
            let ae_asc = builder.values[base_vals + 3usize]
            builder.values.truncate(base_vals)
            let anon_bytes = builder.types.tracked_slice(SliceElement.Byte, SliceBacking.Anonymous)
            builder.emit_value(Operation.SliceRange(ae_hay.slot, ae_len.slot, none, false, DataType.from_scalar(Scalar.U8)), anon_bytes, span)
            let empty_b = try builder.pop_value(span)
            let empty_t = if empty_b.value_type.is(f0_ty) { empty_b } else {
                builder.emit_value(Operation.Ext(ExtOp.make(3u8, f0_ty, empty_b.slot)), f0_ty, span)
                try builder.pop_value(span)
            }
            builder.emit_value(Operation.Construct(iter_prod, alloc.vec.from_array([empty_t.slot, ae_asc.slot])), cur.value_type, span)
            let new_it_e = try builder.pop_value(span)
            if let present(pl) = place_opt {
                builder.emit(Operation.Ext(ExtOp.make(6u8, cur.value_type, pl.slot, new_it_e.slot)), Scalar.Unit, span)
                let _ = try builder.pop_value(span)
            } else if let present(slot) = slot_opt {
                let pos = try builder.local_position(slot, span)
                builder.locals[pos].value = new_it_e
            }
            builder.emit_value(Operation.ConstructOptional(CopyPayload.Text, none), opt_ty, span)
            let je = builder.edge(done)
            builder.close(Terminator.Jump(take je))
            builder.enter(scan_word)
            let w_start = builder.values[base_vals]
            builder.values.push(w_start)
            let w_hdr = builder.continuation(none, span)
            let gw = builder.edge(w_hdr)
            builder.close(Terminator.Jump(take gw))
            builder.enter(w_hdr)
            let wh_i = builder.values[base_vals]
            let wh_len = builder.values[base_vals + 1usize]
            builder.emit(Operation.Compare(Comparison.Less, Scalar.Usize, wh_i.slot, wh_len.slot), Scalar.Bool, span)
            let win = try builder.pop_value(span)
            let w_chk = builder.continuation(none, span)
            let w_emit = builder.continuation(none, span)
            let gwc = builder.edge(w_chk)
            let gwe = builder.edge(w_emit)
            builder.close(Terminator.Branch(win.slot, take gwc, take gwe))
            builder.enter(w_chk)
            let wc_i2 = builder.values[base_vals]
            let wc_hay2 = builder.values[base_vals + 2usize]
            builder.emit_value(Operation.SliceIndex(wc_hay2.slot, wc_i2.slot, Scalar.Usize, DataType.from_scalar(Scalar.U8), false), DataType.from_scalar(Scalar.U8), span)
            let wb2 = try builder.pop_value(span)
            let is_ws2 = try emit_is_ascii_ws(mut builder, wb2, span)
            let w_adv = builder.continuation(none, span)
            let gwe2 = builder.edge(w_emit)
            let gwa = builder.edge(w_adv)
            builder.close(Terminator.Branch(is_ws2.slot, take gwe2, take gwa))
            builder.enter(w_adv)
            let wa_i2 = builder.values[base_vals]
            builder.emit(Operation.Integer(Scalar.Usize, 1u128), Scalar.Usize, span)
            let one2 = try builder.pop_value(span)
            builder.emit(Operation.Arithmetic(Arithmetic.Add, Scalar.Usize, wa_i2.slot, one2.slot), Scalar.Usize, span)
            builder.values[base_vals] = try builder.pop_value(span)
            let bw = builder.edge(w_hdr)
            builder.close(Terminator.Jump(take bw))
            builder.enter(w_emit)
            let we_end = builder.values[base_vals]
            let we_hay = builder.values[base_vals + 2usize]
            let we_asc = builder.values[base_vals + 3usize]
            let we_start = builder.values[base_vals + 4usize]
            builder.values.truncate(base_vals)
            let anon_bytes = builder.types.tracked_slice(SliceElement.Byte, SliceBacking.Anonymous)
            let anon_text = builder.types.text_data(SliceBacking.Anonymous)
            builder.emit_value(Operation.SliceRange(we_hay.slot, we_start.slot, present(we_end.slot), false, DataType.from_scalar(Scalar.U8)), anon_bytes, span)
            let item_b = try builder.pop_value(span)
            builder.emit_value(Operation.Ext(ExtOp.make(3u8, anon_text, item_b.slot)), anon_text, span)
            let item_t = try builder.pop_value(span)
            builder.emit_value(Operation.SliceRange(we_hay.slot, we_end.slot, none, false, DataType.from_scalar(Scalar.U8)), anon_bytes, span)
            let rem_b = try builder.pop_value(span)
            let rem_t = if rem_b.value_type.is(f0_ty) { rem_b } else {
                builder.emit_value(Operation.Ext(ExtOp.make(3u8, f0_ty, rem_b.slot)), f0_ty, span)
                try builder.pop_value(span)
            }
            builder.emit_value(Operation.Construct(iter_prod, alloc.vec.from_array([rem_t.slot, we_asc.slot])), cur.value_type, span)
            let new_it = try builder.pop_value(span)
            if let present(pl) = place_opt {
                builder.emit(Operation.Ext(ExtOp.make(6u8, cur.value_type, pl.slot, new_it.slot)), Scalar.Unit, span)
                let _ = try builder.pop_value(span)
            } else if let present(slot) = slot_opt {
                let pos = try builder.local_position(slot, span)
                builder.locals[pos].value = new_it
            }
            builder.emit_value(Operation.ConstructOptional(CopyPayload.Text, present(item_t.slot)), opt_ty, span)
            let j_hit = builder.edge(done)
            builder.close(Terminator.Jump(take j_hit))
            builder.enter(done)
            return
        }
        if pname == b"Lines" && iprod.fields.len() == 4usize {
            let f0_ty = try field_type_at(mut builder.types, iprod.fields, 0usize, span)
            let f3_ty = try field_type_at(mut builder.types, iprod.fields, 3usize, span)
            builder.emit_value(Operation.Project(iter_prod, 0usize, cur.slot), f0_ty, span)
            let text_v = try builder.pop_value(span)
            builder.emit_value(Operation.Project(iter_prod, 1usize, cur.slot), DataType.from_scalar(Scalar.Usize), span)
            let front_v = try builder.pop_value(span)
            builder.emit_value(Operation.Project(iter_prod, 2usize, cur.slot), DataType.from_scalar(Scalar.Usize), span)
            let back_v = try builder.pop_value(span)
            builder.emit_value(Operation.Project(iter_prod, 3usize, cur.slot), f3_ty, span)
            let nl_v = try builder.pop_value(span)
            builder.emit(Operation.Compare(Comparison.Equal, Scalar.Usize, front_v.slot, back_v.slot), Scalar.Bool, span)
            let is_done = try builder.pop_value(span)
            let base_vals = builder.values.len()
            let done = builder.continuation(present(opt_ty), span)
            let empty_blk = builder.continuation(none, span)
            let scan_blk = builder.continuation(none, span)
            let go_empty = builder.edge(empty_blk)
            let front_v2 = front_v
            builder.values.push(front_v)
            builder.values.push(back_v)
            builder.values.push(text_v)
            builder.values.push(nl_v)
            builder.values.push(front_v2)
            let go_scan = builder.edge(scan_blk)
            builder.values.truncate(base_vals)
            builder.close(Terminator.Branch(is_done.slot, take go_empty, take go_scan))
            builder.enter(empty_blk)
            builder.emit_value(Operation.ConstructOptional(CopyPayload.Text, none), opt_ty, span)
            let je = builder.edge(done)
            builder.close(Terminator.Jump(take je))
            builder.enter(scan_blk)
            let s_txt = builder.values[base_vals + 2usize]
            let anon_bytes = builder.types.tracked_slice(SliceElement.Byte, SliceBacking.Anonymous)
            builder.emit_value(Operation.TextBytes(s_txt.slot), anon_bytes, span)
            let hay = try builder.pop_value(span)
            builder.values.push(hay)
            let nl_hdr = builder.continuation(none, span)
            let gnl = builder.edge(nl_hdr)
            builder.close(Terminator.Jump(take gnl))
            builder.enter(nl_hdr)
            let c_pos = builder.values[base_vals]
            let c_back = builder.values[base_vals + 1usize]
            builder.emit(Operation.Compare(Comparison.Less, Scalar.Usize, c_pos.slot, c_back.slot), Scalar.Bool, span)
            let in_b = try builder.pop_value(span)
            let nl_chk = builder.continuation(none, span)
            let nl_eof = builder.continuation(none, span)
            let gnc = builder.edge(nl_chk)
            let gne = builder.edge(nl_eof)
            builder.close(Terminator.Branch(in_b.slot, take gnc, take gne))
            builder.enter(nl_chk)
            let k_pos = builder.values[base_vals]
            let k_hay = builder.values[base_vals + 5usize]
            builder.emit_value(Operation.SliceIndex(k_hay.slot, k_pos.slot, Scalar.Usize, DataType.from_scalar(Scalar.U8), false), DataType.from_scalar(Scalar.U8), span)
            let kb = try builder.pop_value(span)
            builder.emit(Operation.Integer(Scalar.U8, 0x0au128), Scalar.U8, span)
            let nl_b = try builder.pop_value(span)
            builder.emit(Operation.Compare(Comparison.Equal, Scalar.U8, kb.slot, nl_b.slot), Scalar.Bool, span)
            let is_nl = try builder.pop_value(span)
            let nl_hit = builder.continuation(none, span)
            let nl_adv = builder.continuation(none, span)
            let gh = builder.edge(nl_hit)
            let ga = builder.edge(nl_adv)
            builder.close(Terminator.Branch(is_nl.slot, take gh, take ga))
            builder.enter(nl_adv)
            builder.emit(Operation.Integer(Scalar.Usize, 1u128), Scalar.Usize, span)
            let one_l = try builder.pop_value(span)
            builder.emit(Operation.Arithmetic(Arithmetic.Add, Scalar.Usize, k_pos.slot, one_l.slot), Scalar.Usize, span)
            builder.values[base_vals] = try builder.pop_value(span)
            let b_nl = builder.edge(nl_hdr)
            builder.close(Terminator.Jump(take b_nl))
            builder.enter(nl_hit)
            let h_pos = builder.values[base_vals]
            let h_back = builder.values[base_vals + 1usize]
            let h_txt = builder.values[base_vals + 2usize]
            let h_nl = builder.values[base_vals + 3usize]
            let h_start = builder.values[base_vals + 4usize]
            let h_hay = builder.values[base_vals + 5usize]
            builder.emit(Operation.Integer(Scalar.Usize, 1u128), Scalar.Usize, span)
            let one_h = try builder.pop_value(span)
            builder.emit(Operation.Arithmetic(Arithmetic.Add, Scalar.Usize, h_pos.slot, one_h.slot), Scalar.Usize, span)
            let next_front = try builder.pop_value(span)
            builder.emit(Operation.Compare(Comparison.Greater, Scalar.Usize, h_pos.slot, h_start.slot), Scalar.Bool, span)
            let has_cr = try builder.pop_value(span)
            let chk_cr = builder.continuation(none, span)
            let emit_line = builder.continuation(none, span)
            let h_pos_slot = h_pos.slot
            let h_pos2 = h_pos
            let g_cc = builder.edge(chk_cr)
            builder.values.push(h_pos)
            let gel = builder.edge(emit_line)
            builder.values.truncate(base_vals + 6usize)
            builder.close(Terminator.Branch(has_cr.slot, take g_cc, take gel))
            builder.enter(chk_cr)
            builder.emit(Operation.Integer(Scalar.Usize, 1u128), Scalar.Usize, span)
            let one_c = try builder.pop_value(span)
            builder.emit(Operation.Arithmetic(Arithmetic.Subtract, Scalar.Usize, h_pos_slot, one_c.slot), Scalar.Usize, span)
            let prev_p = try builder.pop_value(span)
            builder.emit_value(Operation.SliceIndex(h_hay.slot, prev_p.slot, Scalar.Usize, DataType.from_scalar(Scalar.U8), false), DataType.from_scalar(Scalar.U8), span)
            let pb = try builder.pop_value(span)
            builder.emit(Operation.Integer(Scalar.U8, 0x0du128), Scalar.U8, span)
            let cr_b = try builder.pop_value(span)
            builder.emit(Operation.Compare(Comparison.Equal, Scalar.U8, pb.slot, cr_b.slot), Scalar.Bool, span)
            let is_cr = try builder.pop_value(span)
            let cr_yes = builder.continuation(none, span)
            builder.values.push(prev_p)
            let gcy = builder.edge(cr_yes)
            builder.values.truncate(base_vals + 6usize)
            builder.values.push(h_pos2)
            let gcn = builder.edge(emit_line)
            builder.values.truncate(base_vals + 6usize)
            builder.close(Terminator.Branch(is_cr.slot, take gcy, take gcn))
            builder.enter(cr_yes)
            let gcy2 = builder.edge(emit_line)
            builder.close(Terminator.Jump(take gcy2))
            builder.enter(emit_line)
            let line_end = builder.values[base_vals + 6usize]
            builder.values.truncate(base_vals)
            let anon_bytes = builder.types.tracked_slice(SliceElement.Byte, SliceBacking.Anonymous)
            let anon_text = builder.types.text_data(SliceBacking.Anonymous)
            builder.emit_value(Operation.SliceRange(h_hay.slot, h_start.slot, present(line_end.slot), false, DataType.from_scalar(Scalar.U8)), anon_bytes, span)
            let line_b = try builder.pop_value(span)
            builder.emit_value(Operation.Ext(ExtOp.make(3u8, anon_text, line_b.slot)), anon_text, span)
            let line_t = try builder.pop_value(span)
            builder.emit_value(Operation.Construct(iter_prod, alloc.vec.from_array([h_txt.slot, next_front.slot, h_back.slot, h_nl.slot])), cur.value_type, span)
            let new_it = try builder.pop_value(span)
            if let present(pl) = place_opt {
                builder.emit(Operation.Ext(ExtOp.make(6u8, cur.value_type, pl.slot, new_it.slot)), Scalar.Unit, span)
                let _ = try builder.pop_value(span)
            } else if let present(slot) = slot_opt {
                let pos = try builder.local_position(slot, span)
                builder.locals[pos].value = new_it
            }
            builder.emit_value(Operation.ConstructOptional(CopyPayload.Text, present(line_t.slot)), opt_ty, span)
            let j_hit = builder.edge(done)
            builder.close(Terminator.Jump(take j_hit))
            builder.enter(nl_eof)
            let e_back = builder.values[base_vals + 1usize]
            let e_txt = builder.values[base_vals + 2usize]
            let e_nl = builder.values[base_vals + 3usize]
            let e_start = builder.values[base_vals + 4usize]
            let e_hay = builder.values[base_vals + 5usize]
            builder.values.truncate(base_vals)
            let anon_bytes = builder.types.tracked_slice(SliceElement.Byte, SliceBacking.Anonymous)
            let anon_text = builder.types.text_data(SliceBacking.Anonymous)
            builder.emit_value(Operation.SliceRange(e_hay.slot, e_start.slot, present(e_back.slot), false, DataType.from_scalar(Scalar.U8)), anon_bytes, span)
            let eline_b = try builder.pop_value(span)
            builder.emit_value(Operation.Ext(ExtOp.make(3u8, anon_text, eline_b.slot)), anon_text, span)
            let eline_t = try builder.pop_value(span)
            builder.emit_value(Operation.Construct(iter_prod, alloc.vec.from_array([e_txt.slot, e_back.slot, e_back.slot, e_nl.slot])), cur.value_type, span)
            let enew_it = try builder.pop_value(span)
            if let present(pl) = place_opt {
                builder.emit(Operation.Ext(ExtOp.make(6u8, cur.value_type, pl.slot, enew_it.slot)), Scalar.Unit, span)
                let _ = try builder.pop_value(span)
            } else if let present(slot) = slot_opt {
                let pos = try builder.local_position(slot, span)
                builder.locals[pos].value = enew_it
            }
            builder.emit_value(Operation.ConstructOptional(CopyPayload.Text, present(eline_t.slot)), opt_ty, span)
            let j_eof = builder.edge(done)
            builder.close(Terminator.Jump(take j_eof))
            builder.enter(done)
            return
        }
    }
    throw LoweringError.Unsupported(span, UnsupportedReason.TextIteratorReceiver)
}
