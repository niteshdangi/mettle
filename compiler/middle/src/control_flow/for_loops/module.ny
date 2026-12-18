import alloc.vec.{ List, with_capacity }
import nylon_foundation.Span
import nylon_frontend.{ Binding, BodyFacts, CheckedModule, SourceFile, SourceModule }
import nylon_frontend as frontend
import nylon_ir.{ Arithmetic, Bitwise, Comparison, Edge, ExtOp, Instruction, Operation, Terminator }
import nylon_syntax.{ NodeId, NodeKind, Parsed }
import nylon_types.{ DataType, FieldType, Pointee, PointerAccess, Scalar, SliceBacking, SliceElement }
import super.super.{ Builder, LoopFrame, LoweringError, Operator, UnsupportedReason, Value, Work, child, find_local_slot_in_subtree, find_local_type_in_subtree, lower, operator, owns_value, value_type }
import super.super.patterns.{ field_data_type, lower_tuple_pattern }
import nylon_frontend.{ source_file }
import nylon_ir.{ FunctionId, Shift }
import nylon_types.{ CopyPayload, ProductId }
import super.super.{ find_iterator_next, find_product_by_name }
import super.super.places.{ lower_read_slice_element }


fn decode_utf8_cont_byte<region r>(mut builder: Builder<region r>, base_slot: usize, index_slot: usize, offset: usize, at: Span): Value throws LoweringError {
    builder.emit(Operation.Integer(Scalar.Usize, offset as u128), Scalar.Usize, at)
    let off_v = try builder.pop_value(at)
    builder.emit(Operation.Arithmetic(Arithmetic.Add, Scalar.Usize, index_slot, off_v.slot), Scalar.Usize, at)
    let byte_idx = try builder.pop_value(at)
    builder.emit_value(Operation.SliceIndex(base_slot, byte_idx.slot, Scalar.Usize, DataType.from_scalar(Scalar.U8), false), DataType.from_scalar(Scalar.U8), at)
    let b_u8 = try builder.pop_value(at)
    builder.emit(Operation.Cast(Scalar.U8, Scalar.U32, b_u8.slot), Scalar.U32, at)
    let b_u32 = try builder.pop_value(at)
    builder.emit(Operation.Integer(Scalar.U32, 0x3fu128), Scalar.U32, at)
    let mask = try builder.pop_value(at)
    builder.emit(Operation.Bitwise(Bitwise.And, Scalar.U32, b_u32.slot, mask.slot), Scalar.U32, at)
    try builder.pop_value(at)
}

fn emit_utf8_char_done<region r>(mut builder: Builder<region r>, cp_u32: Value, index_slot: usize, step: usize, keep_values: usize, utf8_done: usize, at: Span): Unit throws LoweringError {
    builder.emit_value(Operation.Ext(ExtOp.make(3u8, DataType.from_scalar(Scalar.Char), cp_u32.slot)), DataType.from_scalar(Scalar.Char), at)
    let ch_val = try builder.pop_value(at)
    builder.emit(Operation.Integer(Scalar.Usize, step as u128), Scalar.Usize, at)
    let step_v = try builder.pop_value(at)
    builder.emit(Operation.Arithmetic(Arithmetic.Add, Scalar.Usize, index_slot, step_v.slot), Scalar.Usize, at)
    let next_idx = try builder.pop_value(at)
    builder.values.truncate(keep_values)
    let base_e = builder.edge(utf8_done)
    var args = alloc.vec.from_array([ch_val.slot, next_idx.slot])
    for ex in base_e.arguments.as_slice() { args.push(ex) }
    builder.close(Terminator.Jump(Edge(utf8_done, take args)))
}

