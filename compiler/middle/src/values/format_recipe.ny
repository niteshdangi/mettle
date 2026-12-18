import alloc.vec.{ List, with_capacity }
import nylon_foundation.{ Diagnostics, Span }
import nylon_frontend.{ Binding, BodyFacts, CheckedModule, SourceFile }
import nylon_ir.{ ExtOp, FunctionId, Operation }
import nylon_syntax.{ NodeId, NodeKind, Parsed, text_literal }
import nylon_types.{ DataType, Pointee, PointerAccess, ProductId, Scalar, SliceBacking, SliceElement }
import super.super.{ Builder, LoweringError, Value, unwrap_byte_list_chain, value_type }
import super.super.patterns.{ field_data_type }

fn decode_format_piece(read raw_quoted: [u8], span: Span): List<u8> throws LoweringError {
    var diagnostics = Diagnostics()
    let present(bytes) = text_literal(raw_quoted, span, mut diagnostics) else {
        throw LoweringError.Inconsistent(span)
    }
    bytes
}

fn push_unescaped_format_piece(mut dst: List<u8>, read raw: [u8]): Unit {
    var pos = 0usize
    while pos < raw.len() {
        let byte = raw[pos]
        pos += 1usize
        if (byte == b'{' || byte == b'}') && pos < raw.len() && raw[pos] == byte {
            pos += 1usize
        }
        dst.push(byte)
    }
}

fn track_temp_format_root<region r>(mut builder: Builder<region r>, root: usize): Unit {
    if builder.owned[root].parameter.is_present() { return }
    for lv in builder.locals.as_slice() {
        if lv.value.root == present(root) { return }
    }
    builder.format_roots.push(root)
}

