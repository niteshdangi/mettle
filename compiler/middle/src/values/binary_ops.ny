import alloc.vec.{ List }
import nylon_foundation.{ Span }
import nylon_frontend.{ Binding, BodyFacts, CheckedModule, SourceFile }
import nylon_ir.{ Arithmetic, Bitwise, Comparison, ExtOp, FunctionId, Operation, Terminator }
import nylon_syntax.{ NodeId, Parsed }
import nylon_types.{ DataType, FieldType, Pointee, PointerAccess, ProductId, Scalar, SliceBacking, SliceElement }
import super.super.{ Builder, LoweringError, UnsupportedReason, Value, binary, lower_bytes_eq, operator, owns_value, value_type }
import super.super.intrinsics.comparisons.{ lower_mixed_sequence_eq, lower_structural_order }
import super.super.patterns.{ field_data_type }
import super.equality.{ comparison_bytes, finish_byte_comparison, lower_value_eq }

// A read place parameter (an enumeration's, or a product's PartialOrd method) borrows the operand;
// a value parameter takes it loaded.
pub parent fn comparison_operand<region r>(mut builder: Builder<region r>, operand: Value, parameter: DataType, at: Span): Value throws LoweringError {
    if builder.types.read_enumeration_place(parameter).is_none() && builder.types.place_of(parameter).is_none() {
        return try builder.load(operand, at)
    }
    let value = try builder.read_value(operand, at)
    if builder.types.place_of(value.value_type).is_present() { return value }
    try builder.address(value, at)
    try builder.pop_value(at)
}

// An operator method borrows an operand through a read place parameter; a value parameter took it.
pub parent fn operator_borrows<region r>(read builder: Builder<region r>, parameter: DataType): bool {
    builder.types.read_enumeration_place(parameter).is_present() || builder.types.place_of(parameter).is_present()
}

// Drops an operator's temporary operand that no local binds.
pub parent fn drop_unbound_operand<region r>(mut builder: Builder<region r>, operand: Value, at: Span): Unit {
    if operand.root.is_none() { return }
    for binding in builder.locals.as_slice() {
        if binding.value.root == operand.root { return }
    }
    builder.drop_value(operand, at)
}