internal fn lower_for_start<region r>(mut builder: Builder<region r>, read sources: List<SourceModule>, read source: SourceFile, read parsed: Parsed, read expressions: BodyFacts, read checked: List<CheckedModule>, id: NodeId, range_id: NodeId): Unit throws LoweringError {
    let item = parsed.nodes[id.index as usize]
    let range = parsed.nodes[range_id.index as usize]
    let at = item.span
    var slice_elem: DataType? = none
    var list_elem: DataType? = none
    var list_elem_mut = false
    var map_iter: (DataType, Value)? = none
    var text_iter = false
    var set_iter = false
    var base_opt: Value? = if range.kind.is(NodeKind.Range) { none } else { present(try builder.pop_value(at)) }
    if let present(base) = base_opt, let present(iter_id) = if let present((p, _)) = builder.types.product_place(base.value_type) { present(p) } else if let present(p) = builder.types.product_of(base.value_type) { present(p) } else if let present((p, _)) = builder.types.region_product_of(base.value_type) { present(p) } else { none } {
        let iprod = read checked[iter_id.module_index].products[iter_id.index]
        let is_list = iprod.name.as_slice() == b"List" && iprod.fields.len() == 4usize &&
            iprod.fields[0usize].name.as_slice() == b"ptr" && iprod.fields[1usize].name.as_slice() == b"len" &&
            iprod.fields[2usize].name.as_slice() == b"cap" && iprod.fields[3usize].name.as_slice() == b"a" &&
            builder.types.field_pointer_of(iprod.fields[0usize].field_type).is_present()
        let is_map = !iprod.fields.is_empty() && (if let FieldType.Store(ft0) = iprod.fields[0usize].field_type,
            let present(tbl_id) = builder.types.product_of(DataType.Store(ft0)),
            checked[tbl_id.module_index].products[tbl_id.index].fields.len() >= 3usize,
            let present(tpt0) = builder.types.field_pointer_of(checked[tbl_id.module_index].products[tbl_id.index].fields[0usize].field_type),
            let Pointee.Product(_) = tpt0.pointee,
            let present(tpt1) = builder.types.field_pointer_of(checked[tbl_id.module_index].products[tbl_id.index].fields[1usize].field_type),
            let Pointee.Scalar(Scalar.U8) = tpt1.pointee { true } else { false })
        let is_set = !iprod.fields.is_empty() && (if let FieldType.Store(ft0) = iprod.fields[0usize].field_type,
            let present(inner_map_id) = builder.types.product_of(DataType.Store(ft0)),
            !checked[inner_map_id.module_index].products[inner_map_id.index].fields.is_empty(),
            let FieldType.Store(ift0) = checked[inner_map_id.module_index].products[inner_map_id.index].fields[0usize].field_type,
            let present(tbl_id) = builder.types.product_of(DataType.Store(ift0)),
            checked[tbl_id.module_index].products[tbl_id.index].fields.len() >= 3usize,
            let present(tpt0) = builder.types.field_pointer_of(checked[tbl_id.module_index].products[tbl_id.index].fields[0usize].field_type),
            let Pointee.Product(_) = tpt0.pointee,
            let present(tpt1) = builder.types.field_pointer_of(checked[tbl_id.module_index].products[tbl_id.index].fields[1usize].field_type),
            let Pointee.Scalar(Scalar.U8) = tpt1.pointee { true } else { false })
        let present(fact) = expressions.expression(id) else { throw LoweringError.Inconsistent(at) }
        let has_witness = match fact.binding {
            present(Binding.IteratorLoop(_, _) | Binding.IterableLoop(_, _, _)) => true,
            _ => false
        }
        if has_witness || (!is_list && !is_map && !is_set) {
            let body_id = parsed.children[(item.children.end - 1u32) as usize]
            let offset = if frontend.loop_label(parsed, item).is_present() { 1usize } else { 0usize }
            let pat_id = child(parsed, item, offset)
            let (make_opt, iterator): (FunctionId?, (FunctionId, nylon_types.CopyPayload)?) = match fact.binding {
                present(Binding.IterableLoop(make_fn, next, _)) => {
                    let present(payload) = builder.types.optional_payload_of(checked[next.module_index].functions[next.index].result) else { throw LoweringError.Inconsistent(at) }
                    (present(FunctionId(make_fn.module_index, make_fn.index)), present((FunctionId(next.module_index, next.index), payload)))
                },
                present(Binding.IteratorLoop(next, _)) => {
                    let present(payload) = builder.types.optional_payload_of(checked[next.module_index].functions[next.index].result) else { throw LoweringError.Inconsistent(at) }
                    (none, present((FunctionId(next.module_index, next.index), payload)))
                },
                _ => (none, find_iterator_next(sources, checked, builder.types, iter_id))
            }
            if let present((next_fn, payload)) = iterator {
                var iter_base = base
                var borrow_base_root: usize? = none
                if let present(make_fn) = make_opt {
                    let make_sig = read checked[make_fn.module_index].functions[make_fn.index]
                    let make_param = make_sig.parameters[0usize]
                    let make_arg = if builder.types.mut_product_place(make_param).is_present() {
                        if let present(br) = base.root { borrow_base_root = present(br) }
                        if builder.types.mut_product_place(base.value_type).is_present() { base }
                        else if base.root.is_present() { try builder.read_value(base, at, true) }
                        else {
                            try builder.address(base, at)
                            try builder.pop_value(at)
                        }
                    } else if builder.types.product_place(make_param).is_present() {
                        if let present(br) = base.root { borrow_base_root = present(br) }
                        if builder.types.product_place(base.value_type).is_present() { base }
                        else if base.root.is_present() { try builder.read_value(base, at, false) }
                        else {
                            try builder.address(base, at)
                            try builder.pop_value(at)
                        }
                    } else {
                        try builder.take_value(base, at)
                    }
                    var iter_res = make_sig.result
                    if builder.types.region_parameter_of(iter_res) == present(0usize) {
                        var backing = if let present(b) = builder.types.region_backing_of(make_arg.value_type), !b.is(SliceBacking.Anonymous) { b } else { SliceBacking.Anonymous }
                        if backing.is(SliceBacking.Anonymous) {
                            let cur_block = read builder.blocks[builder.current]
                            let nparams = cur_block.parameters.len()
                            var cursor = make_arg.slot
                            while cursor < nparams + cur_block.instructions.len() {
                                if cursor < nparams {
                                    if let present(b) = builder.types.region_backing_of(cur_block.parameters[cursor]), !b.is(SliceBacking.Anonymous) {
                                        backing = b
                                    }
                                    break
                                }
                                match read cur_block.instructions[cursor - nparams].operation {
                                    Operation.Parameter(pidx) => {
                                        if cursor != make_arg.slot || builder.types.is_receiver_borrow(make_arg.value_type) || builder.types.mut_product_place(make_arg.value_type).is_present() {
                                            backing = SliceBacking.Parameter(pidx)
                                        }
                                        break
                                    },
                                    Operation.ProjectStorage(_, _, base_slot) | Operation.ProjectOptionalField(_, _, _, base_slot) | Operation.ProjectByteTail(_, base_slot) | Operation.TextBytes(base_slot) => {
                                        if base_slot >= cursor { break }
                                        cursor = base_slot
                                    },
                                    Operation.Ext(ext) => {
                                        if ext.kind != 3u8 || ext.a >= cursor { break }
                                        cursor = ext.a
                                    },
                                    Operation.Call(call_target, call_args) => {
                                        let callee_sig = read checked[call_target.module_index].functions[call_target.index]
                                        if !builder.types.is_receiver_borrow(callee_sig.result) { break }
                                        let source = if let present(src) = callee_sig.result_source { src } else { 0usize }
                                        if source >= call_args.len() || call_args[source] >= cursor { break }
                                        cursor = call_args[source]
                                    },
                                    _ => { break }
                                }
                            }
                        }
                        if let present(resolved) = builder.types.with_backing(iter_res, backing) { iter_res = resolved }
                    }
                    builder.emit_value(Operation.Call(make_fn, alloc.vec.from_array([make_arg.slot])), iter_res, at)
                    if owns_value(checked, builder.types, iter_res) { try builder.protect(iter_res, at) }
                    iter_base = try builder.pop_value(at)
                }
                let iter_place = if let present(_) = builder.types.mut_product_place(iter_base.value_type) { iter_base }
                    else if iter_base.root.is_present() { try builder.read_value(iter_base, at, true) }
                    else {
                        try builder.address(iter_base, at)
                        try builder.pop_value(at)
                    }
                let locals = builder.locals.len()
                let pending = builder.values.len()
                let exit = builder.continuation(none, at)
                builder.values.push(iter_place)
                let header = builder.continuation(none, at)
                let frame = LoopFrame(id.index, header, present(exit), locals, pending, false, 1usize, present(header), builder.owned.len())
                let entry_e = builder.edge(header)
                builder.close(Terminator.Jump(take entry_e))
                builder.enter(header)
                let cur_iter = builder.values[pending]
                let opt_ty = builder.types.optional_data(payload)
                builder.emit_value(Operation.Call(next_fn, alloc.vec.from_array([cur_iter.slot])), opt_ty, at)
                if owns_value(checked, builder.types, opt_ty) { try builder.protect(opt_ty, at) }
                let next_opt = try builder.pop_value(at)
                let exit_edge = try builder.loop_edge(exit, frame, pending, none, at)
                builder.loops.push(frame)
                let elem_val = if let present(src_root) = next_opt.root {
                    let dest = builder.new_root(builder.types.copy_value_type(payload))
                    let present(dest_root) = dest.root else { throw LoweringError.Inconsistent(at) }
                    let run_body = builder.continuation(none, at)
                    let body_edge = builder.edge(run_body)
                    builder.close(Terminator.SwitchOwnedOptional(payload, src_root, dest_root, take body_edge, take exit_edge))
                    builder.enter(run_body)
                    dest
                } else {
                    let run_body = builder.continuation(present(builder.types.copy_value_type(payload)), at)
                    let body_edge = builder.edge(run_body)
                    builder.close(Terminator.SwitchOptional(payload, next_opt.slot, take body_edge, take exit_edge))
                    builder.enter(run_body)
                    try builder.pop_value(at)
                }
                let binding = match fact.binding {
                    present(Binding.IterableLoop(_, _, loop_slot)) => loop_slot,
                    present(Binding.IteratorLoop(_, loop_slot)) => loop_slot,
                    present(Binding.Local(slot)) => present(slot),
                    _ => none
                }
                if let present(slot) = binding {
                    var v = elem_val
                    if expressions.local_is_addressed(slot) && v.root.is_none() && builder.types.stored_type(v.value_type).is_none() && builder.types.as_place(v.value_type).is_present() {
                        try builder.address(v, at)
                        v = try builder.pop_value(at)
                    }
                    try builder.bind(expressions, slot, v, at)
                } else if parsed.nodes[pat_id.index as usize].kind.is(NodeKind.PatternTuple) {
                    try lower_tuple_pattern(mut builder, source, parsed, expressions, checked, pat_id, elem_val)
                } else if elem_val.root.is_present() {
                    builder.drop_value(elem_val, at)
                }
                if let present(br) = borrow_base_root {
                    var in_local = false
                    for lb in builder.locals.as_slice() {
                        if lb.value.root == present(br) { in_local = true; break }
                    }
                    if !in_local { builder.work.push(Work.DropRoot(br, at)) }
                }
                if let present(br) = iter_base.root {
                    var in_local = false
                    for lb in builder.locals.as_slice() {
                        if lb.value.root == present(br) { in_local = true; break }
                    }
                    if !in_local { builder.work.push(Work.DropRoot(br, at)) }
                }
                builder.work.push(Work.LoopEnd(at))
                builder.work.push(Work.ContinueLoop(at))
                builder.work.push(Work.Discard(at))
                builder.work.push(Work.LeaveScope(locals, at))
                builder.work.push(Work.Evaluate(body_id))
                return
            }
            let is_place = builder.types.stored_type(base.value_type).is_present()
            let resolve_slots_bkt = if let present(Binding.Local(for_slot)) = fact.binding {
                if let present(bt) = find_local_type_in_subtree(mut builder.types, parsed, expressions, body_id, for_slot) { present(bt) }
                else if let present(vt) = value_type(mut builder.types, fact), !vt.is_scalar(Scalar.Unit) { present(vt) }
                else { none }
            } else { none }
            let set_keys_info: (ProductId, ProductId, ProductId, ProductId?, bool)? = {
                if iprod.fields.len() == 1usize, let FieldType.Store(ft0) = iprod.fields[0usize].field_type,
                    let present(f0) = builder.types.product_of(DataType.Store(ft0)) {
                    let p0 = read checked[f0.module_index].products[f0.index]
                    let pair_opt: (ProductId, ProductId, ProductId?)? = if p0.fields.len() >= 3usize,
                        let FieldType.Store(p0ft0) = p0.fields[0usize].field_type,
                        let present(CopyPayload.Product(slots_id) | CopyPayload.ReadProduct(slots_id)) = builder.types.optional_payload_of(DataType.Store(p0ft0)) {
                        present((f0, slots_id, none))
                    } else if p0.fields.len() == 1usize, let FieldType.Store(p0ft0) = p0.fields[0usize].field_type,
                        let present(f1) = builder.types.product_of(DataType.Store(p0ft0)) {
                        let p1 = read checked[f1.module_index].products[f1.index]
                        if p1.fields.len() >= 3usize,
                            let FieldType.Store(p1ft0) = p1.fields[0usize].field_type,
                            let present(CopyPayload.Product(slots_id) | CopyPayload.ReadProduct(slots_id)) = builder.types.optional_payload_of(DataType.Store(p1ft0)) {
                            present((f1, slots_id, present(f0)))
                        } else { none }
                    } else { none }
                    if let present((inner_f, slots_id, mid_opt)) = pair_opt {
                        let sfields = read checked[slots_id.module_index].products[slots_id.index].fields
                        if sfields.len() >= 3usize,
                            let present(spt0) = builder.types.field_pointer_of(sfields[0usize].field_type),
                            let Pointee.Product(bkt_id) = spt0.pointee {
                            present((inner_f, slots_id, bkt_id, mid_opt, false))
                        } else if sfields.len() == 2usize,
                            let present((Pointee.Product(mu_id), SliceBacking.Parameter(_))) = builder.types.field_slice_of(sfields[0usize].field_type) {
                            let bkt_id = if !checked[mu_id.module_index].products[mu_id.index].fields.is_empty(),
                                let FieldType.Store(muft0) = checked[mu_id.module_index].products[mu_id.index].fields[0usize].field_type,
                                let present(inner_bkt) = builder.types.product_of(DataType.Store(muft0)) {
                                inner_bkt
                            } else { mu_id }
                            present((inner_f, slots_id, bkt_id, mid_opt, true))
                        } else if sfields.len() == 2usize,
                            ({
                                let sft0 = sfields[0usize].field_type.id()
                                builder.types.byte_slice_pointer_of(DataType.Store(sft0)).is_present() ||
                                    (if let present((Pointee.Scalar(Scalar.U8), SliceBacking.Parameter(_))) = builder.types.field_slice_of(sfields[0usize].field_type) { true } else { false })
                            }),
                            let present(want_key) = resolve_slots_bkt {
                            let norm_key = if let present(tp) = builder.types.pointer_of(want_key) { builder.types.pointee_value_type(tp.pointee) } else { match want_key {
                                _ => builder.types.stored_type(want_key).or(want_key),
                            } }
                            let mod_prods = read checked[slots_id.module_index].products
                            var matched_bkt: ProductId? = none
                            for pi in 0usize..mod_prods.len() {
                                let cand = read mod_prods[pi]
                                if cand.name.as_slice() != b"Bucket" || cand.fields.len() != 2usize { continue }
                                if let success(kdt) = capture field_data_type(mut builder.types, cand.fields[0usize].field_type, at), kdt.is(norm_key) {
                                    let cid = ProductId(slots_id.module_index, pi)
                                    let cft1 = cand.fields[1usize].field_type.id()
                                    if DataType.Store(cft1).is_scalar(Scalar.Unit) {
                                        matched_bkt = present(cid)
                                        break
                                    }
                                }
                            }
                            if let present(bkt_id) = matched_bkt {
                                present((inner_f, slots_id, bkt_id, mid_opt, true))
                            } else { none }
                        } else { none }
                    } else { none }
                } else { none }
            }
            if let present((inner_iter_id, slots_id, bkt_id, mid_wrap, slice_slots)) = set_keys_info {
                var cur_v = if let present((rp, _)) = builder.types.region_product_of(base.value_type) {
                    let place_ty = builder.types.place(Pointee.Product(rp), PointerAccess.Read)
                    builder.emit_value(Operation.Ext(ExtOp.make(3u8, place_ty, base.slot)), place_ty, at)
                    let pl = try builder.pop_value(at)
                    let first_id = if let present(mw) = mid_wrap { mw } else { inner_iter_id }
                    builder.emit_value(Operation.LoadField(iter_id, 0usize, pl.slot), builder.types.product_data(first_id), at)
                    try builder.pop_value(at)
                } else if is_place || base.root.is_present() {
                    let pl = if base.root.is_present() { try builder.read_value(base, at, false) } else { base }
                    let first_id = if let present(mw) = mid_wrap { mw } else { inner_iter_id }
                    builder.emit_value(Operation.LoadField(iter_id, 0usize, pl.slot), builder.types.product_data(first_id), at)
                    try builder.pop_value(at)
                } else {
                    let first_id = if let present(mw) = mid_wrap { mw } else { inner_iter_id }
                    builder.emit_value(Operation.Project(iter_id, 0usize, base.slot), builder.types.product_data(first_id), at)
                    try builder.pop_value(at)
                }
                if let present(mw) = mid_wrap {
                    builder.emit_value(Operation.Project(mw, 0usize, cur_v.slot), builder.types.product_data(inner_iter_id), at)
                    cur_v = try builder.pop_value(at)
                }
                let inner_v = cur_v
                let slots_opt_ty = builder.types.optional_data(CopyPayload.Product(slots_id))
                builder.emit_value(Operation.Project(inner_iter_id, 0usize, inner_v.slot), slots_opt_ty, at)
                let items_opt = try builder.pop_value(at)
                let locals = builder.locals.len()
                let pending = builder.values.len()
                let exit = builder.continuation(none, at)
                let has_slots = builder.continuation(present(builder.types.product_data(slots_id)), at)
                let yes_e = builder.edge(has_slots)
                let no_e = builder.edge(exit)
                builder.close(Terminator.SwitchOptional(CopyPayload.Product(slots_id), items_opt.slot, take yes_e, take no_e))
                builder.enter(has_slots)
                let slots_v = try builder.pop_value(at)
                let (ptr_val, ctrl_val, cap_val) = if slice_slots {
                    let items_dt = try field_data_type(mut builder.types, checked[slots_id.module_index].products[slots_id.index].fields[0usize].field_type, at)
                    let ctrl_dt = try field_data_type(mut builder.types, checked[slots_id.module_index].products[slots_id.index].fields[1usize].field_type, at)
                    builder.emit_value(Operation.Project(slots_id, 0usize, slots_v.slot), items_dt, at)
                    let items_sl = try builder.pop_value(at)
                    builder.emit_value(Operation.Project(slots_id, 1usize, slots_v.slot), ctrl_dt, at)
                    let ctrl_sl = try builder.pop_value(at)
                    let bkt_ptr_ty = builder.types.thin_pointer(nylon_types.ThinPointer(nylon_types.PointerAccess.Read, Pointee.Product(bkt_id)))
                    let ctrl_ptr_ty = builder.types.thin_pointer(nylon_types.ThinPointer(nylon_types.PointerAccess.Read, Pointee.Scalar(Scalar.U8)))
                    builder.emit_value(Operation.Ext(ExtOp.make(25u8, bkt_ptr_ty, items_sl.slot)), bkt_ptr_ty, at)
                    let pv = try builder.pop_value(at)
                    builder.emit_value(Operation.Ext(ExtOp.make(25u8, ctrl_ptr_ty, ctrl_sl.slot)), ctrl_ptr_ty, at)
                    let cv = try builder.pop_value(at)
                    let ctrl_len_slot = if builder.types.byte_slice_pointer_of(ctrl_sl.value_type).is_present() {
                        let slice_ty = builder.types.tracked_slice(SliceElement.Byte, SliceBacking.Anonymous)
                        builder.emit_value(Operation.RawToByteSlice(ctrl_sl.slot), slice_ty, at)
                        (try builder.pop_value(at)).slot
                    } else { ctrl_sl.slot }
                    builder.emit(Operation.SliceLength(ctrl_len_slot), Scalar.Usize, at)
                    let cp = try builder.pop_value(at)
                    (pv, cv, cp)
                } else {
                    let ptr_dt = try field_data_type(mut builder.types, checked[slots_id.module_index].products[slots_id.index].fields[0usize].field_type, at)
                    let ctrl_dt = try field_data_type(mut builder.types, checked[slots_id.module_index].products[slots_id.index].fields[1usize].field_type, at)
                    builder.emit_value(Operation.Project(slots_id, 0usize, slots_v.slot), ptr_dt, at)
                    let pv = try builder.pop_value(at)
                    builder.emit_value(Operation.Project(slots_id, 1usize, slots_v.slot), ctrl_dt, at)
                    let cv = try builder.pop_value(at)
                    builder.emit_value(Operation.Project(slots_id, 2usize, slots_v.slot), DataType.from_scalar(Scalar.Usize), at)
                    let cp = try builder.pop_value(at)
                    (pv, cv, cp)
                }
                builder.emit(Operation.Integer(Scalar.Usize, 0u128), Scalar.Usize, at)
                let zero_v = try builder.pop_value(at)
                builder.values.push(zero_v)
                builder.values.push(cap_val)
                builder.values.push(ptr_val)
                builder.values.push(ctrl_val)
                let header = builder.continuation(none, at)
                let frame = LoopFrame(id.index, header, present(exit), locals, pending, false, 4usize, none, builder.owned.len())
                let entry_e = builder.edge(header)
                builder.close(Terminator.Jump(take entry_e))
                builder.enter(header)
                let cur_i = builder.values[pending]
                let end_c = builder.values[pending + 1usize]
                builder.emit(Operation.Compare(Comparison.Less, Scalar.Usize, cur_i.slot, end_c.slot), Scalar.Bool, at)
                let cond = try builder.pop_value(at)
                let run_body = builder.continuation(none, at)
                let body_edge = builder.edge(run_body)
                let exit_edge = try builder.loop_edge(exit, frame, pending, none, at)
                builder.loops.push(frame)
                builder.close(Terminator.Branch(cond.slot, take body_edge, take exit_edge))
                builder.enter(run_body)
                let idx = builder.values[pending]
                let cptr = builder.values[pending + 3usize]
                builder.emit_value(Operation.Ext(ExtOp.make(4u8, DataType.from_scalar(Scalar.U8), cptr.slot, idx.slot)), cptr.value_type, at)
                let cp = try builder.pop_value(at)
                builder.emit(Operation.Ext(ExtOp.make(5u8, DataType.from_scalar(Scalar.U8), cp.slot)), Scalar.U8, at)
                let cv = try builder.pop_value(at)
                builder.emit(Operation.Integer(Scalar.U8, 128u128), Scalar.U8, at)
                let lim = try builder.pop_value(at)
                builder.emit(Operation.Compare(Comparison.Less, Scalar.U8, cv.slot, lim.slot), Scalar.Bool, at)
                let occ = try builder.pop_value(at)
                let hit = builder.continuation(none, at)
                let skip = builder.continuation(none, at)
                let hy = builder.edge(hit)
                let hn = builder.edge(skip)
                builder.close(Terminator.Branch(occ.slot, take hy, take hn))
                builder.enter(skip)
                try builder.continue_loop(builder.loops.len() - 1usize, at)
                builder.enter(hit)
                if let present(Binding.Local(slot)) = fact.binding {
                    let pv = builder.values[pending + 2usize]
                    let ci = builder.values[pending]
                    builder.emit_value(Operation.Ext(ExtOp.make(4u8, builder.types.product_data(bkt_id), pv.slot, ci.slot)), pv.value_type, at)
                    let eptr = try builder.pop_value(at)
                    builder.emit_value(Operation.Ext(ExtOp.make(3u8, builder.types.place(Pointee.Product(bkt_id), PointerAccess.Read), eptr.slot)), builder.types.place(Pointee.Product(bkt_id), PointerAccess.Read), at)
                    let bkt_val = try builder.pop_value(at)
                    let key_ft = checked[bkt_id.module_index].products[bkt_id.index].fields[0usize].field_type
                    let key_dt = try field_data_type(mut builder.types, key_ft, at)
                    var bound_val = if owns_value(checked, builder.types, key_dt), let present(kp) = builder.types.as_read_place(key_dt) {
                        builder.emit_value(Operation.ProjectStorage(bkt_id, 0usize, bkt_val.slot), kp, at)
                        try builder.pop_value(at)
                    } else {
                        builder.emit_value(Operation.LoadField(bkt_id, 0usize, bkt_val.slot), key_dt, at)
                        try builder.pop_value(at)
                    }
                    if expressions.local_is_addressed(slot) && bound_val.root.is_none() && builder.types.stored_type(bound_val.value_type).is_none() && builder.types.as_place(bound_val.value_type).is_present() {
                        try builder.address(bound_val, at)
                        bound_val = try builder.pop_value(at)
                    }
                    try builder.bind(expressions, slot, bound_val, at)
                }
                if let present(br) = base.root {
                    var in_local = false
                    for lb in builder.locals.as_slice() {
                        if lb.value.root == present(br) { in_local = true; break }
                    }
                    if !in_local { builder.work.push(Work.DropRoot(br, at)) }
                }
                builder.work.push(Work.LoopEnd(at))
                builder.work.push(Work.ForStep(at, false))
                builder.work.push(Work.ContinueLoop(at))
                builder.work.push(Work.Discard(at))
                builder.work.push(Work.LeaveScope(locals, at))
                builder.work.push(Work.Evaluate(body_id))
                return
            }
            if iprod.name.as_slice() == b"Iter" || iprod.name.as_slice() == b"SplitPaths" {
                let is_split = iprod.name.as_slice() == b"SplitPaths"
                let raw_bytes = if is_split {
                    let p_dt = try field_data_type(mut builder.types, iprod.fields[0usize].field_type, at)
                    let p_val = if let present((rp, _)) = builder.types.region_product_of(base.value_type) {
                        let place_ty = builder.types.place(Pointee.Product(rp), PointerAccess.Read)
                        builder.emit_value(Operation.Ext(ExtOp.make(3u8, place_ty, base.slot)), place_ty, at)
                        let pl = try builder.pop_value(at)
                        builder.emit_value(Operation.LoadField(iter_id, 0usize, pl.slot), p_dt, at)
                        try builder.pop_value(at)
                    } else if is_place || base.root.is_present() {
                        let pl = if base.root.is_present() { try builder.read_value(base, at, false) } else { base }
                        builder.emit_value(Operation.LoadField(iter_id, 0usize, pl.slot), p_dt, at)
                        try builder.pop_value(at)
                    } else {
                        builder.emit_value(Operation.Project(iter_id, 0usize, base.slot), p_dt, at)
                        try builder.pop_value(at)
                    }
                    if let present(os_id) = builder.types.read_byte_product_of(p_val.value_type) {
                        let slice_ty = builder.types.tracked_slice(SliceElement.Byte, SliceBacking.Anonymous)
                        builder.emit_value(Operation.ProjectByteTail(os_id, p_val.slot), slice_ty, at)
                        try builder.pop_value(at)
                    } else if let present(pt) = builder.types.pointer_of(p_val.value_type), let Pointee.Product(os_id) = pt.pointee {
                        let rbp_ty = builder.types.read_byte_product(os_id)
                        builder.emit_value(Operation.Ext(ExtOp.make(5u8, rbp_ty, p_val.slot)), rbp_ty, at)
                        let rbp = try builder.pop_value(at)
                        let slice_ty = builder.types.tracked_slice(SliceElement.Byte, SliceBacking.Anonymous)
                        builder.emit_value(Operation.ProjectByteTail(os_id, rbp.slot), slice_ty, at)
                        try builder.pop_value(at)
                    } else if let present(_) = builder.types.pointer_of(p_val.value_type) {
                        let slice_ty = builder.types.tracked_slice(SliceElement.Byte, SliceBacking.Anonymous)
                        builder.emit_value(Operation.Ext(ExtOp.make(5u8, slice_ty, p_val.slot)), slice_ty, at)
                        try builder.pop_value(at)
                    } else { p_val }
                } else {
                    let cft0 = iprod.fields[0usize].field_type.id()
                    let present(comp_id) = builder.types.product_of(DataType.Store(cft0)) else { throw LoweringError.Inconsistent(range.span) }
                    let comp_v = if let present((rp, _)) = builder.types.region_product_of(base.value_type) {
                        let place_ty = builder.types.place(Pointee.Product(rp), PointerAccess.Read)
                        builder.emit_value(Operation.Ext(ExtOp.make(3u8, place_ty, base.slot)), place_ty, at)
                        let pl = try builder.pop_value(at)
                        builder.emit_value(Operation.LoadField(iter_id, 0usize, pl.slot), builder.types.product_data(comp_id), at)
                        try builder.pop_value(at)
                    } else if is_place || base.root.is_present() {
                        let pl = if base.root.is_present() { try builder.read_value(base, at, false) } else { base }
                        builder.emit_value(Operation.LoadField(iter_id, 0usize, pl.slot), builder.types.product_data(comp_id), at)
                        try builder.pop_value(at)
                    } else {
                        builder.emit_value(Operation.Project(iter_id, 0usize, base.slot), builder.types.product_data(comp_id), at)
                        try builder.pop_value(at)
                    }
                    let p_dt = try field_data_type(mut builder.types, checked[comp_id.module_index].products[comp_id.index].fields[0usize].field_type, at)
                    builder.emit_value(Operation.Project(comp_id, 0usize, comp_v.slot), p_dt, at)
                    let path_v = try builder.pop_value(at)
                    if let present(path_id) = builder.types.read_byte_product_of(path_v.value_type) {
                        let slice_ty = builder.types.tracked_slice(SliceElement.Byte, SliceBacking.Anonymous)
                        builder.emit_value(Operation.ProjectByteTail(path_id, path_v.slot), slice_ty, at)
                        try builder.pop_value(at)
                    } else if let present(pt) = builder.types.pointer_of(path_v.value_type), let Pointee.Product(path_id) = pt.pointee {
                        let rbp_ty = builder.types.read_byte_product(path_id)
                        builder.emit_value(Operation.Ext(ExtOp.make(5u8, rbp_ty, path_v.slot)), rbp_ty, at)
                        let rbp = try builder.pop_value(at)
                        let slice_ty = builder.types.tracked_slice(SliceElement.Byte, SliceBacking.Anonymous)
                        builder.emit_value(Operation.ProjectByteTail(path_id, rbp.slot), slice_ty, at)
                        try builder.pop_value(at)
                    } else if let present(_) = builder.types.pointer_of(path_v.value_type) {
                        let slice_ty = builder.types.tracked_slice(SliceElement.Byte, SliceBacking.Anonymous)
                        builder.emit_value(Operation.Ext(ExtOp.make(5u8, slice_ty, path_v.slot)), slice_ty, at)
                        try builder.pop_value(at)
                    } else { path_v }
                }
                let sep: u8 = if is_split { b':' } else { b'/' }
                let target_prod = if is_split { find_product_by_name(checked, b"PathBuf") } else { find_product_by_name(checked, b"OsStr") }
                builder.emit(Operation.SliceLength(raw_bytes.slot), Scalar.Usize, at)
                let total_len = try builder.pop_value(at)
                let (start_i, init_finished) = if is_split && iprod.fields.len() >= 3usize {
                    let s_val = if let present((rp, _)) = builder.types.region_product_of(base.value_type) {
                        let place_ty = builder.types.place(Pointee.Product(rp), PointerAccess.Read)
                        builder.emit_value(Operation.Ext(ExtOp.make(3u8, place_ty, base.slot)), place_ty, at)
                        let pl = try builder.pop_value(at)
                        builder.emit_value(Operation.LoadField(iter_id, 1usize, pl.slot), DataType.from_scalar(Scalar.Usize), at)
                        try builder.pop_value(at)
                    } else if is_place || base.root.is_present() {
                        let pl = if base.root.is_present() { try builder.read_value(base, at, false) } else { base }
                        builder.emit_value(Operation.LoadField(iter_id, 1usize, pl.slot), DataType.from_scalar(Scalar.Usize), at)
                        try builder.pop_value(at)
                    } else {
                        builder.emit_value(Operation.Project(iter_id, 1usize, base.slot), DataType.from_scalar(Scalar.Usize), at)
                        try builder.pop_value(at)
                    }
                    let f_val = if let present((rp, _)) = builder.types.region_product_of(base.value_type) {
                        let place_ty = builder.types.place(Pointee.Product(rp), PointerAccess.Read)
                        builder.emit_value(Operation.Ext(ExtOp.make(3u8, place_ty, base.slot)), place_ty, at)
                        let pl = try builder.pop_value(at)
                        builder.emit_value(Operation.LoadField(iter_id, 2usize, pl.slot), DataType.from_scalar(Scalar.Bool), at)
                        try builder.pop_value(at)
                    } else if is_place || base.root.is_present() {
                        let pl = if base.root.is_present() { try builder.read_value(base, at, false) } else { base }
                        builder.emit_value(Operation.LoadField(iter_id, 2usize, pl.slot), DataType.from_scalar(Scalar.Bool), at)
                        try builder.pop_value(at)
                    } else {
                        builder.emit_value(Operation.Project(iter_id, 2usize, base.slot), DataType.from_scalar(Scalar.Bool), at)
                        try builder.pop_value(at)
                    }
                    (s_val, present(f_val))
                } else {
                    builder.emit(Operation.Integer(Scalar.Usize, 0u128), Scalar.Usize, at)
                    (try builder.pop_value(at), none)
                }
                let locals = builder.locals.len()
                let pending = builder.values.len()
                let exit = builder.continuation(none, at)
                builder.values.push(start_i)
                builder.values.push(total_len)
                builder.values.push(raw_bytes)
                if is_split {
                    if let present(fv) = init_finished {
                        builder.values.push(fv)
                    } else {
                        builder.emit(Operation.Boolean(false), Scalar.Bool, at)
                    }
                }
                let carried_count = if is_split { 4usize } else { 3usize }
                let seg_slot = pending + carried_count
                let header = builder.continuation(none, at)
                let frame = LoopFrame(id.index, header, present(exit), locals, pending, false, carried_count, present(header), builder.owned.len())
                let entry_e = builder.edge(header)
                builder.close(Terminator.Jump(take entry_e))
                builder.enter(header)
                let has_more = if is_split {
                    let cur_finished = builder.values[pending + 3usize]
                    builder.emit(Operation.Boolean(false), Scalar.Bool, at)
                    let false_v = try builder.pop_value(at)
                    builder.emit(Operation.Compare(Comparison.Equal, Scalar.Bool, cur_finished.slot, false_v.slot), Scalar.Bool, at)
                    try builder.pop_value(at)
                } else {
                    let cur_pos = builder.values[pending]
                    let cur_len = builder.values[pending + 1usize]
                    builder.emit(Operation.Compare(Comparison.Less, Scalar.Usize, cur_pos.slot, cur_len.slot), Scalar.Bool, at)
                    try builder.pop_value(at)
                }
                let scan_start = builder.continuation(none, at)
                let scan_e = builder.edge(scan_start)
                let exit_e = try builder.loop_edge(exit, frame, pending, none, at)
                builder.loops.push(frame)
                builder.close(Terminator.Branch(has_more.slot, take scan_e, take exit_e))
                builder.enter(scan_start)
                let s0 = builder.values[pending]
                builder.values.push(s0)
                let scan_loop = builder.continuation(none, at)
                let sl_e = builder.edge(scan_loop)
                builder.close(Terminator.Jump(take sl_e))
                builder.enter(scan_loop)
                let seg_end = builder.values[seg_slot]
                let slen2 = builder.values[pending + 1usize]
                builder.emit(Operation.Compare(Comparison.Less, Scalar.Usize, seg_end.slot, slen2.slot), Scalar.Bool, at)
                let in_b = try builder.pop_value(at)
                let check_ch = builder.continuation(none, at)
                let got_seg = builder.continuation(none, at)
                let c_e = builder.edge(check_ch)
                let g_e = builder.edge(got_seg)
                builder.close(Terminator.Branch(in_b.slot, take c_e, take g_e))
                builder.enter(check_ch)
                let ce = builder.values[seg_slot]
                let cb = builder.values[pending + 2usize]
                builder.emit_value(Operation.SliceIndex(cb.slot, ce.slot, Scalar.Usize, DataType.from_scalar(Scalar.U8), false), DataType.from_scalar(Scalar.U8), at)
                let ch = try builder.pop_value(at)
                builder.emit(Operation.Integer(Scalar.U8, sep as u128), Scalar.U8, at)
                let sv = try builder.pop_value(at)
                builder.emit(Operation.Compare(Comparison.Equal, Scalar.U8, ch.slot, sv.slot), Scalar.Bool, at)
                let is_sep = try builder.pop_value(at)
                let adv = builder.continuation(none, at)
                let g2_e = builder.edge(got_seg)
                let a_e = builder.edge(adv)
                builder.close(Terminator.Branch(is_sep.slot, take g2_e, take a_e))
                builder.enter(adv)
                let ae = builder.values[seg_slot]
                builder.emit(Operation.Integer(Scalar.Usize, 1u128), Scalar.Usize, at)
                let one = try builder.pop_value(at)
                builder.emit(Operation.Arithmetic(Arithmetic.Add, Scalar.Usize, ae.slot, one.slot), Scalar.Usize, at)
                builder.values[seg_slot] = try builder.pop_value(at)
                let back_sl = builder.edge(scan_loop)
                builder.close(Terminator.Jump(take back_sl))
                builder.enter(got_seg)
                let seg_begin = builder.values[pending]
                let seg_stop = builder.values[seg_slot]
                let seg_len = builder.values[pending + 1usize]
                let seg_bytes = builder.values[pending + 2usize]
                let slice_ty = builder.types.tracked_slice(SliceElement.Byte, SliceBacking.Anonymous)
                builder.emit_value(Operation.SliceRange(seg_bytes.slot, seg_begin.slot, present(seg_stop.slot), false, DataType.from_scalar(Scalar.U8)), slice_ty, at)
                let seg_slice = try builder.pop_value(at)
                builder.emit(Operation.Compare(Comparison.Less, Scalar.Usize, seg_stop.slot, seg_len.slot), Scalar.Bool, at)
                let has_sep = try builder.pop_value(at)
                builder.values.push(seg_slice)
                let next_start_blk = builder.continuation(present(DataType.from_scalar(Scalar.Usize)), at)
                let plus1_blk = builder.continuation(none, at)
                let at_end_blk = builder.continuation(none, at)
                let p1_e = builder.edge(plus1_blk)
                let ae_e = builder.edge(at_end_blk)
                builder.close(Terminator.Branch(has_sep.slot, take p1_e, take ae_e))
                builder.enter(plus1_blk)
                if is_split {
                    builder.emit(Operation.Boolean(false), Scalar.Bool, at)
                    builder.values[pending + 3usize] = try builder.pop_value(at)
                }
                let st1 = builder.values[seg_slot]
                builder.emit(Operation.Integer(Scalar.Usize, 1u128), Scalar.Usize, at)
                let one2 = try builder.pop_value(at)
                builder.emit(Operation.Arithmetic(Arithmetic.Add, Scalar.Usize, st1.slot, one2.slot), Scalar.Usize, at)
                let j_p1 = builder.edge(next_start_blk)
                builder.close(Terminator.Jump(take j_p1))
                builder.enter(at_end_blk)
                if is_split {
                    builder.emit(Operation.Boolean(true), Scalar.Bool, at)
                    builder.values[pending + 3usize] = try builder.pop_value(at)
                }
                let st2 = builder.values[seg_slot]
                builder.values.push(st2)
                let j_ae = builder.edge(next_start_blk)
                builder.close(Terminator.Jump(take j_ae))
                builder.enter(next_start_blk)
                let new_pos = try builder.pop_value(at)
                let seg_in = try builder.pop_value(at)
                let _ = try builder.pop_value(at)
                builder.values[pending] = new_pos
                let yield_val = if let present(tp) = target_prod {
                    if is_split {
                        var found_ctor: FunctionId? = none
                        let pmod = tp.module_index
                        let psrc = source_file(sources, pmod)
                        let pfns = read checked[pmod].functions
                        for pfi in 0usize..pfns.len() {
                            if checked[pmod].bodies[pfi].expression_count() == 0usize { continue }
                            let pf = read pfns[pfi]
                            if pf.parameters.len() == 1usize && pf.error.is_none() && pf.result.is(builder.types.product_data(tp)) && builder.types.is_byte_view_data(pf.parameters[0usize]) {
                                let pdecl = psrc.syntax.nodes[pf.declaration.index as usize]
                                for pci in pdecl.children.begin..pdecl.children.end {
                                    let pch = psrc.syntax.nodes[psrc.syntax.children[pci as usize].index as usize]
                                    if pch.kind.is(NodeKind.Name) {
                                        let psp = read psrc.bytes.as_slice()[pch.span.begin as usize..pch.span.end as usize]
                                        if psp == b"path_buf_from_bytes" { found_ctor = present(FunctionId(pmod, pfi)) }
                                        break
                                    }
                                }
                                if found_ctor.is_present() { break }
                            }
                        }
                        if let present(cfn) = found_ctor {
                            let tp_dt = builder.types.product_data(tp)
                            builder.emit_value(Operation.Call(cfn, alloc.vec.from_array([seg_in.slot])), tp_dt, at)
                            if owns_value(checked, builder.types, tp_dt) { try builder.protect(tp_dt, at) }
                            try builder.pop_value(at)
                        } else {
                            throw LoweringError.Inconsistent(at)
                        }
                    } else {
                        let rbp_ty = builder.types.read_byte_product(tp)
                        builder.emit_value(Operation.Ext(ExtOp.make(3u8, rbp_ty, seg_in.slot)), rbp_ty, at)
                        try builder.pop_value(at)
                    }
                } else { seg_in }
                if let present(Binding.Local(slot)) = fact.binding {
                    try builder.bind(expressions, slot, yield_val, at)
                } else if yield_val.root.is_present() {
                    builder.drop_value(yield_val, at)
                }
                builder.work.push(Work.LoopEnd(at))
                builder.work.push(Work.ContinueLoop(at))
                builder.work.push(Work.Discard(at))
                builder.work.push(Work.LeaveScope(locals, at))
                builder.work.push(Work.Evaluate(body_id))
                return
            }
        }
    }
    let array = if let present(base) = base_opt {
        if builder.types.is_text_data(base.value_type) {
            let slice_ty = builder.types.tracked_slice(SliceElement.Byte, SliceBacking.Anonymous)
            builder.emit_value(Operation.TextBytes(base.slot), slice_ty, at)
            let bytes_val = try builder.pop_value(at)
            text_iter = true
            builder.emit(Operation.Integer(Scalar.Usize, 0u128), Scalar.Usize, at)
            builder.emit(Operation.SliceLength(bytes_val.slot), Scalar.Usize, at)
            present((bytes_val, none))
        } else if let present(array) = builder.types.array_of(base.value_type) {
            try builder.address(base, at)
            let addr = try builder.pop_value(at)
            builder.emit(Operation.Integer(Scalar.Usize, 0u128), Scalar.Usize, at)
            builder.emit(Operation.Integer(Scalar.Usize, array.count as u128), Scalar.Usize, at)
            present((addr, present(array)))
        } else if let present(st_arr) = builder.types.stored_type(base.value_type), let present(array) = builder.types.array_of(st_arr) {
            builder.emit(Operation.Integer(Scalar.Usize, 0u128), Scalar.Usize, at)
            builder.emit(Operation.Integer(Scalar.Usize, array.count as u128), Scalar.Usize, at)
            present((base, present(array)))
        } else if let present(elem) = builder.types.slice_element_of(base.value_type) {
            slice_elem = present(elem)
            builder.emit(Operation.Integer(Scalar.Usize, 0u128), Scalar.Usize, at)
            builder.emit(Operation.SliceLength(base.slot), Scalar.Usize, at)
            present((base, none))
        } else if let present(list_id) = builder.types.product_or_place(base.value_type),
            checked[list_id.module_index].products[list_id.index].name.as_slice() == b"List" &&
            checked[list_id.module_index].products[list_id.index].fields.len() == 4usize &&
            checked[list_id.module_index].products[list_id.index].fields[0usize].name.as_slice() == b"ptr" &&
            checked[list_id.module_index].products[list_id.index].fields[1usize].name.as_slice() == b"len" &&
            checked[list_id.module_index].products[list_id.index].fields[2usize].name.as_slice() == b"cap" &&
            checked[list_id.module_index].products[list_id.index].fields[3usize].name.as_slice() == b"a",
            let present(list_pt) = builder.types.field_pointer_of(checked[list_id.module_index].products[list_id.index].fields[0usize].field_type) {
            let elem_pt = list_pt.pointee
            let place = if base.root.is_present() { try builder.read_value(base, at, false) } else { base }
            let ptr_dt = try field_data_type(mut builder.types, checked[list_id.module_index].products[list_id.index].fields[0usize].field_type, at)
            builder.emit_value(Operation.LoadField(list_id, 0usize, place.slot), ptr_dt, at)
            let ptr_val = try builder.pop_value(at)
            builder.emit_value(Operation.LoadField(list_id, 1usize, place.slot), DataType.from_scalar(Scalar.Usize), at)
            let len_val = try builder.pop_value(at)
            let mut_elem_dt = builder.types.pointee_value_type(elem_pt)
            let elem_dt = if let present(for_f) = expressions.expression(id),
                let present(Binding.Local(for_slot)) = for_f.binding,
                let present(body_ty) = find_local_type_in_subtree(mut builder.types, parsed, expressions, parsed.children[(item.children.end - 1u32) as usize], for_slot),
                (mut_elem_dt.is_scalar(Scalar.U8) && !body_ty.is_scalar(Scalar.U8)) || builder.types.optional_payload_of(body_ty).is_present() {
                body_ty
            } else { mut_elem_dt }
            list_elem = present(elem_dt)
            list_elem_mut = range.kind.is(NodeKind.Unary) && (try operator(source, range)).is(Operator.Mut)
            if let present(r) = base.root, owns_value(checked, builder.types, elem_dt) {
                var in_local = false
                for lb in builder.locals.as_slice() {
                    if lb.value.root == present(r) { in_local = true; break }
                }
                if !in_local {
                    let mut_place = try builder.read_value(base, at, true)
                    builder.emit(Operation.Integer(Scalar.Usize, 0u128), Scalar.Usize, at)
                    let zero_len = try builder.pop_value(at)
                    builder.emit(Operation.Ext(ExtOp(17u8, 0u8, 1u8, Scalar.Unit, list_id.module_index, list_id.index, mut_place.slot, zero_len.slot, 1usize)), Scalar.Unit, at)
                    let _ = try builder.pop_value(at)
                }
            }
            builder.emit(Operation.Integer(Scalar.Usize, 0u128), Scalar.Usize, at)
            builder.values.push(len_val)
            present((ptr_val, none))
        } else if let present(map_id) = builder.types.product_or_place(base.value_type), !checked[map_id.module_index].products[map_id.index].fields.is_empty(),
            let FieldType.Store(mft0) = checked[map_id.module_index].products[map_id.index].fields[0usize].field_type,
            let present(tbl_id) = builder.types.product_of(DataType.Store(mft0)),
            checked[tbl_id.module_index].products[tbl_id.index].fields.len() >= 3usize,
            let present(mpt0) = builder.types.field_pointer_of(checked[tbl_id.module_index].products[tbl_id.index].fields[0usize].field_type),
            let Pointee.Product(bkt_id) = mpt0.pointee,
            let present(mpt1) = builder.types.field_pointer_of(checked[tbl_id.module_index].products[tbl_id.index].fields[1usize].field_type),
            let Pointee.Scalar(Scalar.U8) = mpt1.pointee {
            let place = if base.root.is_present() { try builder.read_value(base, at, false) } else { base }
            builder.emit_value(Operation.ProjectStorage(map_id, 0usize, place.slot), builder.types.place(Pointee.Product(tbl_id), PointerAccess.Read), at)
            let tbl_place = try builder.pop_value(at)
            let ptr_dt = try field_data_type(mut builder.types, checked[tbl_id.module_index].products[tbl_id.index].fields[0usize].field_type, at)
            let ctrl_dt = try field_data_type(mut builder.types, checked[tbl_id.module_index].products[tbl_id.index].fields[1usize].field_type, at)
            builder.emit_value(Operation.LoadField(tbl_id, 0usize, tbl_place.slot), ptr_dt, at)
            let ptr_val = try builder.pop_value(at)
            builder.emit_value(Operation.LoadField(tbl_id, 1usize, tbl_place.slot), ctrl_dt, at)
            let ctrl_val = try builder.pop_value(at)
            builder.emit_value(Operation.LoadField(tbl_id, 2usize, tbl_place.slot), DataType.from_scalar(Scalar.Usize), at)
            let cap_val = try builder.pop_value(at)
            map_iter = present((builder.types.product_data(bkt_id), ctrl_val))
            builder.emit(Operation.Integer(Scalar.Usize, 0u128), Scalar.Usize, at)
            builder.values.push(cap_val)
            present((ptr_val, none))
        } else if let present(set_id) = builder.types.product_or_place(base.value_type), !checked[set_id.module_index].products[set_id.index].fields.is_empty(),
            let FieldType.Store(sft0) = checked[set_id.module_index].products[set_id.index].fields[0usize].field_type,
            let present(inner_map_id) = builder.types.product_of(DataType.Store(sft0)),
            !checked[inner_map_id.module_index].products[inner_map_id.index].fields.is_empty(),
            let FieldType.Store(ift0) = checked[inner_map_id.module_index].products[inner_map_id.index].fields[0usize].field_type,
            let present(tbl_id) = builder.types.product_of(DataType.Store(ift0)),
            checked[tbl_id.module_index].products[tbl_id.index].fields.len() >= 3usize,
            let present(spt0) = builder.types.field_pointer_of(checked[tbl_id.module_index].products[tbl_id.index].fields[0usize].field_type),
            let Pointee.Product(bkt_id) = spt0.pointee,
            let present(spt1) = builder.types.field_pointer_of(checked[tbl_id.module_index].products[tbl_id.index].fields[1usize].field_type),
            let Pointee.Scalar(Scalar.U8) = spt1.pointee {
            let place = if base.root.is_present() { try builder.read_value(base, at, false) } else { base }
            builder.emit_value(Operation.ProjectStorage(set_id, 0usize, place.slot), builder.types.place(Pointee.Product(inner_map_id), PointerAccess.Read), at)
            let map_place = try builder.pop_value(at)
            builder.emit_value(Operation.ProjectStorage(inner_map_id, 0usize, map_place.slot), builder.types.place(Pointee.Product(tbl_id), PointerAccess.Read), at)
            let tbl_place = try builder.pop_value(at)
            let ptr_dt = try field_data_type(mut builder.types, checked[tbl_id.module_index].products[tbl_id.index].fields[0usize].field_type, at)
            let ctrl_dt = try field_data_type(mut builder.types, checked[tbl_id.module_index].products[tbl_id.index].fields[1usize].field_type, at)
            builder.emit_value(Operation.LoadField(tbl_id, 0usize, tbl_place.slot), ptr_dt, at)
            let ptr_val = try builder.pop_value(at)
            builder.emit_value(Operation.LoadField(tbl_id, 1usize, tbl_place.slot), ctrl_dt, at)
            let ctrl_val = try builder.pop_value(at)
            builder.emit_value(Operation.LoadField(tbl_id, 2usize, tbl_place.slot), DataType.from_scalar(Scalar.Usize), at)
            let cap_val = try builder.pop_value(at)
            set_iter = true
            map_iter = present((builder.types.product_data(bkt_id), ctrl_val))
            builder.emit(Operation.Integer(Scalar.Usize, 0u128), Scalar.Usize, at)
            builder.values.push(cap_val)
            present((ptr_val, none))
        } else if let present(iter_id) = builder.types.product_or_place(base.value_type), checked[iter_id.module_index].products[iter_id.index].name.as_slice() == b"Chars",
            checked[iter_id.module_index].products[iter_id.index].fields.len() == 3usize {
            let iprod = read checked[iter_id.module_index].products[iter_id.index]
            let is_place = builder.types.stored_type(base.value_type).is_present()
            let place = if base.root.is_present() { try builder.read_value(base, at, false) } else { base }
            let b_dt = try field_data_type(mut builder.types, iprod.fields[0usize].field_type, at)
            if is_place || base.root.is_present() {
                builder.emit_value(Operation.LoadField(iter_id, 0usize, place.slot), b_dt, at)
            } else {
                builder.emit_value(Operation.Project(iter_id, 0usize, place.slot), b_dt, at)
            }
            let bytes_val = try builder.pop_value(at)
            if is_place || base.root.is_present() {
                builder.emit_value(Operation.LoadField(iter_id, 1usize, place.slot), DataType.from_scalar(Scalar.Usize), at)
            } else {
                builder.emit_value(Operation.Project(iter_id, 1usize, place.slot), DataType.from_scalar(Scalar.Usize), at)
            }
            let front_val = try builder.pop_value(at)
            if is_place || base.root.is_present() {
                builder.emit_value(Operation.LoadField(iter_id, 2usize, place.slot), DataType.from_scalar(Scalar.Usize), at)
            } else {
                builder.emit_value(Operation.Project(iter_id, 2usize, place.slot), DataType.from_scalar(Scalar.Usize), at)
            }
            let back_val = try builder.pop_value(at)
            text_iter = true
            builder.values.push(front_val)
            builder.values.push(back_val)
            present((bytes_val, none))
        } else { throw LoweringError.Inconsistent(range.span) }
    } else { none }
    let inclusive = array.is_none() && (try operator(source, range)).is(Operator.InclusiveRange)
    let upper = try builder.pop_value(at)
    let lower = try builder.pop_value(at)
    let present(fact) = expressions.expression(id) else { throw LoweringError.Inconsistent(at) }
    let locals = builder.locals.len()
    let pending = builder.values.len()
    let exit = builder.continuation(none, at)
    let lower_copy = lower
    builder.values.push(lower)
    builder.values.push(upper)
    if let present((base, _)) = array { builder.values.push(base) }
    if let present((_, ctrl_val)) = map_iter { builder.values.push(ctrl_val) }
    if text_iter { builder.values.push(lower_copy) }
    let header = builder.continuation(none, at)
    let step_block = if text_iter { present(builder.continuation(none, at)) } else { none }
    let frame = LoopFrame(id.index, header, present(exit), locals, pending, false,
        2usize + (array.is_present() as usize) + (map_iter.is_present() as usize) + (text_iter as usize), step_block, builder.owned.len())
    let entry = builder.edge(header)
    builder.close(Terminator.Jump(take entry))
    builder.enter(header)
    let current = builder.values[pending]
    let end = builder.values[pending + 1usize]
    let comparison = if inclusive { Comparison.LessEqual } else { Comparison.Less }
    builder.emit(Operation.Compare(comparison, try current.scalar(at), current.slot, end.slot), Scalar.Bool, at)
    let condition = try builder.pop_value(at)
    let run_body = builder.continuation(none, at)
    let body_edge = builder.edge(run_body)
    let exit_edge = try builder.loop_edge(exit, frame, pending, none, at)
    builder.loops.push(frame)
    builder.close(Terminator.Branch(condition.slot, take body_edge, take exit_edge))
    if let present(sb) = step_block {
        builder.enter(sb)
        builder.values[pending] = builder.values[pending + 3usize]
        let back_h = builder.edge(header)
        builder.close(Terminator.Jump(take back_h))
    }
    builder.enter(run_body)
    var decoded_char: Value? = none
    if text_iter {
        let keep_values = pending + 4usize
        let utf8_done = builder.continuation(none, at, false, alloc.vec.from_array([DataType.from_scalar(Scalar.Char), DataType.from_scalar(Scalar.Usize)]))
        let index_v = builder.values[pending]
        let end_v = builder.values[pending + 1usize]
        let base_v = builder.values[pending + 2usize]
        builder.emit_value(Operation.SliceIndex(base_v.slot, index_v.slot, Scalar.Usize, DataType.from_scalar(Scalar.U8), false), DataType.from_scalar(Scalar.U8), at)
        let b0_u8 = try builder.pop_value(at)
        builder.emit(Operation.Cast(Scalar.U8, Scalar.U32, b0_u8.slot), Scalar.U32, at)
        let b0_u32 = try builder.pop_value(at)
        builder.emit(Operation.Arithmetic(Arithmetic.Subtract, Scalar.Usize, end_v.slot, index_v.slot), Scalar.Usize, at)
        let remaining = try builder.pop_value(at)
        let b0_slot = b0_u32.slot
        builder.values.push(b0_u32)
        builder.values.push(remaining)
        builder.emit(Operation.Integer(Scalar.U32, 0x80u128), Scalar.U32, at)
        let lim1 = try builder.pop_value(at)
        builder.emit(Operation.Compare(Comparison.Less, Scalar.U32, b0_slot, lim1.slot), Scalar.Bool, at)
        let is_1b = try builder.pop_value(at)
        let b1_blk = builder.continuation(none, at)
        let try2 = builder.continuation(none, at)
        let b1_e = builder.edge(b1_blk)
        let t2_e = builder.edge(try2)
        builder.close(Terminator.Branch(is_1b.slot, take b1_e, take t2_e))
        builder.enter(b1_blk)
        let b1_ch = builder.values[pending + 4usize]
        let b1_idx = builder.values[pending].slot
        try emit_utf8_char_done(mut builder, b1_ch, b1_idx, 1usize, keep_values, utf8_done, at)
        builder.enter(try2)
        let b0_2 = builder.values[pending + 4usize]
        builder.emit(Operation.Integer(Scalar.U32, 0xe0u128), Scalar.U32, at)
        let m2 = try builder.pop_value(at)
        builder.emit(Operation.Bitwise(Bitwise.And, Scalar.U32, b0_2.slot, m2.slot), Scalar.U32, at)
        let masked2 = try builder.pop_value(at)
        builder.emit(Operation.Integer(Scalar.U32, 0xc0u128), Scalar.U32, at)
        let p2 = try builder.pop_value(at)
        builder.emit(Operation.Compare(Comparison.Equal, Scalar.U32, masked2.slot, p2.slot), Scalar.Bool, at)
        let is_2b = try builder.pop_value(at)
        let b2_chk = builder.continuation(none, at)
        let try3 = builder.continuation(none, at)
        let b2c_e = builder.edge(b2_chk)
        let t3_e = builder.edge(try3)
        builder.close(Terminator.Branch(is_2b.slot, take b2c_e, take t3_e))
        builder.enter(b2_chk)
        builder.emit(Operation.Integer(Scalar.Usize, 2u128), Scalar.Usize, at)
        let need2 = try builder.pop_value(at)
        builder.emit(Operation.Compare(Comparison.GreaterEqual, Scalar.Usize, builder.values[pending + 5usize].slot, need2.slot), Scalar.Bool, at)
        let has2 = try builder.pop_value(at)
        let b2_ok = builder.continuation(none, at)
        let b2_bad = builder.continuation(none, at)
        let b2ok_e = builder.edge(b2_ok)
        let b2bad_e = builder.edge(b2_bad)
        builder.close(Terminator.Branch(has2.slot, take b2ok_e, take b2bad_e))
        builder.enter(b2_bad)
        builder.emit(Operation.Integer(Scalar.U32, 0xfffdu128), Scalar.U32, at)
        let rep2 = try builder.pop_value(at)
        let b2_bad_idx = builder.values[pending].slot
        try emit_utf8_char_done(mut builder, rep2, b2_bad_idx, 1usize, keep_values, utf8_done, at)
        builder.enter(b2_ok)
        let b2_lead = builder.values[pending + 4usize]
        let b2_idx = builder.values[pending]
        let b2_base = builder.values[pending + 2usize]
        builder.emit(Operation.Integer(Scalar.U32, 0x1fu128), Scalar.U32, at)
        let lm2 = try builder.pop_value(at)
        builder.emit(Operation.Bitwise(Bitwise.And, Scalar.U32, b2_lead.slot, lm2.slot), Scalar.U32, at)
        let l2_bits = try builder.pop_value(at)
        builder.emit(Operation.Integer(Scalar.U32, 6u128), Scalar.U32, at)
        let sh2 = try builder.pop_value(at)
        builder.emit(Operation.Shift(Shift.Left, Scalar.U32, Scalar.U32, l2_bits.slot, sh2.slot), Scalar.U32, at)
        let hi2 = try builder.pop_value(at)
        let c2_1 = try decode_utf8_cont_byte(mut builder, b2_base.slot, b2_idx.slot, 1usize, at)
        builder.emit(Operation.Bitwise(Bitwise.Or, Scalar.U32, hi2.slot, c2_1.slot), Scalar.U32, at)
        let cp2 = try builder.pop_value(at)
        try emit_utf8_char_done(mut builder, cp2, b2_idx.slot, 2usize, keep_values, utf8_done, at)
        builder.enter(try3)
        let b0_3 = builder.values[pending + 4usize]
        builder.emit(Operation.Integer(Scalar.U32, 0xf0u128), Scalar.U32, at)
        let m3 = try builder.pop_value(at)
        builder.emit(Operation.Bitwise(Bitwise.And, Scalar.U32, b0_3.slot, m3.slot), Scalar.U32, at)
        let masked3 = try builder.pop_value(at)
        builder.emit(Operation.Integer(Scalar.U32, 0xe0u128), Scalar.U32, at)
        let p3 = try builder.pop_value(at)
        builder.emit(Operation.Compare(Comparison.Equal, Scalar.U32, masked3.slot, p3.slot), Scalar.Bool, at)
        let is_3b = try builder.pop_value(at)
        let b3_chk = builder.continuation(none, at)
        let try4 = builder.continuation(none, at)
        let b3c_e = builder.edge(b3_chk)
        let t4_e = builder.edge(try4)
        builder.close(Terminator.Branch(is_3b.slot, take b3c_e, take t4_e))
        builder.enter(b3_chk)
        builder.emit(Operation.Integer(Scalar.Usize, 3u128), Scalar.Usize, at)
        let need3 = try builder.pop_value(at)
        builder.emit(Operation.Compare(Comparison.GreaterEqual, Scalar.Usize, builder.values[pending + 5usize].slot, need3.slot), Scalar.Bool, at)
        let has3 = try builder.pop_value(at)
        let b3_ok = builder.continuation(none, at)
        let b3_bad = builder.continuation(none, at)
        let b3ok_e = builder.edge(b3_ok)
        let b3bad_e = builder.edge(b3_bad)
        builder.close(Terminator.Branch(has3.slot, take b3ok_e, take b3bad_e))
        builder.enter(b3_bad)
        builder.emit(Operation.Integer(Scalar.U32, 0xfffdu128), Scalar.U32, at)
        let rep3 = try builder.pop_value(at)
        let b3_bad_idx = builder.values[pending].slot
        try emit_utf8_char_done(mut builder, rep3, b3_bad_idx, 1usize, keep_values, utf8_done, at)
        builder.enter(b3_ok)
        let b3_lead = builder.values[pending + 4usize]
        let b3_idx = builder.values[pending]
        let b3_base = builder.values[pending + 2usize]
        builder.emit(Operation.Integer(Scalar.U32, 0x0fu128), Scalar.U32, at)
        let lm3 = try builder.pop_value(at)
        builder.emit(Operation.Bitwise(Bitwise.And, Scalar.U32, b3_lead.slot, lm3.slot), Scalar.U32, at)
        let l3_bits = try builder.pop_value(at)
        builder.emit(Operation.Integer(Scalar.U32, 12u128), Scalar.U32, at)
        let sh3a = try builder.pop_value(at)
        builder.emit(Operation.Shift(Shift.Left, Scalar.U32, Scalar.U32, l3_bits.slot, sh3a.slot), Scalar.U32, at)
        let hi3 = try builder.pop_value(at)
        let c3_1 = try decode_utf8_cont_byte(mut builder, b3_base.slot, b3_idx.slot, 1usize, at)
        builder.emit(Operation.Integer(Scalar.U32, 6u128), Scalar.U32, at)
        let sh3b = try builder.pop_value(at)
        builder.emit(Operation.Shift(Shift.Left, Scalar.U32, Scalar.U32, c3_1.slot, sh3b.slot), Scalar.U32, at)
        let mid3 = try builder.pop_value(at)
        builder.emit(Operation.Bitwise(Bitwise.Or, Scalar.U32, hi3.slot, mid3.slot), Scalar.U32, at)
        let cp3_hi = try builder.pop_value(at)
        let c3_2 = try decode_utf8_cont_byte(mut builder, b3_base.slot, b3_idx.slot, 2usize, at)
        builder.emit(Operation.Bitwise(Bitwise.Or, Scalar.U32, cp3_hi.slot, c3_2.slot), Scalar.U32, at)
        let cp3 = try builder.pop_value(at)
        try emit_utf8_char_done(mut builder, cp3, b3_idx.slot, 3usize, keep_values, utf8_done, at)
        builder.enter(try4)
        let b0_4 = builder.values[pending + 4usize]
        builder.emit(Operation.Integer(Scalar.U32, 0xf8u128), Scalar.U32, at)
        let m4 = try builder.pop_value(at)
        builder.emit(Operation.Bitwise(Bitwise.And, Scalar.U32, b0_4.slot, m4.slot), Scalar.U32, at)
        let masked4 = try builder.pop_value(at)
        builder.emit(Operation.Integer(Scalar.U32, 0xf0u128), Scalar.U32, at)
        let p4 = try builder.pop_value(at)
        builder.emit(Operation.Compare(Comparison.Equal, Scalar.U32, masked4.slot, p4.slot), Scalar.Bool, at)
        let is_4b = try builder.pop_value(at)
        let b4_chk = builder.continuation(none, at)
        let b4_bad = builder.continuation(none, at)
        let b4c_e = builder.edge(b4_chk)
        let b4b_e = builder.edge(b4_bad)
        builder.close(Terminator.Branch(is_4b.slot, take b4c_e, take b4b_e))
        builder.enter(b4_bad)
        builder.emit(Operation.Integer(Scalar.U32, 0xfffdu128), Scalar.U32, at)
        let rep4a = try builder.pop_value(at)
        let b4_bad_idx = builder.values[pending].slot
        try emit_utf8_char_done(mut builder, rep4a, b4_bad_idx, 1usize, keep_values, utf8_done, at)
        builder.enter(b4_chk)
        builder.emit(Operation.Integer(Scalar.Usize, 4u128), Scalar.Usize, at)
        let need4 = try builder.pop_value(at)
        builder.emit(Operation.Compare(Comparison.GreaterEqual, Scalar.Usize, builder.values[pending + 5usize].slot, need4.slot), Scalar.Bool, at)
        let has4 = try builder.pop_value(at)
        let b4_ok = builder.continuation(none, at)
        let b4_bad2 = builder.continuation(none, at)
        let b4ok_e = builder.edge(b4_ok)
        let b4b2_e = builder.edge(b4_bad2)
        builder.close(Terminator.Branch(has4.slot, take b4ok_e, take b4b2_e))
        builder.enter(b4_bad2)
        builder.emit(Operation.Integer(Scalar.U32, 0xfffdu128), Scalar.U32, at)
        let rep4b = try builder.pop_value(at)
        let b4_bad2_idx = builder.values[pending].slot
        try emit_utf8_char_done(mut builder, rep4b, b4_bad2_idx, 1usize, keep_values, utf8_done, at)
        builder.enter(b4_ok)
        let b4_lead = builder.values[pending + 4usize]
        let b4_idx = builder.values[pending]
        let b4_base = builder.values[pending + 2usize]
        builder.emit(Operation.Integer(Scalar.U32, 0x07u128), Scalar.U32, at)
        let lm4 = try builder.pop_value(at)
        builder.emit(Operation.Bitwise(Bitwise.And, Scalar.U32, b4_lead.slot, lm4.slot), Scalar.U32, at)
        let l4_bits = try builder.pop_value(at)
        builder.emit(Operation.Integer(Scalar.U32, 18u128), Scalar.U32, at)
        let sh4a = try builder.pop_value(at)
        builder.emit(Operation.Shift(Shift.Left, Scalar.U32, Scalar.U32, l4_bits.slot, sh4a.slot), Scalar.U32, at)
        let hi4 = try builder.pop_value(at)
        let c4_1 = try decode_utf8_cont_byte(mut builder, b4_base.slot, b4_idx.slot, 1usize, at)
        builder.emit(Operation.Integer(Scalar.U32, 12u128), Scalar.U32, at)
        let sh4b = try builder.pop_value(at)
        builder.emit(Operation.Shift(Shift.Left, Scalar.U32, Scalar.U32, c4_1.slot, sh4b.slot), Scalar.U32, at)
        let mid4a = try builder.pop_value(at)
        builder.emit(Operation.Bitwise(Bitwise.Or, Scalar.U32, hi4.slot, mid4a.slot), Scalar.U32, at)
        let cp4_a = try builder.pop_value(at)
        let c4_2 = try decode_utf8_cont_byte(mut builder, b4_base.slot, b4_idx.slot, 2usize, at)
        builder.emit(Operation.Integer(Scalar.U32, 6u128), Scalar.U32, at)
        let sh4c = try builder.pop_value(at)
        builder.emit(Operation.Shift(Shift.Left, Scalar.U32, Scalar.U32, c4_2.slot, sh4c.slot), Scalar.U32, at)
        let mid4b = try builder.pop_value(at)
        builder.emit(Operation.Bitwise(Bitwise.Or, Scalar.U32, cp4_a.slot, mid4b.slot), Scalar.U32, at)
        let cp4_b = try builder.pop_value(at)
        let c4_3 = try decode_utf8_cont_byte(mut builder, b4_base.slot, b4_idx.slot, 3usize, at)
        builder.emit(Operation.Bitwise(Bitwise.Or, Scalar.U32, cp4_b.slot, c4_3.slot), Scalar.U32, at)
        let cp4 = try builder.pop_value(at)
        try emit_utf8_char_done(mut builder, cp4, b4_idx.slot, 4usize, keep_values, utf8_done, at)
        builder.enter(utf8_done, 2usize)
        let next_idx = try builder.pop_value(at)
        let ch_val = try builder.pop_value(at)
        builder.values[pending + 3usize] = next_idx
        decoded_char = present(ch_val)
    }
    if let present((bkt_ty, _)) = map_iter, let present(bkt_id) = builder.types.product_of(bkt_ty) {
        let index = builder.values[pending]
        let ctrl_ptr = builder.values[pending + 3usize]
        builder.emit_value(Operation.Ext(ExtOp.make(4u8, DataType.from_scalar(Scalar.U8), ctrl_ptr.slot, index.slot)), ctrl_ptr.value_type, at)
        let cp = try builder.pop_value(at)
        builder.emit(Operation.Ext(ExtOp.make(5u8, DataType.from_scalar(Scalar.U8), cp.slot)), Scalar.U8, at)
        let cv = try builder.pop_value(at)
        builder.emit(Operation.Integer(Scalar.U8, 128u128), Scalar.U8, at)
        let limit = try builder.pop_value(at)
        builder.emit(Operation.Compare(Comparison.Less, Scalar.U8, cv.slot, limit.slot), Scalar.Bool, at)
        let occ = try builder.pop_value(at)
        let hit = builder.continuation(none, at)
        let skip = builder.continuation(none, at)
        let ye = builder.edge(hit)
        let ne = builder.edge(skip)
        builder.close(Terminator.Branch(occ.slot, take ye, take ne))
        builder.enter(skip)
        try builder.continue_loop(builder.loops.len() - 1usize, at)
        builder.enter(hit)
        if let present(Binding.Local(slot)) = fact.binding {
            let ptr_val = builder.values[pending + 2usize]
            let cur_idx = builder.values[pending]
            builder.emit_value(Operation.Ext(ExtOp.make(4u8, builder.types.product_data(bkt_id), ptr_val.slot, cur_idx.slot)), ptr_val.value_type, at)
            let elem_ptr = try builder.pop_value(at)
            builder.emit_value(Operation.Ext(ExtOp.make(3u8, builder.types.place(Pointee.Product(bkt_id), PointerAccess.Read), elem_ptr.slot)), builder.types.place(Pointee.Product(bkt_id), PointerAccess.Read), at)
            let bkt_val = try builder.pop_value(at)
            let bound_val = if set_iter {
                let key_ft = checked[bkt_id.module_index].products[bkt_id.index].fields[0usize].field_type
                let key_dt = try field_data_type(mut builder.types, key_ft, at)
                if owns_value(checked, builder.types, key_dt), let present(kp) = builder.types.as_read_place(key_dt) {
                    builder.emit_value(Operation.ProjectStorage(bkt_id, 0usize, bkt_val.slot), kp, at)
                    try builder.pop_value(at)
                } else {
                    builder.emit_value(Operation.LoadField(bkt_id, 0usize, bkt_val.slot), key_dt, at)
                    try builder.pop_value(at)
                }
            } else { bkt_val }
            try builder.bind(expressions, slot, bound_val, at)
        }
    } else if let present(Binding.Local(slot)) = fact.binding {
        let index = builder.values[pending]
        var value = if let present(ch) = decoded_char {
            ch
        } else if let present((_, present(array))) = array {
            let base = builder.values[pending + 2usize]
            let place = if builder.types.is_read_place(base.value_type) { builder.types.place(Pointee.Scalar(array.element), PointerAccess.Read) }
                else { builder.types.place(Pointee.Scalar(array.element), PointerAccess.Mut) }
            builder.emit_value(Operation.IndexArray(array, base.slot, index.slot, Scalar.Usize), place, at)
            let address = try builder.pop_value(at)
            try builder.load(address, at)
        } else if let present(elem) = slice_elem {
            let base = builder.values[pending + 2usize]
            try lower_read_slice_element(mut builder, checked, base, index, elem, at)
            try builder.pop_value(at)
        } else if let present(elem) = list_elem {
            let ptr_val = builder.values[pending + 2usize]
            builder.emit_value(Operation.Ext(ExtOp.make(4u8, elem, ptr_val.slot, index.slot)), ptr_val.value_type, at)
            let elem_ptr = try builder.pop_value(at)
            if list_elem_mut {
                if let present(sc) = elem.scalar() {
                    let sp = builder.types.place(Pointee.Scalar(sc), PointerAccess.Mut)
                    builder.emit_value(Operation.Ext(ExtOp.make(3u8, sp, elem_ptr.slot)), sp, at)
                    try builder.pop_value(at)
                } else if let present(p) = builder.types.product_of(elem) {
                    let pp = builder.types.place(Pointee.Product(p), PointerAccess.Mut)
                    builder.emit_value(Operation.Ext(ExtOp.make(3u8, pp, elem_ptr.slot)), pp, at)
                    try builder.pop_value(at)
                } else { elem_ptr }
            } else {
                builder.emit_value(Operation.Ext(ExtOp.make(5u8, elem, elem_ptr.slot)), elem, at)
                if owns_value(checked, builder.types, elem) { try builder.protect(elem, at) }
                try builder.pop_value(at)
            }
        } else { index }
        if expressions.local_is_addressed(slot) && value.root.is_none() && builder.types.stored_type(value.value_type).is_none() && builder.types.as_place(value.value_type).is_present() {
            try builder.address(value, at)
            value = try builder.pop_value(at)
        }
        try builder.bind(expressions, slot, value, at)
    } else if let present(Binding.TuplePattern) = fact.binding {
        let offset = if frontend.loop_label(parsed, item).is_present() { 1usize } else { 0usize }
        let pat_id = child(parsed, item, offset)
        let index = builder.values[pending]
        let value = if let present(elem) = slice_elem {
            let base = builder.values[pending + 2usize]
            if let present(p) = builder.types.product_of(elem), owns_value(checked, builder.types, elem) {
                builder.emit_value(Operation.Ext(ExtOp(21u8, 0u8, 1u8, Scalar.Unit, p.module_index, p.index, base.slot, index.slot, 0usize)), builder.types.place(Pointee.Product(p), PointerAccess.Read), at)
                try builder.pop_value(at)
            } else {
                builder.emit_value(Operation.SliceIndex(base.slot, index.slot, Scalar.Usize, elem, false), elem, at)
                try builder.pop_value(at)
            }
        } else if let present(elem) = list_elem {
            let ptr_val = builder.values[pending + 2usize]
            builder.emit_value(Operation.Ext(ExtOp.make(4u8, elem, ptr_val.slot, index.slot)), ptr_val.value_type, at)
            let elem_ptr = try builder.pop_value(at)
            builder.emit_value(Operation.Ext(ExtOp.make(5u8, elem, elem_ptr.slot)), elem, at)
            if owns_value(checked, builder.types, elem) { try builder.protect(elem, at) }
            try builder.pop_value(at)
        } else { index }
        try lower_tuple_pattern(mut builder, source, parsed, expressions, checked, pat_id, value)
    } else if let present(Binding.TuplePattern) = fact.binding, let present(elem) = slice_elem {
        let index = builder.values[pending]
        let base = builder.values[pending + 2usize]
        try lower_read_slice_element(mut builder, checked, base, index, elem, at)
        let value = try builder.pop_value(at)
        let pat_offset = if frontend.loop_label(parsed, item).is_present() { 1usize } else { 0usize }
        try lower_tuple_pattern(mut builder, source, parsed, expressions, checked, child(parsed, item, pat_offset), value)
    }
    let base_temp_root: usize? = if let present(b) = base_opt, let present(r) = b.root {
        var in_local = false
        for lb in builder.locals.as_slice() {
            if lb.value.root == present(r) { in_local = true; break }
        }
        if !in_local { present(r) } else { none }
    } else { none }
    if let present(br) = base_temp_root {
        builder.work.push(Work.DropRoot(br, at))
    }
    builder.work.push(Work.LoopEnd(at))
    if !text_iter { builder.work.push(Work.ForStep(at, inclusive)) }
    builder.work.push(Work.ContinueLoop(at))
    builder.work.push(Work.Discard(at))
    builder.work.push(Work.LeaveScope(locals, at))
    builder.work.push(Work.Evaluate(parsed.children[(item.children.end - 1u32) as usize]))
}