pub parent fn lower_format_recipe<region r>(mut builder: Builder<region r>, read source: SourceFile, read parsed: Parsed,
    read expressions: BodyFacts, read checked: List<CheckedModule>, id: NodeId): Unit throws LoweringError {
    let item = parsed.nodes[id.index as usize]
    let span = item.span
    let present(fact) = expressions.expression(id) else { throw LoweringError.Inconsistent(span) }
    let present(Binding.FormatRecipe(msg_fn, tf_fn, piece_fn, field_prod)) = fact.binding else {
        throw LoweringError.Inconsistent(span)
    }
    let present(view) = fact.view else { throw LoweringError.Inconsistent(span) }
    var hole_count = 0usize
    for index in item.children.begin..item.children.end {
        let part = parsed.nodes[parsed.children[index as usize].index as usize]
        if part.kind.is(NodeKind.FormatHole) && part.children.end > part.children.begin {
            hole_count += 1usize
        }
    }
    var hole_vals = with_capacity<Value>(hole_count)
    for _ in 0usize..hole_count {
        hole_vals.push(try builder.pop_value(span))
    }
    hole_vals.reverse()
    let piece_ty = try field_data_type(mut builder.types, checked[field_prod.module_index].products[field_prod.index].fields[0usize].field_type, span)
    let render_ft = try field_data_type(mut builder.types, checked[field_prod.module_index].products[field_prod.index].fields[3usize].field_type, span)
    let present(render_contract) = builder.types.callable_of(render_ft) else {
        throw LoweringError.Inconsistent(span)
    }
    var raw_piece = b"\"".to_vec()
    var hole_idx = 0usize
    var field_slots = with_capacity<usize>(hole_count)
    for index in item.children.begin..item.children.end {
        let part_id = parsed.children[index as usize]
        let part = parsed.nodes[part_id.index as usize]
        if part.kind.is(NodeKind.FormatPiece) {
            push_unescaped_format_piece(mut raw_piece, read source.bytes.as_slice()[part.span.begin as usize..part.span.end as usize])
            continue
        }
        if !(part.kind.is(NodeKind.FormatHole) && part.children.end > part.children.begin) { continue }
        raw_piece.push(b'"')
        let prefix_bytes = try decode_format_piece(raw_piece.as_slice(), span)
        raw_piece = b"\"".to_vec()
        let static_text = builder.types.text_data(SliceBacking.Static)
        builder.emit_value(Operation.StaticView(take prefix_bytes, true), static_text, span)
        let prefix_text = try builder.pop_value(span)
        let hv = hole_vals[hole_idx]
        hole_idx += 1usize
        let part_fact = expressions.expression(part_id)
        if let present(pf) = part_fact, let present(Binding.FunctionAddress(render_target)) = pf.binding {
            let addr = if let present(r) = hv.root {
                track_temp_format_root(mut builder, r)
                try builder.read_value(hv, span, false)
            } else if builder.types.stored_type(hv.value_type).is_present() ||
                (if let present(_) = builder.types.pointer_of(hv.value_type) { true } else { false }) {
                hv
            } else if let present(e) = builder.types.enumeration_of(hv.value_type) {
                let tag_sc = checked[e.module_index].enumerations[e.index].representation.tag().or(Scalar.I32)
                builder.emit(Operation.Cast(tag_sc, tag_sc, hv.slot), tag_sc, span)
                let cast_v = try builder.pop_value(span)
                try builder.address(cast_v, span)
                try builder.pop_value(span)
            } else {
                try builder.address(hv, span)
                try builder.pop_value(span)
            }
            let ptr_u8_ty = builder.types.thin_pointer(nylon_types.ThinPointer(nylon_types.PointerAccess.Read, Pointee.Scalar(Scalar.U8)))
            builder.emit_value(Operation.Ext(ExtOp.make(3u8, ptr_u8_ty, addr.slot)), ptr_u8_ty, span)
            let ptr_u8 = try builder.pop_value(span)
            builder.emit_value(Operation.Call(FunctionId(piece_fn.module_index, piece_fn.index),
                alloc.vec.from_array([prefix_text.slot])), piece_ty, span)
            let piece_val = try builder.pop_value(span)
            builder.emit(Operation.Integer(Scalar.Usize, 0u128), Scalar.Usize, span)
            let zero_val = try builder.pop_value(span)
            builder.emit_value(Operation.FunctionAddress(FunctionId(render_target.module_index, render_target.index), render_contract),
                builder.types.callable_data(render_contract), span)
            let fn_val = try builder.pop_value(span)
            builder.emit_value(Operation.Construct(field_prod,
                alloc.vec.from_array([piece_val.slot, ptr_u8.slot, zero_val.slot, fn_val.slot])),
                builder.types.product_data(field_prod), span)
            field_slots.push((try builder.pop_value(span)).slot)
        } else {
            let text_val = if builder.types.is_text_data(hv.value_type) {
                hv
            } else if let present(bp) = builder.types.read_byte_product_of(hv.value_type) {
                let anon_bytes = builder.types.tracked_slice(SliceElement.Byte, SliceBacking.Anonymous)
                let anon_text = builder.types.text_data(SliceBacking.Anonymous)
                builder.emit_value(Operation.ProjectByteTail(bp, hv.slot), anon_bytes, span)
                let bv = try builder.pop_value(span)
                builder.emit_value(Operation.Ext(ExtOp.make(3u8, anon_text, bv.slot)), anon_text, span)
                try builder.pop_value(span)
            } else if let present((rp, _)) = builder.types.region_product_of(hv.value_type),
                checked[rp.module_index].products[rp.index].fields.len() == 1usize,
                let present((bp, 0usize, PointerAccess.Read)) = builder.types.field_region_product_of(checked[rp.module_index].products[rp.index].fields[0usize].field_type),
                checked[bp.module_index].products[bp.index].layout.is_none() {
                let place_v = if let present(r) = hv.root {
                    track_temp_format_root(mut builder, r)
                    let borrowed_disp = try builder.read_value(hv, span, false)
                    builder.emit_value(Operation.LoadField(rp, 0usize, borrowed_disp.slot), builder.types.place(Pointee.Product(bp), PointerAccess.Read), span)
                    try builder.pop_value(span)
                } else {
                    builder.emit_value(Operation.Project(rp, 0usize, hv.slot), builder.types.place(Pointee.Product(bp), PointerAccess.Read), span)
                    try builder.pop_value(span)
                }
                let anon_bytes = builder.types.tracked_slice(SliceElement.Byte, SliceBacking.Anonymous)
                let anon_text = builder.types.text_data(SliceBacking.Anonymous)
                builder.emit_value(Operation.ProjectByteTail(bp, place_v.slot), anon_bytes, span)
                let bv = try builder.pop_value(span)
                builder.emit_value(Operation.Ext(ExtOp.make(3u8, anon_text, bv.slot)), anon_text, span)
                try builder.pop_value(span)
            } else if let present((bp, _)) = builder.types.product_place(hv.value_type),
                checked[bp.module_index].products[bp.index].layout.is_none() {
                let rbp_ty = builder.types.read_byte_product(bp)
                builder.emit_value(Operation.Ext(ExtOp.make(3u8, rbp_ty, hv.slot)), rbp_ty, span)
                let rbp = try builder.pop_value(span)
                let anon_bytes = builder.types.tracked_slice(SliceElement.Byte, SliceBacking.Anonymous)
                let anon_text = builder.types.text_data(SliceBacking.Anonymous)
                builder.emit_value(Operation.ProjectByteTail(bp, rbp.slot), anon_bytes, span)
                let bv = try builder.pop_value(span)
                builder.emit_value(Operation.Ext(ExtOp.make(3u8, anon_text, bv.slot)), anon_text, span)
                try builder.pop_value(span)
            } else {
                let prod_opt: (ProductId, bool)? = if let present((p, _)) = builder.types.product_place(hv.value_type) { present((p, true)) } else if let present(p) = builder.types.product_of(hv.value_type) { present((p, false)) } else { none }
                let present((p, is_pl)) = prod_opt else { throw LoweringError.Inconsistent(span) }
                let present(chain) = unwrap_byte_list_chain(checked, builder.types, p) else { throw LoweringError.Inconsistent(span) }
                var cur_v = if let present(r) = hv.root {
                    track_temp_format_root(mut builder, r)
                    try builder.read_value(hv, span, false)
                } else if is_pl {
                    hv
                } else {
                    try builder.address(hv, span)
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
                let anon_text = builder.types.text_data(SliceBacking.Anonymous)
                builder.emit_value(Operation.Ext(ExtOp.make(8u8, anon_bytes, p_v.slot, l_v.slot)), anon_bytes, span)
                let b_v = try builder.pop_value(span)
                builder.emit_value(Operation.Ext(ExtOp.make(3u8, anon_text, b_v.slot)), anon_text, span)
                try builder.pop_value(span)
            }
            builder.emit_value(Operation.Call(FunctionId(tf_fn.module_index, tf_fn.index),
                alloc.vec.from_array([text_val.slot, prefix_text.slot])), builder.types.product_data(field_prod), span)
            field_slots.push((try builder.pop_value(span)).slot)
        }
    }
    raw_piece.push(b'"')
    let tail_bytes = try decode_format_piece(raw_piece.as_slice(), span)
    let static_text = builder.types.text_data(SliceBacking.Static)
    builder.emit_value(Operation.StaticView(take tail_bytes, true), static_text, span)
    let tail_text = try builder.pop_value(span)
    let site = 0x8000_0000u32 | id.index
    let stack_slice_ty = builder.types.tracked_slice(SliceElement.Product(field_prod), SliceBacking.Temporary(site))
    builder.emit_value(Operation.StackSlice(site, field_prod, take field_slots), stack_slice_ty, span)
    let slice_val = try builder.pop_value(span)
    builder.emit_value(Operation.Call(FunctionId(msg_fn.module_index, msg_fn.index),
        alloc.vec.from_array([slice_val.slot, tail_text.slot])), view, span)
}