internal fn lower_binary<region r>(mut builder: Builder<region r>, read source: SourceFile, read parsed: Parsed, read expressions: BodyFacts, read checked: List<CheckedModule>, id: NodeId): Unit throws LoweringError {
    let item = parsed.nodes[id.index as usize]
    let at = item.span
    let right = try builder.pop_value(at)
    let left = try builder.pop_value(at)
    let present(fact) = expressions.expression(id) else { throw LoweringError.Inconsistent(at) }
    let op = try operator(source, item)
    if let present(Binding.EnumComparison(target)) = fact.binding {
        let parameters = read checked[target.module_index].functions[target.index].parameters
        let ret = checked[target.module_index].functions[target.index].result
        let l = try comparison_operand(mut builder, left, parameters[0usize], at)
        let r = try comparison_operand(mut builder, right, parameters[1usize], at)
        if ret.is_scalar(Scalar.Bool) {
            builder.emit(Operation.Call(FunctionId(target.module_index, target.index), alloc.vec.from_array([l.slot, r.slot])), Scalar.Bool, at)
            try finish_byte_comparison(mut builder, left, right, at)
            return
        }
        if op != b"==" && op != b"!=" && op != b"<" && op != b"<=" && op != b">" && op != b">=" {
            // An arithmetic or bitwise operator on a product calls its overload; the result is the method's Output.
            builder.emit_value(Operation.Call(FunctionId(target.module_index, target.index), alloc.vec.from_array([l.slot, r.slot])), ret, at)
            if owns_value(checked, builder.types, ret) { try builder.protect(ret, at) }
            let result = try builder.pop_value(at)
            if operator_borrows(builder, parameters[1usize]) { drop_unbound_operand(mut builder, right, at) }
            if operator_borrows(builder, parameters[0usize]) { drop_unbound_operand(mut builder, left, at) }
            builder.values.push(result)
            return
        }
        let present(payload) = builder.types.optional_payload_of(ret) else { throw LoweringError.Inconsistent(at) }
        builder.emit_value(Operation.Call(FunctionId(target.module_index, target.index), alloc.vec.from_array([l.slot, r.slot])), ret, at)
        let opt = try builder.pop_value(at)
        let ord_dt = builder.types.copy_value_type(payload)
        let tag_sc = if let present(e) = builder.types.enumeration_of(ord_dt) {
            checked[e.module_index].enumerations[e.index].representation.tag().or(Scalar.I8)
        } else { Scalar.I8 }
        let joined = builder.continuation(present(DataType.from_scalar(Scalar.Bool)), at)
        let matched = builder.continuation(present(ord_dt), at)
        let missed = builder.continuation(none, at)
        let taken = builder.edge(matched)
        let skipped = builder.edge(missed)
        builder.close(Terminator.SwitchOptional(payload, opt.slot, take taken, take skipped))
        builder.enter(matched)
        let ord = try builder.pop_value(at)
        builder.emit(Operation.Cast(tag_sc, tag_sc, ord.slot), tag_sc, at)
        let ord_tag = try builder.pop_value(at)
        builder.emit(Operation.Integer(tag_sc, 0u128), tag_sc, at)
        let zero = try builder.pop_value(at)
        let cmp = if op == b"<" { Comparison.Less } else if op == b"<=" { Comparison.LessEqual }
            else if op == b">" { Comparison.Greater } else { Comparison.GreaterEqual }
        builder.emit(Operation.Compare(cmp, tag_sc, ord_tag.slot, zero.slot), Scalar.Bool, at)
        let yes_edge = builder.edge(joined)
        builder.close(Terminator.Jump(take yes_edge))
        builder.enter(missed)
        builder.emit(Operation.Boolean(false), Scalar.Bool, at)
        let no_edge = builder.edge(joined)
        builder.close(Terminator.Jump(take no_edge))
        builder.enter(joined)
        try finish_byte_comparison(mut builder, left, right, at)
        return
    }
    // An overloaded operator above may yield a product, which has no scalar fact; every other binary does.
    let present(scalar) = fact.scalar else { throw LoweringError.Inconsistent(at) }
    if (op == b"==" || op == b"!=") &&
        (builder.types.is_byte_view_data(left.value_type) || builder.types.is_text_data(left.value_type) || builder.types.is_byte_view_data(right.value_type) || builder.types.is_text_data(right.value_type)) {
        let present(lhs) = try comparison_bytes(mut builder, checked, left, at) else { throw LoweringError.Unsupported(at, UnsupportedReason.ComparisonOperand) }
        let present(rhs) = try comparison_bytes(mut builder, checked, right, at) else { throw LoweringError.Unsupported(at, UnsupportedReason.ComparisonOperand) }
        try lower_bytes_eq(mut builder, lhs, rhs, op == b"==", at)
        try finish_byte_comparison(mut builder, left, right, at)
        return
    }
    if (op == b"<" || op == b"<=" || op == b">" || op == b">=") && (builder.types.is_byte_view_data(left.value_type) || builder.types.is_text_data(left.value_type)) {
        let lhs = if builder.types.is_text_data(left.value_type) {
            let anon_bytes = builder.types.tracked_slice(SliceElement.Byte, SliceBacking.Anonymous)
            builder.emit_value(Operation.TextBytes(left.slot), anon_bytes, at)
            try builder.pop_value(at)
        } else { left }
        let rhs = if builder.types.is_text_data(right.value_type) {
            let anon_bytes = builder.types.tracked_slice(SliceElement.Byte, SliceBacking.Anonymous)
            builder.emit_value(Operation.TextBytes(right.slot), anon_bytes, at)
            try builder.pop_value(at)
        } else { right }
        let cmp_op = if op == b"<" { Comparison.Less } else if op == b"<=" { Comparison.LessEqual } else if op == b">" { Comparison.Greater } else { Comparison.GreaterEqual }
        let strict_cmp = if op == b"<" || op == b"<=" { Comparison.Less } else { Comparison.Greater }
        builder.emit(Operation.SliceLength(lhs.slot), Scalar.Usize, at)
        let llen = try builder.pop_value(at)
        builder.emit(Operation.SliceLength(rhs.slot), Scalar.Usize, at)
        let rlen = try builder.pop_value(at)
        builder.emit(Operation.Integer(Scalar.Usize, 0u128), Scalar.Usize, at)
        let zero = try builder.pop_value(at)
        let base_vals = builder.values.len()
        let done = builder.continuation(present(DataType.from_scalar(Scalar.Bool)), at)
        builder.values.push(zero)
        builder.values.push(llen)
        builder.values.push(rlen)
        builder.values.push(lhs)
        builder.values.push(rhs)
        let header = builder.continuation(none, at)
        let enter_e = builder.edge(header)
        builder.close(Terminator.Jump(take enter_e))
        builder.enter(header)
        let cur_i = builder.values[base_vals]
        let cur_ll = builder.values[base_vals + 1usize]
        let cur_rl = builder.values[base_vals + 2usize]
        builder.emit(Operation.Compare(Comparison.Less, Scalar.Usize, cur_i.slot, cur_ll.slot), Scalar.Bool, at)
        let l_ok = try builder.pop_value(at)
        builder.emit(Operation.Compare(Comparison.Less, Scalar.Usize, cur_i.slot, cur_rl.slot), Scalar.Bool, at)
        let r_ok = try builder.pop_value(at)
        builder.emit(Operation.Bitwise(Bitwise.And, Scalar.Bool, l_ok.slot, r_ok.slot), Scalar.Bool, at)
        let both_ok = try builder.pop_value(at)
        let step_blk = builder.continuation(none, at)
        let go_step = builder.edge(step_blk)
        let end_blk = builder.continuation(none, at)
        let go_end = builder.edge(end_blk)
        builder.close(Terminator.Branch(both_ok.slot, take go_step, take go_end))
        builder.enter(step_blk)
        let s_i = builder.values[base_vals]
        let s_ll = builder.values[base_vals + 1usize]
        let s_rl = builder.values[base_vals + 2usize]
        let s_lhs = builder.values[base_vals + 3usize]
        let s_rhs = builder.values[base_vals + 4usize]
        builder.emit_value(Operation.SliceIndex(s_lhs.slot, s_i.slot, Scalar.Usize, DataType.from_scalar(Scalar.U8), false), DataType.from_scalar(Scalar.U8), at)
        let lb = try builder.pop_value(at)
        builder.emit_value(Operation.SliceIndex(s_rhs.slot, s_i.slot, Scalar.Usize, DataType.from_scalar(Scalar.U8), false), DataType.from_scalar(Scalar.U8), at)
        let rb = try builder.pop_value(at)
        builder.emit(Operation.Compare(Comparison.Equal, Scalar.U8, lb.slot, rb.slot), Scalar.Bool, at)
        let b_eq = try builder.pop_value(at)
        builder.emit(Operation.Compare(strict_cmp, Scalar.U8, lb.slot, rb.slot), Scalar.Bool, at)
        let b_res = try builder.pop_value(at)
        builder.emit(Operation.Integer(Scalar.Usize, 1u128), Scalar.Usize, at)
        let one = try builder.pop_value(at)
        builder.emit(Operation.Arithmetic(Arithmetic.Add, Scalar.Usize, s_i.slot, one.slot), Scalar.Usize, at)
        let next_i = try builder.pop_value(at)
        builder.values.truncate(base_vals)
        builder.values.push(next_i)
        builder.values.push(s_ll)
        builder.values.push(s_rl)
        builder.values.push(s_lhs)
        builder.values.push(s_rhs)
        let go_next = builder.edge(header)
        builder.values.truncate(base_vals)
        builder.values.push(b_res)
        let go_diff = builder.edge(done)
        builder.close(Terminator.Branch(b_eq.slot, take go_next, take go_diff))
        builder.enter(end_blk)
        let e_ll = builder.values[base_vals + 1usize]
        let e_rl = builder.values[base_vals + 2usize]
        builder.values.truncate(base_vals)
        builder.emit(Operation.Compare(cmp_op, Scalar.Usize, e_ll.slot, e_rl.slot), Scalar.Bool, at)
        let go_done = builder.edge(done)
        builder.close(Terminator.Jump(take go_done))
        builder.enter(done)
        return
    }
    if (op == b"==" || op == b"!="), let present(lp) = builder.types.read_byte_product_of(left.value_type),
        let present(rp) = builder.types.read_byte_product_of(right.value_type) {
        let anon_bytes = builder.types.tracked_slice(SliceElement.Byte, SliceBacking.Anonymous)
        builder.emit_value(Operation.ProjectByteTail(lp, left.slot), anon_bytes, at)
        let lb = try builder.pop_value(at)
        builder.emit_value(Operation.ProjectByteTail(rp, right.slot), anon_bytes, at)
        let rb = try builder.pop_value(at)
        try lower_bytes_eq(mut builder, lb, rb, op == b"==", at)
        return
    }
    if (op == b"==" || op == b"!="), let present(elem_dt) = builder.types.slice_element_of(left.value_type), let present(sc) = elem_dt.scalar() {
        let want_eq = op == b"=="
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
        builder.emit_value(Operation.SliceIndex(s_lhs.slot, s_i.slot, Scalar.Usize, DataType.from_scalar(sc), false), DataType.from_scalar(sc), at)
        let lb = try builder.pop_value(at)
        builder.emit_value(Operation.SliceIndex(s_rhs.slot, s_i.slot, Scalar.Usize, DataType.from_scalar(sc), false), DataType.from_scalar(sc), at)
        let rb = try builder.pop_value(at)
        builder.emit(Operation.Compare(Comparison.Equal, sc, lb.slot, rb.slot), Scalar.Bool, at)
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
    if (op == b"==" || op == b"!="), let present(elem_dt) = builder.types.slice_element_of(left.value_type), let present(elem_p) = builder.types.product_of(elem_dt) {
        let want_eq = op == b"=="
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
        builder.emit_value(Operation.Ext(ExtOp(21u8, 0u8, 1u8, Scalar.Unit, elem_p.module_index, elem_p.index, s_lhs.slot, s_i.slot, 0usize)), builder.types.place(Pointee.Product(elem_p), PointerAccess.Read), at)
        var lp = try builder.pop_value(at)
        builder.emit_value(Operation.Ext(ExtOp(21u8, 0u8, 1u8, Scalar.Unit, elem_p.module_index, elem_p.index, s_rhs.slot, s_i.slot, 0usize)), builder.types.place(Pointee.Product(elem_p), PointerAccess.Read), at)
        var rp = try builder.pop_value(at)
        var cur_p = elem_p
        var found_list: ProductId? = none
        var depth = 0usize
        while depth < 4usize {
            let cf = read checked[cur_p.module_index].products[cur_p.index].fields
            if cf.len() == 4usize, let present(fpt) = builder.types.field_pointer_of(cf[0usize].field_type),
                let Pointee.Scalar(Scalar.U8) = fpt.pointee {
                found_list = present(cur_p)
                break
            }
            if cf.len() == 1usize, let FieldType.Store(ft0) = cf[0usize].field_type,
                let present(inner) = builder.types.product_of(DataType.Store(ft0)) {
                cur_p = inner
                depth += 1usize
            } else { break }
        }
        let b_eq = if let present(list_p) = found_list {
            var walk_p = elem_p
            while !walk_p.is(list_p) {
                let wft = checked[walk_p.module_index].products[walk_p.index].fields[0usize].field_type.id()
                let present(inner) = builder.types.product_of(DataType.Store(wft)) else { break }
                builder.emit_value(Operation.ProjectStorage(walk_p, 0usize, lp.slot), builder.types.place(Pointee.Product(inner), PointerAccess.Read), at)
                lp = try builder.pop_value(at)
                builder.emit_value(Operation.ProjectStorage(walk_p, 0usize, rp.slot), builder.types.place(Pointee.Product(inner), PointerAccess.Read), at)
                rp = try builder.pop_value(at)
                walk_p = inner
            }
            let ptr_dt = try field_data_type(mut builder.types, checked[list_p.module_index].products[list_p.index].fields[0usize].field_type, at)
            let anon_bytes = builder.types.tracked_slice(SliceElement.Byte, SliceBacking.Anonymous)
            builder.emit_value(Operation.LoadField(list_p, 0usize, lp.slot), ptr_dt, at)
            let lptr = try builder.pop_value(at)
            builder.emit_value(Operation.LoadField(list_p, 1usize, lp.slot), DataType.from_scalar(Scalar.Usize), at)
            let l_len = try builder.pop_value(at)
            builder.emit_value(Operation.Ext(ExtOp.make(8u8, anon_bytes, lptr.slot, l_len.slot)), anon_bytes, at)
            let lbytes = try builder.pop_value(at)
            builder.emit_value(Operation.LoadField(list_p, 0usize, rp.slot), ptr_dt, at)
            let rptr = try builder.pop_value(at)
            builder.emit_value(Operation.LoadField(list_p, 1usize, rp.slot), DataType.from_scalar(Scalar.Usize), at)
            let r_len = try builder.pop_value(at)
            builder.emit_value(Operation.Ext(ExtOp.make(8u8, anon_bytes, rptr.slot, r_len.slot)), anon_bytes, at)
            let rbytes = try builder.pop_value(at)
            try lower_bytes_eq(mut builder, lbytes, rbytes, true, at)
            try builder.pop_value(at)
        } else {
            try lower_value_eq(mut builder, checked, lp, rp, true, at)
            try builder.pop_value(at)
        }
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
    if (op == b"==" || op == b"!="),
        try lower_mixed_sequence_eq(mut builder, checked, left, right, op == b"==", at) {
        return
    }
    if (op == b"<" || op == b"<=" || op == b">" || op == b">="),
        !builder.types.is_text_data(left.value_type) && !builder.types.is_byte_view_data(left.value_type) &&
        left.value_type.scalar().is_none() &&
        (builder.types.optional_payload_of(left.value_type).is_present() || builder.types.array_of(left.value_type).is_present() ||
         builder.types.array_place(left.value_type).is_present() || builder.types.slice_element_of(left.value_type).is_present()) {
        try lower_structural_order(mut builder, checked, op, left, right, at)
        return
    }
    if (op == b"==" || op == b"!="), let present(p) = builder.types.product_or_place(left.value_type) {
        let want_eq = op == b"=="
        let fields = read checked[p.module_index].products[p.index].fields
        if let present(lbytes) = try comparison_bytes(mut builder, checked, left, at) {
            let present(rbytes) = try comparison_bytes(mut builder, checked, right, at) else { throw LoweringError.Unsupported(at, UnsupportedReason.ComparisonOperand) }
            try lower_bytes_eq(mut builder, lbytes, rbytes, want_eq, at)
            try finish_byte_comparison(mut builder, left, right, at)
            return
        }
        var all_scalar = !fields.is_empty() && left.root.is_none() && right.root.is_none()
        for f in fields.as_slice() {
            let ftid = f.field_type.id()
            if DataType.Store(ftid).scalar().is_present() {} else { all_scalar = false; break }
        }
        if all_scalar {
            let l_is_place = builder.types.stored_type(left.value_type).is_present()
            let r_is_place = builder.types.stored_type(right.value_type).is_present()
            var acc: Value? = none
            for fi in 0usize..fields.len() {
                let ftid = fields[fi].field_type.id()
                let present(sc) = DataType.Store(ftid).scalar() else { throw LoweringError.Inconsistent(at) }
                if l_is_place { builder.emit_value(Operation.LoadField(p, fi, left.slot), DataType.from_scalar(sc), at) }
                else { builder.emit_value(Operation.Project(p, fi, left.slot), DataType.from_scalar(sc), at) }
                let lf = try builder.pop_value(at)
                if r_is_place { builder.emit_value(Operation.LoadField(p, fi, right.slot), DataType.from_scalar(sc), at) }
                else { builder.emit_value(Operation.Project(p, fi, right.slot), DataType.from_scalar(sc), at) }
                let rf = try builder.pop_value(at)
                builder.emit(Operation.Compare(Comparison.Equal, sc, lf.slot, rf.slot), Scalar.Bool, at)
                let feq = try builder.pop_value(at)
                acc = if let present(prev) = acc {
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
            return
        }
        try lower_value_eq(mut builder, checked, left, right, want_eq, at)
        return
    }
    if (op == b"==" || op == b"!="),
        (if let present(_) = builder.types.enumeration_or_read_place(left.value_type) { true } else { false }) {
        try lower_value_eq(mut builder, checked, left, right, op == b"==", at)
        return
    }
    if (op == b"==" || op == b"!="),
        (builder.types.array_place(left.value_type).is_present() || builder.types.byte_slice_pointer_of(left.value_type).is_present() ||
            (if let present((_, acc)) = builder.types.optional_cell_of(left.value_type), let PointerAccess.Mut = acc { true } else { false }) ||
            (!builder.types.is_ordering(left.value_type) && builder.types.read_atomic_of(left.value_type).is_none() &&
            builder.types.callable_of(left.value_type).is_none() && builder.types.erased_of(left.value_type).is_none() &&
            builder.types.read_byte_product_of(left.value_type).is_none() && builder.types.optional_cell_of(left.value_type).is_none() &&
            !builder.types.is_raw_byte_pointer(left.value_type) &&
            builder.types.text_backing_of(left.value_type).is_none() && builder.types.mutable_bytes_of(left.value_type).is_none() &&
            builder.types.tracked_slice_of(left.value_type).is_none() && builder.types.region_product_of(left.value_type).is_none() &&
            builder.types.exclusive_byte_descriptor_of(left.value_type).is_none() &&
            (builder.types.optional_payload_of(left.value_type).is_present() || builder.types.outcome_of(left.value_type).is_present() || builder.types.array_of(left.value_type).is_present() ||
             (if let DataType.Store(_) = left.value_type { true } else { false })))) {
        try lower_value_eq(mut builder, checked, left, right, op == b"==", at)
        return
    }
    let operation = try binary(builder.types, op, left, right, at)
    builder.emit(take operation, scalar, at)
}