internal fn lower_for_windows<region r>(mut builder: Builder<region r>, read parsed: Parsed, read expressions: BodyFacts,
    id: NodeId): Unit throws LoweringError {
    let item = parsed.nodes[id.index as usize]
    let at = item.span
    let width = try builder.pop_value(at)
    let slice = try builder.pop_value(at)
    let present(fact) = expressions.expression(id) else { throw LoweringError.Inconsistent(at) }
    let locals = builder.locals.len()
    let pending = builder.values.len()
    let exit = builder.continuation(none, at)
    builder.emit(Operation.Integer(Scalar.Usize, 0u128), Scalar.Usize, at)
    builder.emit(Operation.SliceLength(slice.slot), Scalar.Usize, at)
    builder.values.push(slice)
    builder.values.push(width)
    let initial = builder.values[pending]
    let size = builder.values[pending + 3usize]
    builder.emit(Operation.Compare(Comparison.NotEqual, Scalar.Usize, size.slot, initial.slot), Scalar.Bool, at)
    let nonzero = try builder.pop_value(at)
    let header = builder.continuation(none, at)
    let invalid = builder.continuation(none, at)
    builder.branch(nonzero.slot, header, invalid)
    builder.enter(invalid)
    let text_ty = builder.types.text_data(SliceBacking.Static)
    builder.emit_value(Operation.StaticView(b"window size must be nonzero".to_vec(), true), text_ty, at)
    let message = try builder.pop_value(at)
    builder.close(Terminator.Panic(message.slot))
    builder.enter(header)
    let frame = LoopFrame(id.index, header, present(exit), locals, pending, false, 4usize, none, builder.owned.len())
    let index = builder.values[pending]
    let length = builder.values[pending + 1usize]
    let size = builder.values[pending + 3usize]
    builder.emit(Operation.Arithmetic(Arithmetic.Subtract, Scalar.Usize, length.slot, index.slot), Scalar.Usize, at)
    let remaining = try builder.pop_value(at)
    builder.emit(Operation.Compare(Comparison.LessEqual, Scalar.Usize, size.slot, remaining.slot), Scalar.Bool, at)
    let in_bounds = try builder.pop_value(at)
    let body = builder.continuation(none, at)
    let yes = builder.edge(body)
    let no = try builder.loop_edge(exit, frame, pending, none, at)
    builder.loops.push(frame)
    builder.close(Terminator.Branch(in_bounds.slot, take yes, take no))
    builder.enter(body)
    if let present(Binding.Local(slot)) = fact.binding {
        let index = builder.values[pending]
        let slice = builder.values[pending + 2usize]
        let width = builder.values[pending + 3usize]
        builder.emit(Operation.Arithmetic(Arithmetic.Add, Scalar.Usize, index.slot, width.slot), Scalar.Usize, at)
        let end = try builder.pop_value(at)
        builder.emit_value(Operation.SliceRange(slice.slot, index.slot, present(end.slot), false, DataType.from_scalar(Scalar.U8)),
            slice.value_type, at)
        let window = try builder.pop_value(at)
        try builder.bind(expressions, slot, window, at)
    }
    builder.work.push(Work.LoopEnd(at))
    builder.work.push(Work.ForStep(at, false))
    builder.work.push(Work.ContinueLoop(at))
    builder.work.push(Work.Discard(at))
    builder.work.push(Work.LeaveScope(locals, at))
    builder.work.push(Work.Evaluate(parsed.children[(item.children.end - 1u32) as usize]))
}

internal fn lower_for_array<region r>(mut builder: Builder<region r>, read source: SourceFile, read parsed: Parsed, read expressions: BodyFacts, read checked: List<CheckedModule>, id: NodeId, range_id: NodeId): Unit throws LoweringError {
    let item = parsed.nodes[id.index as usize]
    let range = parsed.nodes[range_id.index as usize]
    let at = item.span
    let offset = if frontend.loop_label(parsed, item).is_present() { 1usize } else { 0usize }
    let pat_id = child(parsed, item, offset)
    let pat_node = parsed.nodes[pat_id.index as usize]
    let body_id = parsed.children[(item.children.end - 1u32) as usize]
    let count = (range.children.end - range.children.begin) as usize
    if count == 0usize {
        builder.emit(Operation.Unit, Scalar.Unit, at)
        return
    }
    let first_elem = child(parsed, range, 0usize)
    let unboxed_tuple = pat_node.kind.is(NodeKind.PatternTuple) &&
        parsed.nodes[first_elem.index as usize].kind.is(NodeKind.Tuple) &&
        expressions.expression(first_elem).is_none()
    let arity = if unboxed_tuple { (pat_node.children.end - pat_node.children.begin) as usize } else { 1usize }
    let total_vals = count * arity
    var elems = with_capacity<Value>(total_vals)
    for _ in 0usize..total_vals { elems.push(try builder.pop_value(at)) }
    elems.reverse()
    var carriers = List<usize>()
    for index in 0usize..elems.len() {
        let value = elems[index]
        if value.root.is_none() { continue }
        let present(payload) = builder.types.copy_payload(value.value_type) else { throw LoweringError.Unsupported(at, UnsupportedReason.ArrayElementPayload) }
        let raw = try builder.take_value(value, at)
        let optional = builder.types.optional_data(payload)
        builder.emit_value(Operation.ConstructOptional(payload, present(raw.slot)), optional, at)
        try builder.protect(optional, at)
        let carrier = try builder.pop_value(at)
        let present(discard) = carrier.root else { throw LoweringError.Inconsistent(at) }
        carriers.push(discard)
        elems[index] = carrier
    }
    let present(fact) = expressions.expression(id) else { throw LoweringError.Inconsistent(at) }
    builder.emit(Operation.Integer(Scalar.Usize, 0u128), Scalar.Usize, at)
    let lower = try builder.pop_value(at)
    builder.emit(Operation.Integer(Scalar.Usize, count as u128), Scalar.Usize, at)
    let upper = try builder.pop_value(at)
    let locals = builder.locals.len()
    let pending = builder.values.len()
    let exit = builder.continuation(none, at)
    builder.values.push(lower)
    builder.values.push(upper)
    for ev in elems.as_slice() { builder.values.push(ev) }
    let header = builder.continuation(none, at)
    let frame = LoopFrame(id.index, header, present(exit), locals, pending, false, 2usize + total_vals, none, builder.owned.len())
    let entry_e = builder.edge(header)
    builder.close(Terminator.Jump(take entry_e))
    builder.enter(header)
    let current = builder.values[pending]
    let end_v = builder.values[pending + 1usize]
    builder.emit(Operation.Compare(Comparison.Less, Scalar.Usize, current.slot, end_v.slot), Scalar.Bool, at)
    let cond = try builder.pop_value(at)
    let dispatch = builder.continuation(none, at)
    let disp_edge = builder.edge(dispatch)
    let exit_edge = try builder.loop_edge(exit, frame, pending, none, at)
    builder.loops.push(frame)
    builder.close(Terminator.Branch(cond.slot, take disp_edge, take exit_edge))
    builder.enter(dispatch)
    var elem_types = with_capacity<DataType>(arity)
    var selected = with_capacity<Value?>(arity)
    for ci in 0usize..arity {
        let element = builder.values[pending + 2usize + ci]
        if element.root.is_present(), let present(payload) = builder.types.optional_payload_of(element.value_type) {
            selected.push(present(builder.new_root(builder.types.copy_value_type(payload))))
        } else {
            elem_types.push(element.value_type)
            selected.push(none)
        }
    }
    let leading = elem_types.len()
    let run_body = builder.continuation(none, at, false, take elem_types)
    for ei in 0usize..count {
        if ei + 1usize == count {
            try continue_array_iteration(mut builder, selected, pending + 2usize + ei * arity, run_body, at)
        } else {
            let cur_i = builder.values[pending]
            builder.emit(Operation.Integer(Scalar.Usize, ei as u128), Scalar.Usize, at)
            let lit_i = try builder.pop_value(at)
            builder.emit(Operation.Compare(Comparison.Equal, Scalar.Usize, cur_i.slot, lit_i.slot), Scalar.Bool, at)
            let eq_i = try builder.pop_value(at)
            let hit = builder.continuation(none, at)
            let next = builder.continuation(none, at)
            let ye = builder.edge(hit)
            let ne = builder.edge(next)
            builder.close(Terminator.Branch(eq_i.slot, take ye, take ne))
            builder.enter(hit)
            try continue_array_iteration(mut builder, selected, pending + 2usize + ei * arity, run_body, at)
            builder.enter(next)
        }
    }
    builder.enter(run_body, leading)
    var chosen = with_capacity<Value>(arity)
    for index in 0usize..arity {
        chosen.push(if let present(value) = selected[arity - index - 1usize] { value } else { try builder.pop_value(at) })
    }
    chosen.reverse()
    if unboxed_tuple {
        for ci in 0usize..arity {
            let cid = child(parsed, pat_node, ci)
            let cnode = parsed.nodes[cid.index as usize]
            if cnode.kind.is(NodeKind.PatternWildcard) {
                builder.drop_value(chosen[ci], at)
                continue
            }
            let slot_opt = if let present(cf) = expressions.expression(cid), let present(Binding.Local(s)) = cf.binding {
                present(s)
            } else if cnode.kind.is(NodeKind.Name) {
                let sp = read source.bytes.as_slice()[cnode.span.begin as usize..cnode.span.end as usize]
                find_local_slot_in_subtree(source, parsed, expressions, builder, body_id, sp)
            } else { none }
            if let present(slot) = slot_opt {
                var v = chosen[ci]
                if expressions.local_is_addressed(slot) && v.root.is_none() && builder.types.stored_type(v.value_type).is_none() && builder.types.as_place(v.value_type).is_present() {
                    try builder.address(v, cnode.span)
                    v = try builder.pop_value(cnode.span)
                }
                try builder.bind(expressions, slot, v, cnode.span)
            }
        }
    } else if let present(Binding.Local(slot)) = fact.binding {
        var v = chosen[0usize]
        if expressions.local_is_addressed(slot) && v.root.is_none() && builder.types.stored_type(v.value_type).is_none() && builder.types.as_place(v.value_type).is_present() {
            try builder.address(v, at)
            v = try builder.pop_value(at)
        }
        try builder.bind(expressions, slot, v, at)
    } else if let present(Binding.TuplePattern) = fact.binding {
        try lower_tuple_pattern(mut builder, source, parsed, expressions, checked, pat_id, chosen[0usize])
    } else {
        builder.drop_value(chosen[0usize], at)
    }
    for root in carriers.as_slice() { builder.work.push(Work.DropRoot(root, at)) }
    builder.work.push(Work.LoopEnd(at))
    builder.work.push(Work.ForStep(at, false))
    builder.work.push(Work.ContinueLoop(at))
    builder.work.push(Work.Discard(at))
    builder.work.push(Work.LeaveScope(locals, at))
    builder.work.push(Work.Evaluate(body_id))
}

fn continue_array_iteration<region r>(mut builder: Builder<region r>, read selected: List<Value?>,
    first: usize, body: usize, span: Span): Unit throws LoweringError {
    for index in 0usize..selected.len() {
        let present(output) = selected[index] else { continue }
        let carrier = builder.values[first + index]
        let present(payload) = builder.types.optional_payload_of(carrier.value_type) else { throw LoweringError.Inconsistent(span) }
        let present(source) = carrier.root else { throw LoweringError.Inconsistent(span) }
        let present(destination) = output.root else { throw LoweringError.Inconsistent(span) }
        let next = builder.continuation(none, span)
        let missing = builder.add_block(List<DataType>(), span)
        builder.blocks[missing].terminator = present(Terminator.Abort)
        let valid = builder.edge(next)
        builder.close(Terminator.SwitchOwnedOptional(payload, source, destination, take valid, Edge(missing, List<usize>())))
        builder.enter(next)
        builder.emit_value(Operation.ConstructOptional(payload, none), carrier.value_type, span)
        let empty = try builder.pop_value(span)
        builder.blocks[builder.current].instructions.push(Instruction(Operation.InitOwned(source, empty.slot), span))
    }
    var leading = with_capacity<usize>(selected.len())
    for index in 0usize..selected.len() {
        if selected[index].is_none() { leading.push(builder.values[first + index].slot) }
    }
    let inherited = builder.edge(body)
    for operand in inherited.arguments.as_slice() { leading.push(operand) }
    builder.close(Terminator.Jump(Edge(body, take leading)))
}
