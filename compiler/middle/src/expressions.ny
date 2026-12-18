import alloc.vec.{ List, with_capacity }
import nylon_foundation.{ Diagnostics, Span }
import nylon_frontend.{ Binding, BodyFacts, CheckedModule, MutArgument, SourceFile, SourceModule, source_file }
import nylon_ir.{ ExtOp, FunctionId, Operation, StaticId, Terminator }
import nylon_syntax.{ NodeId, NodeKind, text_literal }
import nylon_types.{ CopyPayload, DataType, FieldType, Pointee, PointerAccess, Scalar, SliceBacking }
import nylon_frontend as frontend
import super.{ Builder, LocalEvent, LoopFrame, LoweringError, Work, child, emit_literal_view, emit_zero_value, lower, operator, owns_value, parameter_value, schedule_array_index, schedule_slice_bounds, type_name_bytes, value_type }
import super.places.storage_place
import super.intrinsics.{ schedule_ptr_intrinsic }
import super.coercions.{ callee_param_names }
import super.match_arms.optional_cell_address;
import super.patterns.{ field_data_type, split_owned_product }
import super.unions.{ is_union, union_load, union_place }

pub parent fn evaluate<region r>(mut builder: Builder<region r>, read sources: List<SourceModule>, read source: SourceFile,
    read expressions: BodyFacts, read signature: frontend.Function,
    read checked: List<CheckedModule>, id: NodeId): Unit throws LoweringError {
    let parsed = read source.syntax
    let item = parsed.nodes[id.index as usize]
    let span = item.span
    if expressions.expression(id).is_none() {
        if item.kind.is(NodeKind.Group) || item.kind.is(NodeKind.DefaultValue) || item.kind.is(NodeKind.Unsafe) {
            builder.work.push(Work.Evaluate(child(parsed, item, 0)))
            return
        }
        if item.kind.is(NodeKind.None) {
            var opt_payload: CopyPayload? = none
            var wi = builder.work.len()
            while wi > 0usize {
                wi -= 1usize
                match builder.work[wi] {
                    Work.Jump(blk) => {
                        if let present(rr) = builder.blocks[blk].result_root, let present(p) = builder.types.optional_payload_of(rr.value_type) {
                            opt_payload = present(p)
                            break
                        }
                        let params = read builder.blocks[blk].parameters
                        if !params.is_empty(), let present(p) = builder.types.optional_payload_of(params[params.len() - 1usize]) {
                            opt_payload = present(p)
                            break
                        }
                        break
                    },
                    Work.Return(_) => {
                        if let present(p) = builder.types.optional_payload_of(signature.result) { opt_payload = present(p) }
                        break
                    },
                    Work.LeaveScope(_, _) | Work.Discard(_) => {},
                    _ => { break }
                }
            }
            if opt_payload.is_none(), let present(p) = builder.types.optional_payload_of(signature.result) { opt_payload = present(p) }
            if let present(payload) = opt_payload {
                let ty = builder.types.optional_data(payload)
                builder.emit_value(Operation.ConstructOptional(payload, none), ty, span)
                if owns_value(checked, builder.types, ty) { try builder.protect(ty, span) }
                return
            }
        }
        if item.kind.is(NodeKind.Unary) {
            let sp = try operator(source, item)
            if sp == b"mut" || sp == b"read" || sp == b"take" || sp == b"*" {
                let inner = child(parsed, item, 0)
                if (sp == b"mut" || sp == b"read"), parsed.nodes[inner.index as usize].kind.is(NodeKind.Name),
                    let present(inf) = expressions.expression(inner),
                    let present(Binding.TakeOwned(a_param, a_idx)) = inf.binding {
                    let slot_id = if a_param { signature.local_count + a_idx } else { a_idx }
                    builder.work.push(Work.Borrow(if a_param { MutArgument.Parameter(a_idx) } else { MutArgument.Local(slot_id, parsed.nodes[inner.index as usize].span) }, parsed.nodes[inner.index as usize].span, sp == b"mut"))
                    return
                }
                if (sp == b"mut" || sp == b"read"), parsed.nodes[inner.index as usize].kind.is(NodeKind.Index),
                    let present(inf) = expressions.expression(inner), inf.binding.is_none() {
                    let idx_node = parsed.nodes[inner.index as usize]
                    builder.work.push(Work.SliceIndex(idx_node.span, sp == b"mut"))
                    builder.work.push(Work.Evaluate(child(parsed, idx_node, 1usize)))
                    builder.work.push(Work.Evaluate(child(parsed, idx_node, 0usize)))
                    return
                }
                if sp == b"take", parsed.nodes[inner.index as usize].kind.is(NodeKind.Field),
                    let present(ff) = expressions.expression(inner),
                    let present(Binding.ProjectPlace(owner, member) | Binding.Project(owner, member) | Binding.LoadField(owner, member)) = ff.binding {
                    var base_id = child(parsed, parsed.nodes[inner.index as usize], 0usize)
                    while parsed.nodes[base_id.index as usize].kind.is(NodeKind.Group) {
                        base_id = child(parsed, parsed.nodes[base_id.index as usize], 0usize)
                    }
                    if let present(bf) = expressions.expression(base_id) {
                        let s_opt: usize? = match bf.binding {
                            present(Binding.Local(s)) => present(s),
                            present(Binding.Parameter(idx)) => present(signature.local_count + idx),
                            present(Binding.TakeOwned(p, idx)) => present(if p { signature.local_count + idx } else { idx }),
                            _ => none
                        }
                        if let present(s) = s_opt, let present(base) = builder.split_local(s) {
                            let owner = try builder.consume_local(base + member, span)
                            let value = try builder.take_value(owner, span)
                            let ty = value.value_type
                            builder.values.push(value)
                            if owner.root.is_present() { try builder.protect(ty, span) }
                            return
                        }
                        if let present(Binding.Local(s)) = bf.binding {
                            let fbase = if let present(info) = builder.field_tracks.get(s) {
                                (*info).0
                            } else {
                                let count = checked[owner.module_index].products[owner.index].fields.len()
                                if count > 0usize { builder.register_field_tracks(s, count) } else { 0usize }
                            }
                            if let present(info) = builder.field_tracks.get(s), member < (*info).1 {
                                builder.work.push(Work.MoveLocal(fbase + member))
                                builder.has_field_events = true
                            }
                        }
                    }
                }
                if sp == b"*" { builder.work.push(Work.LoadView(span)) }
                builder.work.push(Work.Evaluate(inner))
                return
            }
        }
        throw LoweringError.Inconsistent(span)
    }
    let present(fact) = expressions.expression(id) else { throw LoweringError.Inconsistent(span) }
    // A compiler hint without operands (`core.hint.cold_path()`) has no lowering of its own.
    if item.kind.is(NodeKind.Call), fact.binding.is_none(), let present(unit) = value_type(mut builder.types, fact), unit.is_scalar(Scalar.Unit),
        item.children.end - item.children.begin == 2u32 {
        let arguments = parsed.nodes[child(parsed, item, 1).index as usize]
        if arguments.children.begin == arguments.children.end {
            builder.emit(Operation.Unit, Scalar.Unit, span)
            return
        }
    }
    if let present(Binding.DirectCallbackArgument) = fact.binding {
        builder.emit(Operation.Unit, Scalar.Unit, span)
        return
    }
    if let present(Binding.ClosureConstruct(env_id)) = fact.binding {
        let env_fields = read checked[env_id.module_index].products[env_id.index].fields
        var field_slots = with_capacity<usize>(env_fields.len())
        var fi = 0usize
        for entry in expressions.captures.as_slice() {
            if entry.closure.index != id.index { continue }
            let source_slot = if entry.parameter { signature.local_count + entry.source } else { entry.source }
            let fty = if fi < env_fields.len() {
                try field_data_type(mut builder.types, env_fields[fi].field_type, span)
            } else { DataType.from_scalar(Scalar.Unit) }
            let value = if entry.owned {
                let consumed = try builder.consume_local(source_slot, span)
                try builder.take_value(consumed, span)
            } else if builder.types.is_place(fty) {
                // A view capture: the field holds the source's place (`as_place` maps a value to
                // its place type, so it cannot tell whether a type already is one).
                let raw = if entry.parameter {
                    try parameter_value(mut builder, expressions, signature, entry.source, span)
                } else {
                    let pos = try builder.local_position(source_slot, span)
                    let held = builder.locals[pos].value
                    if expressions.local_is_taken(source_slot) || held.root.is_present() {
                        builder.blocks[builder.current].locals.push(LocalEvent.Read(source_slot, span))
                    }
                    held
                }
                if builder.types.is_place(raw.value_type) { raw }
                else if raw.root.is_present() {
                    let writable = if let present((_, PointerAccess.Mut)) = builder.types.place_of(fty) { true } else { false }
                    try builder.read_value(raw, span, writable)
                } else {
                    try builder.address(raw, span)
                    try builder.pop_value(span)
                }
            } else if entry.parameter {
                let input = try parameter_value(mut builder, expressions, signature, entry.source, span)
                try builder.load(input, span)
            } else {
                let pos = try builder.local_position(source_slot, span)
                try builder.load(builder.locals[pos].value, span)
            }
            field_slots.push(value.slot)
            fi += 1usize
        }
        let pty = builder.types.product_data(env_id)
        builder.emit_value(Operation.Construct(env_id, take field_slots), pty, span)
        if owns_value(checked, builder.types, pty) { try builder.protect(pty, span) }
        return
    }
    if let present(Binding.NumericCast(operand)) = fact.binding {
        builder.work.push(Work.Cast(id))
        builder.work.push(Work.Evaluate(operand))
        return
    }
    if let present(Binding.BlackBox(operand)) = fact.binding {
        builder.work.push(Work.BlackBox(id))
        builder.work.push(Work.Evaluate(operand))
        return
    }
    if item.kind.is(NodeKind.Name), let present(Binding.TakeLocal(slot) | Binding.MutableAlias(slot)) = fact.binding {
        let position = try builder.local_position(slot, span)
        builder.blocks[builder.current].locals.push(LocalEvent.Read(slot, span))
        if let present(Binding.TakeLocal(_)) = fact.binding {
            builder.blocks[builder.current].locals.push(LocalEvent.Move(slot))
        }
        // Preserve the place itself. Loading it would copy the pointee.
        builder.values.push(builder.locals[position].value)
        return
    }
    if let present(Binding.TakeOwned(parameter, index)) = fact.binding {
        let slot_id = if parameter { signature.local_count + index } else { index }
        let unary_op: (bool, bool, bool) = if item.kind.is(NodeKind.Unary), let present(tok) = item.operation {
            let sp = parsed.tokens[tok as usize].span
            let bytes = read source.bytes.as_slice()[sp.begin as usize..sp.end as usize]
            (bytes == b"take", bytes == b"mut", bytes == b"read")
        } else { (false, false, false) }
        let explicit_take = unary_op.0
        let position = try builder.local_position(slot_id, span)
        let owner = builder.locals[position].value
        if unary_op.1 || unary_op.2 {
            builder.blocks[builder.current].locals.push(LocalEvent.Read(slot_id, span))
            let borrowed = try builder.read_value(owner, span, unary_op.1)
            if borrowed.root.is_none() && builder.types.stored_type(borrowed.value_type).is_none() && builder.types.as_place(borrowed.value_type).is_present() {
                try builder.address(borrowed, span)
            } else {
                builder.values.push(borrowed)
            }
            return
        }
        if !explicit_take && owner.root.is_none() {
            builder.blocks[builder.current].locals.push(LocalEvent.Read(slot_id, span))
            builder.values.push(owner)
            return
        }
        let consume_span = if explicit_take && item.children.end > item.children.begin {
            parsed.nodes[child(parsed, item, 0usize).index as usize].span
        } else { span }
        let consumed = try builder.consume_local(slot_id, consume_span)
        let value = try builder.take_value(consumed, span)
        let ty = value.value_type
        builder.values.push(value)
        if consumed.root.is_present() { try builder.protect(ty, span) }
        return
    }
    if let present(Binding.TakeProductField(parameter, index, member, _)) = fact.binding {
        let slot = if parameter { signature.local_count + index } else { index }
        let owner = try builder.take_product_field(checked, slot, member, span)
        let value = try builder.take_value(owner, span)
        let ty = value.value_type
        builder.values.push(value)
        if owner.root.is_present() { try builder.protect(ty, span) }
        return
    }
    if let present(Binding.ErasedWriteSink(sink_id, target, param_idx)) = fact.binding {
        if param_idx >= signature.parameters.len() { throw LoweringError.Inconsistent(span) }
        builder.emit_value(Operation.Parameter(param_idx), signature.parameters[param_idx], span)
        let param_val = try builder.pop_value(span)
        let ptr_ty = builder.types.thin_pointer(nylon_types.ThinPointer(nylon_types.PointerAccess.Mut, Pointee.Scalar(Scalar.U8)))
        builder.emit_value(Operation.Ext(ExtOp.make(3u8, ptr_ty, param_val.slot)), ptr_ty, span)
        let ctx_val = try builder.pop_value(span)
        let sink_ft = try field_data_type(mut builder.types, checked[sink_id.module_index].products[sink_id.index].fields[1usize].field_type, span)
        let present(contract) = builder.types.callable_of(sink_ft) else {
            throw LoweringError.Inconsistent(span)
        }
        builder.emit_value(Operation.FunctionAddress(FunctionId(target.module_index, target.index), contract), builder.types.callable_data(contract), span)
        let fn_val = try builder.pop_value(span)
        var sink_args = List<usize>()
        sink_args.push(ctx_val.slot)
        sink_args.push(fn_val.slot)
        builder.emit_value(Operation.Construct(sink_id, take sink_args), builder.types.product_data(sink_id), span)
        return
    }
    if let present(Binding.FormatRecipe(_, _, _, _)) = fact.binding {
        builder.work.push(Work.FormatRecipe(id))
        var pos = item.children.end
        while pos > item.children.begin {
            pos -= 1u32
            let part = parsed.nodes[parsed.children[pos as usize].index as usize]
            if part.kind.is(NodeKind.FormatHole) && part.children.end > part.children.begin {
                builder.work.push(Work.Evaluate(child(parsed, part, 0usize)))
            }
        }
        return
    }
    if let present(Binding.FormatLiteral(target)) = fact.binding {
        var diagnostics = Diagnostics()
        let decoded = if item.kind.is(NodeKind.Text) {
            text_literal(read source.bytes.as_slice()[span.begin as usize..span.end as usize], span, mut diagnostics)
        } else {
            var literal = b"\"".to_vec()
            for index in item.children.begin..item.children.end {
                let piece = parsed.nodes[parsed.children[index as usize].index as usize].span
                let raw = read source.bytes.as_slice()[piece.begin as usize..piece.end as usize]
                var position = 0usize
                while position < raw.len() {
                    let byte: u8 = raw[position]
                    position += 1usize
                    if (byte == b'{' || byte == b'}') && position < raw.len() && raw[position] == byte {
                        position += 1usize
                    }
                    literal.push(byte)
                }
            }
            literal.push(b'"')
            text_literal(literal.as_slice(), span, mut diagnostics)
        }
        let present(bytes) = take decoded else { throw LoweringError.Inconsistent(span) }
        let text_ty = builder.types.text_data(SliceBacking.Static)
        builder.emit_value(Operation.StaticView(take bytes, true), text_ty, span)
        let tail = try builder.pop_value(span)
        let present(view) = fact.view else { throw LoweringError.Inconsistent(span) }
        var arguments = List<usize>()
        arguments.push(tail.slot)
        builder.emit_value(Operation.Call(FunctionId(target.module_index, target.index), take arguments), view, span)
        return
    }
    let byte_pointer_operand = match fact.binding {
        present(Binding.TextBytes(operand)) | present(Binding.ByteFromRef(operand)) | present(Binding.ByteParts(operand, _)) | present(Binding.ByteTransmute(operand, _)) | present(Binding.ByteReborrow(operand, _, _)) =>
            present(operand),
        present(Binding.ByteSliceToRaw(operand, _)) | present(Binding.RawToByteSlice(operand)) => present(operand),
        _ => none
    }
    if let present(operand) = byte_pointer_operand {
        builder.work.push(Work.BytePointer(id))
        builder.work.push(Work.Evaluate(operand))
        return
    }
    if let present(Binding.OptionalClone(operand, _)) = fact.binding {
        builder.work.push(Work.BytePointer(id))
        var target = operand
        while parsed.nodes[target.index as usize].kind.is(NodeKind.Group) {
            target = child(parsed, parsed.nodes[target.index as usize], 0usize)
        }
        let rn = parsed.nodes[target.index as usize]
        if rn.kind.is(NodeKind.Field),
            let present(rf) = expressions.expression(target),
            let present(Binding.Project(_, _) | Binding.ProjectPlace(_, _) | Binding.LoadField(_, _)) = rf.binding {
            return
        }
        if rn.kind.is(NodeKind.Name),
            let present(of) = expressions.expression(target),
            let present(Binding.TakeOwned(o_param, o_idx)) = of.binding {
            let slot_id = if o_param { signature.local_count + o_idx } else { o_idx }
            builder.work.push(Work.CopyOptional(slot_id, rn.span, false))
            return
        }
        builder.work.push(Work.Evaluate(operand))
        return
    }
    if let present(Binding.OptionalCheck(operand, _) | Binding.OutcomeCheck(operand, _)) = fact.binding {
        builder.work.push(Work.BytePointer(id))
        if parsed.nodes[operand.index as usize].kind.is(NodeKind.Name),
            let present(of) = expressions.expression(operand),
            let present(Binding.TakeOwned(o_param, o_idx)) = of.binding {
            let slot_id = if o_param { signature.local_count + o_idx } else { o_idx }
            builder.work.push(Work.CopyOptional(slot_id, parsed.nodes[operand.index as usize].span, false))
        } else {
            builder.work.push(Work.Evaluate(operand))
        }
        return
    }
    if let present(Binding.OptionalUnwrap(operand) | Binding.OutcomeUnwrap(operand)) = fact.binding {
        builder.work.push(Work.BytePointer(id))
        builder.work.push(Work.Evaluate(operand))
        return
    }
    if let present(Binding.OptionalMember(operand, owner, member)) = fact.binding {
        builder.work.push(Work.OptionalMember(owner, member, span))
        builder.work.push(Work.Evaluate(operand))
        return
    }
    if let present(Binding.OptionalOr(operand, default_id)) = fact.binding {
        builder.work.push(Work.SelectOptionalOr(default_id, span))
        builder.work.push(Work.Evaluate(operand))
        return
    }
    if schedule_ptr_intrinsic(mut builder, parsed, id, fact.binding, span) { return }
    if let present(Binding.ToVec(push_fn, recv_id) | Binding.ClonedToVec(push_fn, _, recv_id)) = fact.binding {
        let rn = parsed.nodes[recv_id.index as usize]
        builder.work.push(Work.ToVec(FunctionId(push_fn.module_index, push_fn.index), id, span))
        if rn.kind.is(NodeKind.Array) {
            var pos = rn.children.end
            while pos > rn.children.begin {
                pos -= 1u32
                builder.work.push(Work.Evaluate(parsed.children[pos as usize]))
            }
        } else {
            builder.work.push(Work.Evaluate(recv_id))
        }
        return
    }
    if let present(Binding.BorrowReceiver(operand)) = fact.binding {
        let writable = if let present(view) = fact.view { builder.types.mut_product_place(view).is_present() || builder.types.mut_scalar_place(view).is_present() } else { false }
        let place = try storage_place(mut builder, source, parsed, checked, expressions, signature, operand, writable)
        builder.values.push(place)
        return
    }
    if let present(Binding.FunctionAddress(target)) = fact.binding {
        if let present(contract) = fact.callable {
            builder.emit_value(Operation.FunctionAddress(FunctionId(target.module_index, target.index), contract),
                builder.types.callable_data(contract), span)
        } else {
            let ptr_ty = builder.types.thin_pointer(nylon_types.ThinPointer(nylon_types.PointerAccess.Read, Pointee.Scalar(Scalar.U8)))
            builder.emit_value(Operation.Ext(ExtOp(23u8, 0u8, 0u8, Scalar.Unit, target.module_index, target.index, 0usize, 0usize, 0usize)), ptr_ty, span)
        }
        return
    }
    if let present(Binding.CallerLocation(product)) = fact.binding {
        builder.emit_value(Operation.CallerLocation(product), builder.types.product_data(product), span)
        return
    }
    if let present(Binding.TypeIdentity(identity)) = fact.binding {
        builder.emit(Operation.TypeIdentity(identity), Scalar.U64, span)
        return
    }
    if let present(Binding.TypeName(identity)) = fact.binding {
        let tn_bytes = type_name_bytes(checked, builder.types, identity)
        let text_ty = builder.types.text_data(SliceBacking.Static)
        builder.emit_value(Operation.StaticView(take tn_bytes, true), text_ty, span)
        return
    }
    if let present(Binding.ConstantText(owner, literal)) = fact.binding {
        let text_ty = builder.types.text_data(SliceBacking.Static)
        try emit_literal_view(mut builder, source_file(sources, owner), literal, text_ty, span)
        return
    }
    if let present(Binding.EnumVariant(bits)) = fact.binding {
        let present(id) = fact.enumeration else { throw LoweringError.Inconsistent(span) }
        let enum_def = read checked[id.module_index].enumerations[id.index]
        if enum_def.has_payloads {
            var ordinal = bits as usize
            for vi in 0usize..enum_def.variants.len() {
                if enum_def.variants[vi].discriminant_bits == bits { ordinal = vi; break }
            }
            let ty = builder.types.enumeration_data(id)
            builder.emit_value(Operation.ConstructVariant(id, ordinal, List<usize>()), ty, span)
            if owns_value(checked, builder.types, ty) { try builder.protect(ty, span) }
        } else {
            let ty = builder.types.enumeration_data(id)
            builder.emit_value(Operation.EnumVariant(id, bits), ty, span)
            if owns_value(checked, builder.types, ty) { try builder.protect(ty, span) }
        }
        return
    }
    if item.kind.is(NodeKind.Field), let present(Binding.ConstructVariant(ordinal)) = fact.binding {
        let present(owner) = fact.enumeration else { throw LoweringError.Inconsistent(span) }
        let ty = builder.types.enumeration_data(owner)
        builder.emit_value(Operation.ConstructVariant(owner, ordinal, List<usize>()), ty, span)
        if owns_value(checked, builder.types, ty) { try builder.protect(ty, span) }
        return
    }
    if let present(Binding.Constant(cidx)) = fact.binding {
        if let present(scalar) = fact.scalar, let present(bits) = fact.integer {
            if scalar.is(Scalar.Bool) {
                builder.emit(Operation.Boolean(bits != 0u128), scalar, span)
            } else if scalar.is_float() {
                builder.emit(Operation.Float(scalar, bits as u64), scalar, span)
            } else {
                builder.emit(Operation.Integer(scalar, bits), scalar, span)
            }
            return
        }
        if !checked.is_empty(), let present(helper) = checked[0usize].constant_helpers.get(cidx) {
            let target = *helper
            let res = checked[target.module_index].functions[target.index].result
            builder.emit_value(Operation.Call(FunctionId(target.module_index, target.index), List<usize>()), res, span)
            if owns_value(checked, builder.types, res) { try builder.protect(res, span) }
            return
        }
        throw LoweringError.Inconsistent(span)
    }
    if !item.kind.is(NodeKind.Assign), let present(Binding.StaticScalar(index)) = fact.binding {
        let present(scalar) = fact.scalar else { throw LoweringError.Inconsistent(span) }
        builder.emit_value(Operation.StaticAddress(StaticId(index)), builder.types.place(Pointee.Scalar(scalar), PointerAccess.Read), span)
        let address = try builder.pop_value(span)
        builder.emit(Operation.LoadStorage(address.slot), scalar, span)
        return
    }
    if let present(Binding.StaticArrayView(index)) = fact.binding {
        builder.work.push(Work.StaticArrayView(index, span))
        return
    }
    if let present(Binding.StaticAtomic(index)) = fact.binding {
        let present(view) = fact.view else { throw LoweringError.Inconsistent(span) }
        let present(scalar) = builder.types.read_atomic_of(view) else { throw LoweringError.Inconsistent(span) }
        builder.emit_value(Operation.StaticAddress(StaticId(index)), builder.types.read_atomic_pointer(scalar), span)
        return
    }
    if let present(Binding.OptionalCellArgument(source, payload)) = fact.binding {
        optional_cell_address(mut builder, source, payload, span)
        return
    }
    if let present(Binding.AtomicOrder(order)) = fact.binding {
        builder.emit_value(Operation.AtomicOrder(order), builder.types.ordering_data(), span)
        return
    }
    match item.kind {
        NodeKind.Group | NodeKind.DefaultValue | NodeKind.Unsafe =>
            builder.work.push(Work.Evaluate(child(parsed, item, 0))),
        NodeKind.Capture => {
            let inner = child(parsed, item, 0)
            let inner_is_outcome = if let present(inf) = expressions.expression(inner) { inf.outcome.is_present() } else { false }
            if !inner_is_outcome, let present(outcome) = fact.outcome {
                builder.work.push(Work.ConstructOutcome(outcome, false, span))
            }
            builder.work.push(Work.Evaluate(inner))
        },
        NodeKind.Try => {
            if let present(Binding.UnwrapOutcome) = fact.binding {
                builder.work.push(Work.UnwrapOutcome(span))
            }
            builder.work.push(Work.Evaluate(child(parsed, item, 0)))
        },
        NodeKind.Await => {
            builder.work.push(Work.Await(id))
            builder.work.push(Work.Evaluate(child(parsed, item, 0)))
        },
        NodeKind.Success | NodeKind.Failure => {
            let operand = child(parsed, item, 0usize)
            let present(fact) = expressions.expression(id) else { throw LoweringError.Inconsistent(span) }
            if let present(outcome) = fact.outcome {
                builder.work.push(Work.ConstructOutcome(outcome, item.kind.is(NodeKind.Failure), span))
            }
            builder.work.push(Work.Evaluate(operand))
        },
        NodeKind.Present => {
            if let present(payload) = fact.optional { builder.work.push(Work.ConstructPresent(payload, span)) }
            builder.work.push(Work.Evaluate(child(parsed, item, 0usize)))
        },
        NodeKind.None => {
            if let present(payload) = fact.optional {
                let ty = builder.types.optional_data(payload)
                builder.emit_value(Operation.ConstructOptional(payload, none), ty, span)
                if owns_value(checked, builder.types, ty) { try builder.protect(ty, span) }
            } else {
                var inferred: DataType? = none
                var wi = builder.work.len()
                while wi > 0usize {
                    wi -= 1usize
                    match builder.work[wi] {
                        Work.Jump(jblk) => {
                            if let present(rr) = builder.blocks[jblk].result_root {
                                inferred = present(rr.value_type)
                            } else if !builder.blocks[jblk].parameters.is_empty() {
                                inferred = present(builder.blocks[jblk].parameters[builder.blocks[jblk].parameters.len() - 1usize])
                            }
                            break
                        },
                        Work.Return(_) => { inferred = present(signature.result); break },
                        Work.Call(call_id, _) => {
                            if let present(cf) = expressions.expression(call_id) {
                                match cf.binding {
                                    present(Binding.Construct(prod)) => {
                                        let pfields = read checked[prod.module_index].products[prod.index].fields
                                        let call_node = parsed.nodes[call_id.index as usize]
                                        var matched_field = false
                                        if call_node.children.end - call_node.children.begin >= 2u32 {
                                            let args_node = parsed.nodes[child(parsed, call_node, 1usize).index as usize]
                                            for ai in args_node.children.begin..args_node.children.end {
                                                let arg_id = parsed.children[ai as usize]
                                                let arg_n = parsed.nodes[arg_id.index as usize]
                                                let expr_id = if arg_n.kind.is(NodeKind.NamedArgument) && arg_n.children.end - arg_n.children.begin >= 2u32 {
                                                    child(parsed, arg_n, 1usize)
                                                } else { arg_id }
                                                if expr_id.index == id.index {
                                                    var fi = (ai - args_node.children.begin) as usize
                                                    if arg_n.kind.is(NodeKind.NamedArgument) && arg_n.children.end - arg_n.children.begin >= 2u32 {
                                                        let lbl_node = parsed.nodes[child(parsed, arg_n, 0usize).index as usize]
                                                        let lbl = read source.bytes.as_slice()[lbl_node.span.begin as usize..lbl_node.span.end as usize]
                                                        for pi in 0usize..pfields.len() {
                                                            if pfields[pi].name.as_slice() == lbl { fi = pi; break }
                                                        }
                                                    }
                                                    if fi < pfields.len(), let success(fdt) = capture field_data_type(mut builder.types, pfields[fi].field_type, span) {
                                                        inferred = present(fdt)
                                                        matched_field = true
                                                    }
                                                    break
                                                }
                                            }
                                        }
                                        if !matched_field {
                                            for f in pfields.as_slice() {
                                                let ftid = f.field_type.id()
                                                if let present(cp) = builder.types.optional_payload_of(DataType.Store(ftid)) {
                                                    inferred = present(builder.types.optional_data(cp))
                                                    break
                                                }
                                            }
                                            if inferred.is_none() {
                                                for f in pfields.as_slice() {
                                                    let ftid = f.field_type.id()
                                                    if let present(acc) = builder.types.byte_slice_pointer_of(DataType.Store(ftid)) {
                                                        inferred = present(builder.types.byte_slice_pointer(acc))
                                                        break
                                                    }
                                                }
                                            }
                                        }
                                    },
                                    present(Binding.Function(target) | Binding.ValueReceiverCall(target) | Binding.ThrowingCall(target, _, _) | Binding.CaptureCall(target, _, _)) => {
                                        let cparams = read checked[target.module_index].functions[target.index].parameters
                                        for p in cparams.as_slice() {
                                            if builder.types.optional_payload_of(p).is_present() { inferred = present(p); break }
                                        }
                                        if inferred.is_none() {
                                            for p in cparams.as_slice() {
                                                if builder.types.byte_slice_pointer_of(p).is_present() { inferred = present(p); break }
                                            }
                                        }
                                    },
                                    _ => {}
                                }
                            }
                            break
                        },
                        _ => {}
                    }
                }
                if inferred.is_none() {
                    if builder.types.optional_payload_of(signature.result).is_present() {
                        inferred = present(signature.result)
                    } else if builder.types.byte_slice_pointer_of(signature.result).is_present() {
                        inferred = present(signature.result)
                    }
                }
                if let present(inf) = inferred, let present(payload) = builder.types.optional_payload_of(inf) {
                    let ty = builder.types.optional_data(payload)
                    builder.emit_value(Operation.ConstructOptional(payload, none), ty, span)
                    if owns_value(checked, builder.types, ty) { try builder.protect(ty, span) }
                } else if let present(inf) = inferred, let present(acc) = builder.types.byte_slice_pointer_of(inf) {
                    let ptr_ty = nylon_types.ThinPointer(acc, Pointee.Scalar(Scalar.U8))
                    builder.emit_value(Operation.NullPointer(ptr_ty), builder.types.thin_pointer(ptr_ty), span)
                    let np = try builder.pop_value(span)
                    builder.emit(Operation.Integer(Scalar.Usize, 0u128), Scalar.Usize, span)
                    let z = try builder.pop_value(span)
                    let bsp = builder.types.byte_slice_pointer(acc)
                    builder.emit_value(Operation.Ext(ExtOp.make(8u8, bsp, np.slot, z.slot, 0usize, 1u8)), bsp, span)
                } else { throw LoweringError.Inconsistent(span) }
            }
        },
        NodeKind.Throw => {
            builder.work.push(Work.Raise(span))
            builder.work.push(Work.Evaluate(child(parsed, item, 0usize)))
        },
        NodeKind.Assembly => {
            let success(spec) = take capture frontend.assembly.describe(source, item) else {
                throw LoweringError.Inconsistent(span)
            }
            builder.work.push(Work.Assembly(id))
            var input = spec.inputs.len()
            while input > 0usize {
                input -= 1usize
                builder.work.push(Work.Evaluate(spec.inputs[input].0))
            }
        },
        NodeKind.Block => {
            let first = item.children.begin
            let last = item.children.end
            var position = last
            builder.work.push(Work.LeaveScope(builder.locals.len(), span))
            if first == last || parsed.nodes[parsed.children[(last - 1u32) as usize].index as usize].semicolon {
                builder.work.push(Work.Unit(span))
            }
            while position > first {
                position -= 1u32
                let statement = parsed.children[position as usize]
                if position + 1u32 != last || parsed.nodes[statement.index as usize].semicolon {
                    builder.work.push(Work.Discard(span))
                }
                builder.work.push(Work.Evaluate(statement))
            }
        },
        NodeKind.If => {
            let cond_id = child(parsed, item, 0)
            let cond_node = parsed.nodes[cond_id.index as usize]
            let opt_cond = if cond_node.kind.is(NodeKind.Condition) { present(cond_id) }
                else if cond_node.kind.is(NodeKind.Conditions) && cond_node.children.end - cond_node.children.begin == 1u32 {
                    let only = child(parsed, cond_node, 0usize)
                    if parsed.nodes[only.index as usize].kind.is(NodeKind.Condition) { present(only) } else { none }
                } else { none }
            let single_pat = if let present(cid) = opt_cond {
                let cn = parsed.nodes[cid.index as usize]
                let c_pat = child(parsed, cn, 0usize)
                parsed.nodes[c_pat.index as usize].kind.is(NodeKind.PatternOr) ||
                (if let present(cf) = expressions.expression(cid),
                    let present(Binding.TaggedPattern(_, _) | Binding.OptionalPattern(none)) = cf.binding { true } else { false }) ||
                (if let present(pf) = expressions.expression(c_pat),
                    let present(Binding.PayloadPattern(_, _)) = pf.binding { true } else { false })
            } else { false }
            if let present(cid) = opt_cond,
                let present(cond_fact) = expressions.expression(cid),
                let present(Binding.OptionalPattern(present(bi))) = cond_fact.binding {
                builder.work.push(Work.SelectIfOptional(id, present(bi)))
                let rhs = child(parsed, parsed.nodes[cid.index as usize], 1usize)
                if parsed.nodes[rhs.index as usize].kind.is(NodeKind.Name),
                    let present(rf) = expressions.expression(rhs),
                    let present(slot_id) = match rf.binding {
                        present(Binding.TakeOwned(r_param, r_idx)) => present(if r_param { signature.local_count + r_idx } else { r_idx }),
                        present(Binding.TakeLocal(r_idx)) => present(r_idx),
                        _ => none
                    } {
                    builder.work.push(Work.CopyOptional(slot_id, parsed.nodes[rhs.index as usize].span, false))
                } else {
                    builder.work.push(Work.Evaluate(rhs))
                }
            } else if single_pat || (cond_node.kind.is(NodeKind.Conditions) && {
                var has_pat = false
                for ci in cond_node.children.begin..cond_node.children.end {
                    let c = parsed.children[ci as usize]
                    let cn = parsed.nodes[c.index as usize]
                    if cn.kind.is(NodeKind.Condition) || cn.kind.is(NodeKind.Binding) {
                        has_pat = true
                        break
                    }
                    if let present(cf) = expressions.expression(c),
                        let present(Binding.OptionalPattern(_) | Binding.TaggedPattern(_, _)) = cf.binding {
                        has_pat = true
                        break
                    }
                }
                has_pat
            }) {
                let result = value_type(mut builder.types, fact)
                let owned = if let present(ty) = result { owns_value(checked, builder.types, ty) } else { false }
                let mark = builder.locals.len()
                let alternative = builder.continuation(none, span)
                let joined = if result.is_present() {
                    let block = builder.continuation(result, span, owned)
                    builder.work.push(Work.Enter(block))
                    builder.work.push(Work.Jump(block))
                    present(block)
                } else { none }
                let no = if item.children.end - item.children.begin == 3u32 {
                    Work.Evaluate(child(parsed, item, 2))
                } else { Work.Unit(span) }
                builder.work.push(no)
                builder.work.push(Work.Enter(alternative))
                builder.work.push(Work.LeaveScope(mark, span))
                let c_begin = if single_pat && cond_node.kind.is(NodeKind.Condition) { item.children.begin } else { cond_node.children.begin }
                let c_end = if single_pat && cond_node.kind.is(NodeKind.Condition) { item.children.begin + 1u32 } else { cond_node.children.end }
                builder.work.push(Work.IfClause(id, cond_id, c_begin, c_end, alternative, joined, mark))
            } else {
                builder.work.push(Work.SelectIf(id))
                builder.work.push(Work.Evaluate(cond_id))
            }
        },
        NodeKind.Match => {
            builder.work.push(Work.SelectMatch(id))
            let subject = child(parsed, item, 0usize)
            let subject_node = parsed.nodes[subject.index as usize]
            if subject_node.kind.is(NodeKind.Tuple) && expressions.expression(subject).is_none() {
                var pos = subject_node.children.end
                while pos > subject_node.children.begin {
                    pos -= 1u32
                    builder.work.push(Work.Evaluate(parsed.children[pos as usize]))
                }
                return
            }
            let present(input) = expressions.expression(subject) else { throw LoweringError.Inconsistent(span) }
            if let present(Binding.TakeOwned(parameter, index)) = input.binding {
                let at = parsed.nodes[subject.index as usize].span
                let owner = try builder.consume_local(if parameter { signature.local_count + index } else { index }, at)
                builder.values.push(owner)
            } else if let present(Binding.TakeProductField(parameter, index, member, _)) = input.binding {
                let at = parsed.nodes[subject.index as usize].span
                let slot = if parameter { signature.local_count + index } else { index }
                let owner = try builder.take_product_field(checked, slot, member, at)
                builder.values.push(owner)
            } else if let present(Binding.ReadMatchPlace(_) | Binding.ReadOptionalCell(_, _)) = input.binding {} else { builder.work.push(Work.Evaluate(subject)) }
        },
        NodeKind.Condition => {
            builder.work.push(Work.TestPattern(id))
            builder.work.push(Work.Evaluate(child(parsed, item, 1usize)))
        },
        NodeKind.While | NodeKind.Loop => {
            let conditional = item.kind.is(NodeKind.While)
            let header = builder.continuation(none, span)
            let result = value_type(mut builder.types, fact)
            let exit = if let present(res) = result {
                let owned_exit = !conditional && owns_value(checked, builder.types, res)
                present(builder.continuation(if conditional { none } else { present(res) }, span, owned_exit))
            } else { none }
            builder.loops.push(LoopFrame(id.index, header, exit, builder.locals.len(), builder.values.len(), !conditional, 0usize, none,
                builder.owned.len()))
            let edge = builder.edge(header)
            builder.close(Terminator.Jump(take edge))
            builder.enter(header)
            let offset = if frontend.loop_label(parsed, item).is_present() { 1usize } else { 0usize }
            let condition = if conditional { present(child(parsed, item, offset)) } else { none }
            builder.work.push(Work.LoopEnd(span))
            if let present(condition_id) = condition {
                let clauses = parsed.nodes[condition_id.index as usize]
                if clauses.kind.is(NodeKind.Condition),
                    let present(condition_fact) = expressions.expression(condition_id),
                    let present(Binding.OptionalPattern(_)) = condition_fact.binding {
                    builder.work.push(Work.ContinueLoop(span))
                    builder.work.push(Work.LeaveScope(builder.locals.len(), span))
                    builder.work.push(Work.WhileSingle(id, condition_id))
                    builder.work.push(Work.Evaluate(child(parsed, clauses, 1usize)))
                    return
                }
                if clauses.kind.is(NodeKind.Conditions) {
                    for position in clauses.children.begin..clauses.children.end {
                        let clause = parsed.children[position as usize]
                        let is_opt = if let present(condition_fact) = expressions.expression(clause),
                            let present(Binding.OptionalPattern(_)) = condition_fact.binding { true } else { false }
                        if is_opt || parsed.nodes[clause.index as usize].kind.is(NodeKind.Condition) {
                            builder.work.push(Work.ContinueLoop(span))
                            builder.work.push(Work.LeaveScope(builder.locals.len(), span))
                            builder.work.push(Work.WhileClause(id, clauses.children.begin, clauses.children.end))
                            return
                        }
                    }
                }
            }
            builder.work.push(Work.LoopBody(id, condition))
            if let present(condition_id) = condition { builder.work.push(Work.Evaluate(condition_id)) }
        },
        NodeKind.For => {
            let offset = if frontend.loop_label(parsed, item).is_present() { 1usize } else { 0usize }
            let pat_id = child(parsed, item, offset)
            let pat_node = parsed.nodes[pat_id.index as usize]
            let range_id = child(parsed, item, offset + 1usize)
            let range = parsed.nodes[range_id.index as usize]
            if range.kind.is(NodeKind.Array) {
                builder.work.push(Work.ForArray(id, range_id))
                var pos = range.children.end
                while pos > range.children.begin {
                    pos -= 1u32
                    let elem_id = parsed.children[pos as usize]
                    let elem_node = parsed.nodes[elem_id.index as usize]
                    if pat_node.kind.is(NodeKind.PatternTuple) && elem_node.kind.is(NodeKind.Tuple) && expressions.expression(elem_id).is_none() {
                        var ti = elem_node.children.end
                        while ti > elem_node.children.begin {
                            ti -= 1u32
                            builder.work.push(Work.Evaluate(parsed.children[ti as usize]))
                        }
                    } else {
                        builder.work.push(Work.Evaluate(elem_id))
                    }
                }
                return
            }
            var sequence = range_id
            while parsed.nodes[sequence.index as usize].kind.is(NodeKind.Group) {
                sequence = child(parsed, parsed.nodes[sequence.index as usize], 0usize)
            }
            if let present(sequence_fact) = expressions.expression(sequence),
                let present(Binding.ByteWindows(base, width)) = sequence_fact.binding {
                builder.work.push(Work.ForWindows(id))
                builder.work.push(Work.Evaluate(width))
                if let present(borrowed) = expressions.mutable_argument(base) {
                    builder.work.push(Work.Borrow(borrowed, parsed.nodes[base.index as usize].span, false))
                } else { builder.work.push(Work.Evaluate(base)) }
                return
            }
            builder.work.push(Work.ForStart(id, range_id))
            if range.kind.is(NodeKind.Range) {
                builder.work.push(Work.Evaluate(child(parsed, range, 1)))
                builder.work.push(Work.Evaluate(child(parsed, range, 0)))
            } else if let present(place) = expressions.mutable_argument(range_id) {
                builder.work.push(Work.Borrow(place, range.span, false))
            } else {
                builder.work.push(Work.Evaluate(range_id))
            }
        },
        NodeKind.Break | NodeKind.Continue => {
            builder.work.push(Work.Transfer(id))
            if item.kind.is(NodeKind.Break) {
                let offset = if frontend.loop_label(parsed, item).is_present() { 1usize } else { 0usize }
                if item.children.begin as usize + offset == item.children.end as usize {
                    builder.work.push(Work.Unit(span))
                } else { builder.work.push(Work.Evaluate(child(parsed, item, offset))) }
            }
        },
        NodeKind.Conditions => builder.work.push(Work.Chain(id, item.children.begin)),
        NodeKind.Coalesce => {
            builder.work.push(Work.SelectOptionalOr(child(parsed, item, 1), item.span))
            builder.work.push(Work.Evaluate(child(parsed, item, 0)))
        },
        NodeKind.Binary => {
            let spelling = try operator(source, item)
            let left = child(parsed, item, 0)
            let right = child(parsed, item, 1)
            if spelling == b"&&" || spelling == b"||" {
                builder.work.push(Work.SelectShort(id, spelling == b"&&"))
                builder.work.push(Work.Evaluate(left))
            } else {
                let is_cmp = spelling == b"==" || spelling == b"!=" || spelling == b"<" || spelling == b"<=" || spelling == b">" || spelling == b">="
                builder.work.push(Work.Binary(id))
                if is_cmp, parsed.nodes[right.index as usize].kind.is(NodeKind.Name),
                    let present(rf) = expressions.expression(right),
                    let present(Binding.TakeOwned(r_param, r_idx)) = rf.binding {
                    let r_slot = if r_param { signature.local_count + r_idx } else { r_idx }
                    builder.work.push(Work.Borrow(if r_param { MutArgument.Parameter(r_idx) } else { MutArgument.Local(r_slot, parsed.nodes[right.index as usize].span) }, parsed.nodes[right.index as usize].span, false))
                } else {
                    builder.work.push(Work.Evaluate(right))
                }
                if is_cmp, parsed.nodes[left.index as usize].kind.is(NodeKind.Name),
                    let present(lf) = expressions.expression(left),
                    let present(Binding.TakeOwned(l_param, l_idx)) = lf.binding {
                    let l_slot = if l_param { signature.local_count + l_idx } else { l_idx }
                    builder.work.push(Work.Borrow(if l_param { MutArgument.Parameter(l_idx) } else { MutArgument.Local(l_slot, parsed.nodes[left.index as usize].span) }, parsed.nodes[left.index as usize].span, false))
                } else {
                    builder.work.push(Work.Evaluate(left))
                }
            }
        },
        NodeKind.Tuple => {
            var position = item.children.end
            builder.work.push(Work.Call(id, (position - item.children.begin) as usize))
            while position > item.children.begin {
                position -= 1u32
                builder.work.push(Work.Evaluate(parsed.children[position as usize]))
            }
        },
        NodeKind.Closure => {
            for entry in expressions.captures.as_slice() {
                if entry.closure.index != id.index { continue }
                let source_slot = if entry.parameter { signature.local_count + entry.source } else { entry.source }
                let value = if entry.owned {
                    let consumed = try builder.consume_local(source_slot, span)
                    let moved = try builder.take_value(consumed, span)
                    if consumed.root.is_present() {
                        let ty = moved.value_type
                        builder.values.push(moved)
                        try builder.protect(ty, span)
                        try builder.pop_value(span)
                    } else { moved }
                } else if entry.parameter {
                    let input = try parameter_value(mut builder, expressions, signature, entry.source, span)
                    try builder.load(input, span)
                } else {
                    let pos = try builder.local_position(source_slot, span)
                    try builder.load(builder.locals[pos].value, span)
                }
                try builder.bind(expressions, entry.slot, value, span)
            }
            builder.emit(Operation.Unit, Scalar.Unit, span)
        },
        NodeKind.Call | NodeKind.Owner => {
            if let present(Binding.Closure(_, _, _)) = fact.binding {
                let args = parsed.nodes[child(parsed, item, 1usize).index as usize]
                builder.work.push(Work.Evaluate(child(parsed, args, 0usize)))
                return
            }
            if let present(Binding.RetainCollection(body_expr, slot_a, target_pt, is_mut, is_deque)) = fact.binding {
                let callee = parsed.nodes[child(parsed, item, 0usize).index as usize]
                let recv = child(parsed, callee, 0usize)
                builder.work.push(Work.RetainCollection(body_expr, slot_a, target_pt, is_mut, is_deque, span))
                if let present(borrowed) = expressions.mutable_argument(recv) {
                    builder.work.push(Work.Borrow(borrowed, parsed.nodes[recv.index as usize].span, true))
                } else {
                    builder.work.push(Work.Evaluate(recv))
                }
                return
            }
            if let present(Binding.ResizeWith(n_arg, body_expr, prod, elem_pt, push_fn)) = fact.binding {
                let callee = parsed.nodes[child(parsed, item, 0usize).index as usize]
                let recv = child(parsed, callee, 0usize)
                builder.work.push(Work.ResizeWith(body_expr, prod, elem_pt, FunctionId(push_fn.module_index, push_fn.index), span))
                builder.work.push(Work.Evaluate(n_arg))
                if let present(borrowed) = expressions.mutable_argument(recv) {
                    builder.work.push(Work.Borrow(borrowed, parsed.nodes[recv.index as usize].span, true))
                } else {
                    builder.work.push(Work.Evaluate(recv))
                }
                return
            }
            if let present(Binding.ClosureCall(closure)) = fact.binding {
                let syntax = parsed.nodes[closure.index as usize]
                let offset = parsed.nodes[child(parsed, syntax, 0usize).index as usize].kind.is(NodeKind.Modifier) as usize
                let parameters = parsed.nodes[child(parsed, syntax, offset).index as usize]
                let args = parsed.nodes[child(parsed, item, 1usize).index as usize]
                builder.work.push(Work.LeaveScope(builder.locals.len(), span))
                builder.work.push(Work.Evaluate(parsed.children[(syntax.children.end - 1u32) as usize]))
                var pos = (parameters.children.end - parameters.children.begin) as usize
                while pos != 0usize {
                    pos -= 1usize
                    let param = child(parsed, parameters, pos)
                    let present(Binding.Local(slot)) = expressions.expression(param).or_panic().binding else {
                        throw LoweringError.Inconsistent(span)
                    }
                    builder.work.push(Work.ClosureParameter(slot, span))
                    builder.work.push(Work.Evaluate(child(parsed, args, pos)))
                }
                return
            }
            if let present(Binding.ByteWindows(base, width)) = fact.binding {
                if let present(wf) = expressions.expression(width), let present(0u128) = wf.integer {
                    let text_ty = builder.types.text_data(SliceBacking.Static)
                    builder.emit_value(Operation.StaticView(b"window size must be nonzero".to_vec(), true), text_ty, span)
                    let message = try builder.pop_value(span)
                    builder.close(Terminator.Panic(message.slot))
                    return
                }
                if parsed.nodes[width.index as usize].kind.is(NodeKind.Name),
                    let present(wf) = expressions.expression(width),
                    let present(Binding.Local(w_slot)) = wf.binding,
                    !expressions.local_is_taken(w_slot) {
                    let w_pos = try builder.local_position(w_slot, span)
                    let w_val = try builder.load(builder.locals[w_pos].value, span)
                    builder.emit(Operation.Integer(Scalar.Usize, 0u128), Scalar.Usize, span)
                    let zero = try builder.pop_value(span)
                    builder.emit(Operation.Compare(nylon_ir.Comparison.NotEqual, Scalar.Usize, w_val.slot, zero.slot), Scalar.Bool, span)
                    let nonzero = try builder.pop_value(span)
                    let ok_blk = builder.continuation(none, span)
                    let bad_blk = builder.continuation(none, span)
                    builder.branch(nonzero.slot, ok_blk, bad_blk)
                    builder.enter(bad_blk)
                    let text_ty = builder.types.text_data(SliceBacking.Static)
                    builder.emit_value(Operation.StaticView(b"window size must be nonzero".to_vec(), true), text_ty, span)
                    let message = try builder.pop_value(span)
                    builder.close(Terminator.Panic(message.slot))
                    builder.enter(ok_blk)
                    builder.work.push(Work.SliceRange(false, false, false, false, span))
                    if let present(borrowed) = expressions.mutable_argument(base) {
                        builder.work.push(Work.Borrow(borrowed, parsed.nodes[base.index as usize].span, false))
                    } else { builder.work.push(Work.Evaluate(base)) }
                    return
                }
                builder.work.push(Work.SliceRange(false, false, false, false, span))
                builder.work.push(Work.Discard(span))
                builder.work.push(Work.Evaluate(width))
                if let present(borrowed) = expressions.mutable_argument(base) {
                    builder.work.push(Work.Borrow(borrowed, parsed.nodes[base.index as usize].span, false))
                } else { builder.work.push(Work.Evaluate(base)) }
                return
            }
            if let present(Binding.IntegerBigEndianBytes) = fact.binding {
                let callee = parsed.nodes[child(parsed, item, 0usize).index as usize]
                builder.work.push(Work.IntegerBigEndianBytes(span))
                builder.work.push(Work.Evaluate(child(parsed, callee, 0usize)))
                return
            }
            if let present(Binding.NullPointer) = fact.binding {
                let present(pointer) = fact.pointer else { throw LoweringError.Inconsistent(span) }
                builder.emit_value(Operation.NullPointer(pointer), builder.types.thin_pointer(pointer), span)
                return
            }
            if let present(Binding.IntegerMethod(method)) = fact.binding {
                let callee = parsed.nodes[child(parsed, item, 0usize).index as usize]
                let arguments = parsed.nodes[child(parsed, item, 1usize).index as usize]
                builder.work.push(Work.IntegerMethod(method, span))
                if arguments.children.begin != arguments.children.end {
                    builder.work.push(Work.Evaluate(child(parsed, arguments, 0usize)))
                }
                builder.work.push(Work.Evaluate(child(parsed, callee, 0usize)))
                return
            }
            if let present(Binding.AtomicLoad(address) | Binding.AtomicCompareExchange(address)) = fact.binding {
                let arguments = parsed.nodes[child(parsed, item, 1usize).index as usize]
                builder.work.push(Work.PointerMethod(id))
                var position = arguments.children.end
                while position > arguments.children.begin {
                    position -= 1u32
                    builder.work.push(Work.Evaluate(parsed.children[position as usize]))
                }
                builder.work.push(Work.Evaluate(address))
                return
            }
            let pointer_method = match fact.binding {
                present(Binding.PointerAdd) | present(Binding.PointerCast) | present(Binding.PointerReadUnaligned) => true,
                _ => false
            }
            if pointer_method {
                var path = parsed.nodes[child(parsed, item, 0usize).index as usize]
                if let present(Binding.PointerCast) = fact.binding {
                    path = parsed.nodes[child(parsed, path, 0usize).index as usize]
                }
                builder.work.push(Work.PointerMethod(id))
                if let present(Binding.PointerAdd) = fact.binding {
                    let arguments = parsed.nodes[child(parsed, item, 1usize).index as usize]
                    builder.work.push(Work.Evaluate(child(parsed, arguments, 0usize)))
                }
                builder.work.push(Work.Evaluate(child(parsed, path, 0usize)))
                return
            }
            if let present(Binding.SliceLength(empty)) = fact.binding {
                let callee = parsed.nodes[child(parsed, item, 0usize).index as usize]
                builder.work.push(Work.SliceLength(span, empty))
                builder.work.push(Work.Evaluate(child(parsed, callee, 0usize)))
                return
            }
            if let present(Binding.Abort) = fact.binding {
                let callee_node = parsed.nodes[child(parsed, item, 0usize).index as usize]
                let is_panic_msg = if callee_node.kind.is(NodeKind.Field) && callee_node.children.end - callee_node.children.begin == 2u32 {
                    let m_span = parsed.nodes[child(parsed, callee_node, 1usize).index as usize].span
                    read source.bytes.as_slice()[m_span.begin as usize..m_span.end as usize] == b"panic_message"
                } else { false }
                if is_panic_msg && signature.parameters.len() == 1usize && builder.types.is_text_data(signature.parameters[0usize]) {
                    builder.emit_value(Operation.Parameter(0usize), signature.parameters[0usize], span)
                    let msg = try builder.pop_value(span)
                    builder.close(Terminator.Panic(msg.slot))
                    return
                }
                builder.close(Terminator.Abort)
                return
            }
            if let present(bits) = fact.integer {
                if let present(Binding.SizeOfVal(_, _)) = fact.binding {
                } else {
                    let present(scalar) = fact.scalar else { throw LoweringError.Inconsistent(span) }
                    builder.emit(Operation.Integer(scalar, bits), scalar, span)
                    return
                }
            }
            if let present(Binding.PartitionPoint(predicate, slot, list)) = fact.binding {
                let callee = parsed.nodes[child(parsed, item, 0usize).index as usize]
                let recv = child(parsed, callee, 0usize)
                builder.work.push(Work.PartitionPoint(predicate, slot, list, span))
                if let present(borrowed) = expressions.mutable_argument(recv) {
                    builder.work.push(Work.Borrow(borrowed, parsed.nodes[recv.index as usize].span, false))
                } else {
                    builder.work.push(Work.Evaluate(recv))
                }
                return
            }
            if let present(Binding.ArrayTryFrom(list, array, length, operand)) = fact.binding {
                builder.work.push(Work.ArrayTryFrom(list, array, length, span))
                builder.work.push(Work.Evaluate(operand))
                return
            }
            if let present(Binding.SortSlice(body_expr, slot_a, target_pt, by_key, is_list, stable, cached)) = fact.binding {
                let callee = parsed.nodes[child(parsed, item, 0usize).index as usize]
                let recv = if callee.kind.is(NodeKind.Field) {
                    child(parsed, callee, 0usize)
                } else {
                    let args_node = parsed.nodes[child(parsed, item, 1usize).index as usize]
                    child(parsed, args_node, 0usize)
                }
                builder.work.push(Work.SortSlice(body_expr, slot_a, target_pt, by_key, is_list, stable, cached, span))
                if let present(borrowed) = expressions.mutable_argument(recv) {
                    builder.work.push(Work.Borrow(borrowed, parsed.nodes[recv.index as usize].span, true))
                } else {
                    builder.work.push(Work.Evaluate(recv))
                }
                return
            }
            if fact.binding.is_none() {
                let callee = parsed.nodes[child(parsed, item, 0).index as usize]
                let arguments = parsed.nodes[child(parsed, item, 1).index as usize]
                if callee.kind.is(NodeKind.Field) {
                    let member_node = parsed.nodes[child(parsed, callee, 1usize).index as usize]
                    let msp = read source.bytes.as_slice()[member_node.span.begin as usize..member_node.span.end as usize]
                    let recv = child(parsed, callee, 0usize)
                    if msp == b"last" || msp == b"first" {
                        builder.work.push(Work.ListEnd(msp == b"last", span))
                        if let present(borrowed) = expressions.mutable_argument(recv) {
                            builder.work.push(Work.Borrow(borrowed, parsed.nodes[recv.index as usize].span, false))
                        } else {
                            builder.work.push(Work.Evaluate(recv))
                        }
                        return
                    }
                    if (msp == b"min" || msp == b"max") && arguments.children.end - arguments.children.begin == 1u32 {
                        builder.work.push(Work.Call(id, 2usize))
                        builder.work.push(Work.Evaluate(child(parsed, arguments, 0usize)))
                        builder.work.push(Work.Evaluate(recv))
                        return
                    }
                    if msp == b"wrapping_neg" && arguments.children.begin == arguments.children.end {
                        builder.work.push(Work.Call(id, 1usize))
                        builder.work.push(Work.Evaluate(recv))
                        return
                    }
                    if msp == b"is_ascii" && arguments.children.begin == arguments.children.end {
                        builder.work.push(Work.Call(id, 1usize))
                        builder.work.push(Work.Evaluate(recv))
                        return
                    }
                    if msp == b"copy_from_slice" && arguments.children.end - arguments.children.begin == 1u32 {
                        builder.work.push(Work.Call(id, 2usize))
                        builder.work.push(Work.Evaluate(child(parsed, arguments, 0usize)))
                        if let present(borrowed) = expressions.mutable_argument(recv) {
                            builder.work.push(Work.Borrow(borrowed, parsed.nodes[recv.index as usize].span, true))
                        } else {
                            builder.work.push(Work.Evaluate(recv))
                        }
                        return
                    }
                    // The checker types a borrowing `.iter()` as its receiver, which a loop walks.
                    if msp == b"iter" && arguments.children.end == arguments.children.begin {
                        builder.work.push(Work.Evaluate(recv))
                        return
                    }
                }
                throw LoweringError.Inconsistent(span)
            }
            let arguments = parsed.nodes[child(parsed, item, 1).index as usize]
            // A method call with explicit type arguments (`value.method<T>(...)`) wraps its member path.
            let written_callee = parsed.nodes[child(parsed, item, 0).index as usize]
            let callee = if written_callee.kind.is(NodeKind.GenericApply) && written_callee.children.end > written_callee.children.begin &&
                parsed.nodes[child(parsed, written_callee, 0usize).index as usize].kind.is(NodeKind.Field) {
                parsed.nodes[child(parsed, written_callee, 0usize).index as usize]
            } else { written_callee }
            if callee.kind.is(NodeKind.Field), arguments.children.end - arguments.children.begin == 1u32,
                let present(Binding.Function(target)) = fact.binding,
                checked[target.module_index].functions[target.index].parameters.len() == 3usize {
                let mem_n = parsed.nodes[child(parsed, callee, 1usize).index as usize]
                let recv_id = child(parsed, callee, 0usize)
                let recv_n = parsed.nodes[recv_id.index as usize]
                if read source.bytes.as_slice()[mem_n.span.begin as usize..mem_n.span.end as usize] == b"or_insert" && recv_n.kind.is(NodeKind.Call) {
                    let inner_callee = parsed.nodes[child(parsed, recv_n, 0usize).index as usize]
                    let inner_args = parsed.nodes[child(parsed, recv_n, 1usize).index as usize]
                    if inner_callee.kind.is(NodeKind.Field) && inner_args.children.end - inner_args.children.begin == 1u32 {
                        let inner_mem = parsed.nodes[child(parsed, inner_callee, 1usize).index as usize]
                        if read source.bytes.as_slice()[inner_mem.span.begin as usize..inner_mem.span.end as usize] == b"entry" {
                            let map_id = child(parsed, inner_callee, 0usize)
                            let key_id = child(parsed, inner_args, 0usize)
                            let val_id = child(parsed, arguments, 0usize)
                            builder.work.push(Work.Call(id, 3usize))
                            builder.work.push(Work.Evaluate(val_id))
                            builder.work.push(Work.Evaluate(key_id))
                            if let present(borrowed) = expressions.mutable_argument(map_id) {
                                builder.work.push(Work.Borrow(borrowed, parsed.nodes[map_id.index as usize].span, true))
                            } else {
                                builder.work.push(Work.Evaluate(map_id))
                            }
                            return
                        }
                    }
                }
            }
            if let present(Binding.ClosureEnvCall(_)) = fact.binding {
                let supplied_args = (arguments.children.end - arguments.children.begin) as usize
                builder.work.push(Work.Call(id, supplied_args + 1usize))
                var position = arguments.children.end
                while position > arguments.children.begin {
                    position -= 1u32
                    let arg_id = parsed.children[position as usize]
                    if let present(borrowed) = expressions.mutable_argument(arg_id) {
                        builder.work.push(Work.Borrow(borrowed, parsed.nodes[arg_id.index as usize].span, false))
                    } else {
                        builder.work.push(Work.Evaluate(arg_id))
                    }
                }
                let callee_id = child(parsed, item, 0usize)
                if let present(borrowed) = expressions.mutable_argument(callee_id) {
                    builder.work.push(Work.Borrow(borrowed, parsed.nodes[callee_id.index as usize].span, true))
                } else {
                    builder.work.push(Work.Evaluate(callee_id))
                }
                return
            }
            let receiver_node = if callee.kind.is(NodeKind.Field) { present(child(parsed, callee, 0usize)) } else { none }
            let method_receiver = if let present(base) = receiver_node { expressions.mutable_argument(base) } else { none }
            let value_receiver = if let present(base) = receiver_node, let present(value) = expressions.expression(base),
                let present(Binding.TakeOwned(_, _) | Binding.TakeProductField(_, _, _, _)) = value.binding { present(base) } else { none }
            let value_receiver = match fact.binding {
                present(Binding.ValueReceiverCall(_)) => receiver_node,
                present(Binding.ThrowingCall(_, _, true)) | present(Binding.CaptureCall(_, _, true)) => receiver_node,
                _ => value_receiver
            }
            let raw_receiver = if let present(Binding.RawWitnessCall(_, pointer, _)) = fact.binding { present(pointer) } else { none }
            let call_sig_opt = match fact.binding {
                present(Binding.Function(t) | Binding.ValueReceiverCall(t) | Binding.ThrowingCall(t, _, _) | Binding.CaptureCall(t, _, _)) => present(t),
                _ => none
            }
            let supplied_args = (arguments.children.end - arguments.children.begin) as usize
            let value_receiver = if method_receiver.is_none() && value_receiver.is_none() && raw_receiver.is_none(),
                let present(base) = receiver_node, expressions.expression(base).is_present(),
                let present(t) = call_sig_opt,
                checked[t.module_index].functions[t.index].parameters.len() > supplied_args {
                present(base)
            } else { value_receiver }
            let has_receiver = method_receiver.is_present() || value_receiver.is_present()
            var position = arguments.children.end
            let call_work = builder.work.len()
            builder.work.push(Work.Call(id, supplied_args +
                ((has_receiver || raw_receiver.is_present()) as usize)))
            while position > arguments.children.begin {
                position -= 1u32
                let raw_arg = parsed.children[position as usize]
                let is_named = parsed.nodes[raw_arg.index as usize].kind.is(NodeKind.NamedArgument)
                let argument = if is_named {
                    child(parsed, parsed.nodes[raw_arg.index as usize], 1usize)
                } else { raw_arg }
                var arg_slot = (position - arguments.children.begin) as usize + ((has_receiver || raw_receiver.is_present()) as usize)
                if is_named, let present(t) = call_sig_opt {
                    let lbl_node = parsed.nodes[child(parsed, parsed.nodes[raw_arg.index as usize], 0usize).index as usize]
                    let lbl = read source.bytes.as_slice()[lbl_node.span.begin as usize..lbl_node.span.end as usize]
                    let pnames = callee_param_names(sources, checked, t.module_index, t.index)
                    for pi in 0usize..pnames.len() {
                        if pnames[pi].as_slice() == lbl { arg_slot = pi; break }
                    }
                }
                if schedule_erasure(mut builder, expressions, argument, parsed.nodes[argument.index as usize].span) { continue }
                let arg_writable = if let present(t) = call_sig_opt,
                    arg_slot < checked[t.module_index].functions[t.index].parameters.len() {
                    let pty = checked[t.module_index].functions[t.index].parameters[arg_slot]
                    builder.types.stored_type(pty).is_present() && !builder.types.is_read_place(pty)
                } else { false }
                if let present(borrowed) = expressions.mutable_argument(argument) {
                    let at = parsed.nodes[argument.index as usize].span
                    if let present(argument_fact) = expressions.expression(argument) {
                        match argument_fact.binding {
                            present(Binding.ErasedWriteSink(_, _, _)) => {
                                builder.work.push(Work.Evaluate(argument))
                                continue
                            },
                            present(Binding.ByteArrayArgument(writable, descriptor)) => builder.work.push(Work.ByteArrayView(argument.index, writable, descriptor, at)),
                            present(Binding.SliceRange(lower, upper, inclusive)) => {
                                let writable = if let present(v) = argument_fact.view { builder.types.mutable_bytes_of(v).is_present() } else { false }
                                builder.work.push(Work.SliceRange(lower.is_present(), upper.is_present(), inclusive, true, at))
                                builder.work.push(Work.ByteArrayView(argument.index, writable, none, at))
                                builder.work.push(Work.Borrow(borrowed, at, writable))
                                schedule_slice_bounds(mut builder, lower, upper)
                                continue
                            },
                            _ => {}
                        }
                    }
                    builder.work.push(Work.Borrow(borrowed, at, arg_writable))
                } else if let present(argument_fact) = expressions.expression(argument) {
                    if let present(Binding.TakeOwned(a_param, a_idx)) = argument_fact.binding,
                        let present(t) = call_sig_opt,
                        arg_slot < checked[t.module_index].functions[t.index].parameters.len(),
                        {
                            let an = parsed.nodes[argument.index as usize]
                            let is_explicit_take = an.kind.is(NodeKind.Unary) && {
                                if let present(tok) = an.operation {
                                    let sp = parsed.tokens[tok as usize].span
                                    read source.bytes.as_slice()[sp.begin as usize..sp.end as usize] == b"take"
                                } else { false }
                            }
                            !is_explicit_take
                        } {
                        let pty = checked[t.module_index].functions[t.index].parameters[arg_slot]
                        let at = parsed.nodes[argument.index as usize].span
                        let slot_id = if a_param { signature.local_count + a_idx } else { a_idx }
                        if builder.types.stored_type(pty).is_present() {
                            builder.work.push(Work.Borrow(if a_param { MutArgument.Parameter(a_idx) } else { MutArgument.Local(slot_id, at) }, at, arg_writable))
                        } else if builder.types.optional_payload_of(pty).is_present() {
                            builder.work.push(Work.CopyOptional(slot_id, at, owns_value(checked, builder.types, pty)))
                        } else {
                            builder.work.push(Work.Evaluate(argument))
                        }
                    } else if let present(Binding.ByteSliceReborrow(parameter, writable, descriptor)) = argument_fact.binding {
                        builder.work.push(Work.ByteSliceReborrow(argument.index, parameter, writable, descriptor, parsed.nodes[argument.index as usize].span))
                    } else if let present(Binding.ArrayArgument(literal) | Binding.ScopedArray(literal)) = argument_fact.binding {
                        if let present(Binding.ScopedArray(_)) = argument_fact.binding {
                            builder.work.push(Work.StackSlice(argument, literal))
                        } else { builder.work[call_work] = Work.CallWithArrays(id, has_receiver) }
                        let array = parsed.nodes[literal.index as usize]
                        var element = array.children.end
                        while element > array.children.begin {
                            element -= 1u32
                            builder.work.push(Work.Evaluate(parsed.children[element as usize]))
                        }
                    } else { builder.work.push(Work.Evaluate(argument)) }
                } else {
                    builder.work.push(Work.Evaluate(argument))
                }
            }
            if let present(Binding.IndirectCall(_)) = fact.binding {
                builder.work.push(Work.Evaluate(child(parsed, item, 0usize)))
            }
            if let present(Binding.ErasedCall(_, _, _)) = fact.binding, !callee.kind.is(NodeKind.Projection) {
                let projected = if callee.kind.is(NodeKind.Field),
                    let present(member_fact) = expressions.expression(child(parsed, callee, 1usize)),
                    let present(Binding.Function(_)) = member_fact.binding { true } else { false }
                if !projected { builder.work.push(Work.Evaluate(child(parsed, callee, 0usize))) }
            }
            if let present(borrowed) = method_receiver {
                let base = child(parsed, callee, 0usize)
                // A method reached through `Deref`/`DerefMut`: the member records the projecting call,
                // which takes the borrowed receiver and yields the method's receiver.
                let projector = if callee.kind.is(NodeKind.Field),
                    let present(member_fact) = expressions.expression(child(parsed, callee, 1usize)),
                    let present(Binding.Function(found)) = member_fact.binding,
                    checked[found.module_index].functions[found.index].parameters.len() == 1usize { present(found) } else { none }
                let recv_sig = if projector.is_present() { projector } else { call_sig_opt }
                let recv_writable = if let present(t) = recv_sig,
                    !checked[t.module_index].functions[t.index].parameters.is_empty() {
                    let pty = checked[t.module_index].functions[t.index].parameters[0usize]
                    builder.types.stored_type(pty).is_present() && !builder.types.is_read_place(pty)
                } else { false }
                if projector.is_present() {
                    builder.work.push(Work.Call(child(parsed, callee, 1usize), 1usize))
                }
                builder.work.push(Work.Borrow(borrowed, parsed.nodes[base.index as usize].span, recv_writable))
            } else if let present(base) = value_receiver { builder.work.push(Work.Evaluate(base)) }
            if let present(pointer) = raw_receiver { builder.work.push(Work.Evaluate(pointer)) }
        },
        NodeKind.Integer | NodeKind.Floating | NodeKind.Character | NodeKind.Byte | NodeKind.Unary => {
            if let present(bits) = fact.integer {
                let present(scalar) = fact.scalar else { throw LoweringError.Inconsistent(span) }
                if scalar.is_float() { builder.emit(Operation.Float(scalar, bits as u64), scalar, span) }
                else { builder.emit(Operation.Integer(scalar, bits), scalar, span) }
            } else if item.kind.is(NodeKind.Unary) {
                let spelling = try operator(source, item)
                let inner = child(parsed, item, 0)
                if spelling == b"-" || spelling == b"!", let present(Binding.EnumComparison(target)) = fact.binding {
                    builder.work.push(Work.UnaryOperator(FunctionId(target.module_index, target.index), span))
                }
                else if spelling == b"-" { builder.work.push(Work.Negate(span)) }
                else if spelling == b"!" { builder.work.push(Work.Complement(span)) }
                else if let present(Binding.TakeLocal(slot)) = fact.binding { builder.work.push(Work.MoveLocal(slot)) }
                else if (spelling == b"mut" || spelling == b"read"), parsed.nodes[inner.index as usize].kind.is(NodeKind.Name),
                    let present(inf) = expressions.expression(inner),
                    let present(Binding.TakeOwned(a_param, a_idx)) = inf.binding {
                    let slot_id = if a_param { signature.local_count + a_idx } else { a_idx }
                    builder.work.push(Work.Borrow(if a_param { MutArgument.Parameter(a_idx) } else { MutArgument.Local(slot_id, parsed.nodes[inner.index as usize].span) }, parsed.nodes[inner.index as usize].span, spelling == b"mut"))
                    return
                }
                else if (spelling == b"mut" || spelling == b"read"), parsed.nodes[inner.index as usize].kind.is(NodeKind.Index),
                    let present(inf) = expressions.expression(inner) {
                    if let present(Binding.ArrayIndex(addressed)) = inf.binding {
                        try schedule_array_index(mut builder, source, parsed, checked, expressions, signature, inner, addressed, false)
                        return
                    }
                    if inf.binding.is_none() {
                        let idx_node = parsed.nodes[inner.index as usize]
                        builder.work.push(Work.SliceIndex(idx_node.span, spelling == b"mut"))
                        builder.work.push(Work.Evaluate(child(parsed, idx_node, 1usize)))
                        builder.work.push(Work.Evaluate(child(parsed, idx_node, 0usize)))
                        return
                    }
                }
                else if spelling == b"take", parsed.nodes[inner.index as usize].kind.is(NodeKind.Field),
                    let present(ff) = expressions.expression(inner),
                    let present(Binding.ProjectPlace(owner, member) | Binding.Project(owner, member) | Binding.LoadField(owner, member)) = ff.binding {
                    var base_id = child(parsed, parsed.nodes[inner.index as usize], 0usize)
                    while parsed.nodes[base_id.index as usize].kind.is(NodeKind.Group) {
                        base_id = child(parsed, parsed.nodes[base_id.index as usize], 0usize)
                    }
                    if let present(bf) = expressions.expression(base_id), let present(Binding.Local(s)) = bf.binding,
                        builder.split_local(s).is_none() {
                        let fbase = if let present(info) = builder.field_tracks.get(s) {
                            (*info).0
                        } else {
                            let count = checked[owner.module_index].products[owner.index].fields.len()
                            if count > 0usize { builder.register_field_tracks(s, count) } else { 0usize }
                        }
                        if let present(info) = builder.field_tracks.get(s), member < (*info).1 {
                            builder.work.push(Work.MoveLocal(fbase + member))
                            builder.has_field_events = true
                        }
                    }
                }
                else if spelling != b"take" && spelling != b"read" && spelling != b"mut" && spelling != b"*" { throw LoweringError.Inconsistent(span) }
                if spelling == b"*" { builder.work.push(Work.LoadView(span)) }
                builder.work.push(Work.Evaluate(inner))
            } else { throw LoweringError.Inconsistent(span) }
        },
        NodeKind.Cast => {
            builder.work.push(Work.Cast(id))
            builder.work.push(Work.Evaluate(child(parsed, item, 0)))
        },
        NodeKind.Array | NodeKind.Repeat => {
            builder.work.push(Work.ArrayLiteral(id))
            let end = if item.kind.is(NodeKind.Repeat) { item.children.begin + 1u32 } else { item.children.end }
            var position = end
            while position > item.children.begin {
                position -= 1u32
                builder.work.push(Work.Evaluate(parsed.children[position as usize]))
            }
        },
        NodeKind.Index => {
            if let present(Binding.ConstantArrayIndex(target)) = fact.binding {
                builder.work.push(Work.StaticArrayIndex(id, target))
                builder.work.push(Work.Evaluate(child(parsed, item, 1usize)))
                return
            }
            if let present(Binding.ArrayIndex(addressed)) = fact.binding {
                try schedule_array_index(mut builder, source, parsed, checked, expressions, signature, id, addressed, true)
                return
            }
            if let present(Binding.ListIndex(product)) = fact.binding {
                let base_id = child(parsed, item, 0)
                var cur = base_id
                var is_place = false
                loop {
                    let cn = parsed.nodes[cur.index as usize]
                    if cn.kind.is(NodeKind.Group) || cn.kind.is(NodeKind.Field) || cn.kind.is(NodeKind.Index) {
                        cur = child(parsed, cn, 0usize)
                        continue
                    }
                    if cn.kind.is(NodeKind.Name) { is_place = true }
                    break
                }
                builder.work.push(Work.ListIndex(product, id, base_id, is_place, span))
                builder.work.push(Work.Evaluate(child(parsed, item, 1)))
                if !is_place { builder.work.push(Work.Evaluate(base_id)) }
                return
            }
            if let present(Binding.SliceRange(lower, upper, inclusive)) = fact.binding {
                builder.work.push(Work.SliceRange(lower.is_present(), upper.is_present(), inclusive, false, span))
                schedule_slice_bounds(mut builder, lower, upper)
                let base_id = child(parsed, item, 0)
                let base_is_array = if let present(bf) = expressions.expression(base_id),
                    let present(bvt) = value_type(mut builder.types, bf),
                    builder.types.array_of(bvt).is_present() { true } else { false }
                let writable_range = if let present(v) = fact.view, builder.types.mutable_bytes_of(v).is_present() { true }
                    else if let present(v) = fact.view, let present(nylon_types.PointerAccess.Mut) = builder.types.byte_slice_pointer_of(v) { true }
                    else { false }
                if base_is_array {
                    if let present(place) = expressions.mutable_argument(base_id) {
                        builder.work.push(Work.Borrow(place, parsed.nodes[base_id.index as usize].span, writable_range))
                    } else if parsed.nodes[base_id.index as usize].kind.is(NodeKind.Name) || parsed.nodes[base_id.index as usize].kind.is(NodeKind.Field) {
                        let place = try storage_place(mut builder, source, parsed, checked, expressions, signature, base_id, writable_range)
                        builder.values.push(place)
                    } else {
                        builder.work.push(Work.Evaluate(base_id))
                    }
                    return
                }
            } else {
                let writable_idx = if let present(Binding.MutableSliceIndex) = fact.binding { true } else { false }
                builder.work.push(Work.SliceIndex(span, writable_idx))
                builder.work.push(Work.Evaluate(child(parsed, item, 1)))
            }
            builder.work.push(Work.Evaluate(child(parsed, item, 0)))
        },
        NodeKind.Text => {
            let present(view) = fact.view else { throw LoweringError.Inconsistent(span) }
            try emit_literal_view(mut builder, source, span, view, span)
        },
        NodeKind.Boolean => builder.emit(Operation.Boolean(source.bytes[span.begin as usize] == b't'), Scalar.Bool, span),
        NodeKind.Unit => builder.emit(Operation.Unit, Scalar.Unit, span),
        NodeKind.Binding => {
            if let present(Binding.DiscardPlace) = fact.binding { builder.emit(Operation.Unit, Scalar.Unit, span) }
            else {
                let count = item.children.end - item.children.begin
                let last = item.children.end - 1u32
                let last_node = parsed.nodes[parsed.children[last as usize].index as usize]
                if count == 2u32 && (last_node.kind.is(NodeKind.TypeName) || last_node.kind.is(NodeKind.TypeApply) ||
                    last_node.kind.is(NodeKind.TypeTuple) || last_node.kind.is(NodeKind.TypeOptional) ||
                    last_node.kind.is(NodeKind.TypePointer) || last_node.kind.is(NodeKind.TypeArray) ||
                    last_node.kind.is(NodeKind.TypeSlice) || last_node.kind.is(NodeKind.TypeBorrow) ||
                    last_node.kind.is(NodeKind.TypeOutcome) || last_node.kind.is(NodeKind.TypeSources) ||
                    last_node.kind.is(NodeKind.TypeErased) || last_node.kind.is(NodeKind.TypeOpaque) ||
                    last_node.kind.is(NodeKind.TypeCallable) || last_node.kind.is(NodeKind.TypeOwner) ||
                    last_node.kind.is(NodeKind.TypePinned) || last_node.kind.is(NodeKind.TypeGroup) ||
                    last_node.kind.is(NodeKind.TypeProjection) || last_node.kind.is(NodeKind.TypeEffect)) {
                    let pat_id = child(parsed, item, 0usize)
                    let present(pat_fact) = expressions.expression(pat_id) else { throw LoweringError.Inconsistent(span) }
                    let present(raw_decl_ty) = value_type(mut builder.types, pat_fact) else { throw LoweringError.Inconsistent(span) }
                    let decl_ty = builder.types.stored_type(raw_decl_ty).or(raw_decl_ty)
                    if let present(Binding.Local(slot)) = fact.binding, let present(op) = item.operation {
                        let keyword = parsed.tokens[op as usize].span
                        let immutable = read source.bytes.as_slice()[keyword.begin as usize..keyword.end as usize] == b"let"
                        if let present(product) = builder.types.product_of(decl_ty) {
                            let zero = try emit_zero_value(mut builder, checked, decl_ty, span)
                            if owns_value(checked, builder.types, decl_ty) {
                                let root = builder.new_root(decl_ty)
                                let present(root_id) = root.root else { throw LoweringError.Inconsistent(span) }
                                builder.emit_value(Operation.InitOwned(root_id, zero.slot), DataType.from_scalar(Scalar.Unit), span)
                                let _ = try builder.pop_value(span)
                                try builder.bind_raw(slot, root, span, false)
                            } else {
                                try builder.address(zero, span)
                                let storage = try builder.pop_value(span)
                                try builder.bind_raw(slot, storage, span, false)
                            }
                            let count = checked[product.module_index].products[product.index].fields.len()
                            if count > 0usize {
                                let base = builder.register_field_tracks(slot, count)
                                for m in 0usize..count {
                                    builder.blocks[builder.current].locals.push(LocalEvent.Declare(base + m, immutable))
                                }
                            } else {
                                let slot_key = slot
                                let _ = builder.declared_locals.insert(slot_key)
                                builder.has_field_events = true
                                builder.blocks[builder.current].locals.push(LocalEvent.Declare(slot, immutable))
                            }
                            builder.emit(Operation.Unit, Scalar.Unit, span)
                            return
                        }
                        if owns_value(checked, builder.types, decl_ty) {
                            let root = builder.new_root(decl_ty)
                            try builder.bind_raw(slot, root, span, false)
                        } else {
                            let zero = try emit_zero_value(mut builder, checked, decl_ty, span)
                            try builder.address(zero, span)
                            let storage = try builder.pop_value(span)
                            try builder.bind_raw(slot, storage, span, false)
                        }
                        let slot_key2 = slot
                        let _ = builder.declared_locals.insert(slot_key2)
                        builder.has_field_events = true
                        builder.blocks[builder.current].locals.push(LocalEvent.Declare(slot, immutable))
                        builder.emit(Operation.Unit, Scalar.Unit, span)
                        return
                    }
                    let zero = try emit_zero_value(mut builder, checked, decl_ty, span)
                    let initial = if owns_value(checked, builder.types, decl_ty) {
                        let root = builder.new_root(decl_ty)
                        let present(root_id) = root.root else { throw LoweringError.Inconsistent(span) }
                        builder.emit_value(Operation.InitOwned(root_id, zero.slot), DataType.from_scalar(Scalar.Unit), span)
                        let _ = try builder.pop_value(span)
                        root
                    } else { zero }
                    builder.values.push(initial)
                    builder.work.push(Work.Bind(id))
                    return
                }
                builder.work.push(Work.Bind(id))
                let initializer = if last_node.kind.is(NodeKind.LetElse) {
                    parsed.children[(last - 1u32) as usize]
                } else { parsed.children[last as usize] }
                if !schedule_erasure(mut builder, expressions, initializer, parsed.nodes[initializer.index as usize].span) {
                    builder.work.push(Work.Evaluate(initializer))
                }
            }
        },
        NodeKind.Assign => {
            if let present(Binding.EnumComparison(target)) = fact.binding {
                // `a op= b` on a product: `b` first, then `mut a`, then the overload call.
                let lhs = child(parsed, item, 0usize)
                let present(borrowed) = expressions.mutable_argument(lhs) else { throw LoweringError.Inconsistent(span) }
                builder.work.push(Work.CompoundOperator(FunctionId(target.module_index, target.index), span))
                builder.work.push(Work.Borrow(borrowed, parsed.nodes[lhs.index as usize].span, true))
                builder.work.push(Work.Evaluate(child(parsed, item, 1)))
                return
            }
            builder.work.push(Work.Assign(id))
            if let present(Binding.ArrayIndex(_) | Binding.MutableSliceIndex | Binding.ListIndex(_)) = fact.binding {
                var target = child(parsed, item, 0usize)
                while parsed.nodes[target.index as usize].kind.is(NodeKind.Group) {
                    target = child(parsed, parsed.nodes[target.index as usize], 0usize)
                }
                if let present(Binding.MutableSliceIndex) = fact.binding {
                    let index = parsed.nodes[target.index as usize]
                    builder.work.push(Work.SliceIndex(index.span, true))
                    builder.work.push(Work.Evaluate(child(parsed, index, 1usize)))
                    builder.work.push(Work.Evaluate(child(parsed, index, 0usize)))
                } else if let present(Binding.ListIndex(_)) = fact.binding {
                    let index = parsed.nodes[target.index as usize]
                    builder.work.push(Work.Evaluate(child(parsed, index, 1usize)))
                } else {
                    try schedule_array_index(mut builder, source, parsed, checked, expressions, signature, target, true, false)
                }
            }
            builder.work.push(Work.Evaluate(child(parsed, item, 1)))
            // `call().field = value`: the call yields the place the store projects from, and runs first.
            if let present(Binding.LoadField(_, _) | Binding.ProjectPlace(_, _) | Binding.Project(_, _)) = fact.binding {
                var root = child(parsed, item, 0usize)
                loop {
                    let node = parsed.nodes[root.index as usize]
                    if node.kind.is(NodeKind.Group) || node.kind.is(NodeKind.Field) { root = child(parsed, node, 0usize); continue }
                    break
                }
                if parsed.nodes[root.index as usize].kind.is(NodeKind.Call) { builder.work.push(Work.Evaluate(root)) }
            }
        },
        NodeKind.Return => {
            builder.work.push(Work.Return(span))
            if item.children.begin == item.children.end {
                builder.work.push(Work.Unit(span))
            } else {
                builder.work.push(Work.Evaluate(child(parsed, item, 0)))
            }
        },
        NodeKind.Name => {
            if let present(bits) = fact.integer {
                let present(scalar) = fact.scalar else { throw LoweringError.Inconsistent(span) }
                if scalar.is(Scalar.Bool) { builder.emit(Operation.Boolean(bits != 0u128), scalar, span) }
                else { builder.emit(Operation.Integer(scalar, bits), scalar, span) }
                return
            }
            match fact.binding {
                present(Binding.Parameter(parameter)) => {
                    let value = try parameter_value(mut builder, expressions, signature, parameter, span)
                    let loaded = if let present(st) = builder.types.stored_type(value.value_type), owns_value(checked, builder.types, st) { value }
                        else { try builder.load(value, span) }
                    builder.values.push(loaded)
                },
                present(Binding.Local(id)) => {
                    if expressions.local_is_taken(id) || builder.declared_locals.contains(id) {
                        builder.blocks[builder.current].locals.push(LocalEvent.Read(id, span))
                    }
                    builder.emit_whole_read(id, span)
                    let position = try builder.local_position(id, span)
                    let value = builder.locals[position].value
                    // A pointer-typed local in storage is read by loading the pointer out of it.
                    let loaded = if let present(st) = builder.types.stored_type(value.value_type),
                            builder.types.is_word_pointer(st) { try builder.load(value, span) }
                        else if fact.pointer.is_present() { value }
                        else if !expressions.local_is_addressed(id), let present((_, PointerAccess.Mut)) = builder.types.scalar_place(value.value_type) { value }
                        else if let present(view) = fact.view, builder.types.is_place(view) || builder.types.pointer_of(view).is_present() { value }
                        else if let present(st) = builder.types.stored_type(value.value_type), owns_value(checked, builder.types, st) { value }
                        else { try builder.load(value, span) }
                    builder.values.push(loaded)
                },
                present(Binding.Construct(product)) => {
                    let present(result) = value_type(mut builder.types, fact) else { throw LoweringError.Inconsistent(span) }
                    builder.emit_value(Operation.Construct(product, List<usize>()), result, span)
                    if owns_value(checked, builder.types, result) { try builder.protect(result, span) }
                },
                _ => { throw LoweringError.Inconsistent(span) }
            }
        },
        NodeKind.Field => {
            if let present(Binding.Construct(product)) = fact.binding {
                let present(result) = value_type(mut builder.types, fact) else { throw LoweringError.Inconsistent(span) }
                builder.emit_value(Operation.Construct(product, List<usize>()), result, span)
                if owns_value(checked, builder.types, result) { try builder.protect(result, span) }
                return
            }
            if let present(Binding.ReadResultField(product, member)) = fact.binding {
                let present(value) = value_type(mut builder.types, fact) else { throw LoweringError.Inconsistent(span) }
                let ty = if let present(array) = builder.types.array_of(value) { builder.types.place(Pointee.Array(array), PointerAccess.Read) } else { value }
                builder.emit_value(Operation.ReadResultField(product, member), ty, span)
                return
            }
            if let present(bits) = fact.integer {
                let present(scalar) = fact.scalar else { throw LoweringError.Inconsistent(span) }
                if scalar.is_float() { builder.emit(Operation.Float(scalar, bits as u64), scalar, span) }
                else { builder.emit(Operation.Integer(scalar, bits), scalar, span) }
                return
            }
            let base_id = child(parsed, item, 0usize)
            var base_node = base_id
            while parsed.nodes[base_node.index as usize].kind.is(NodeKind.Group) {
                base_node = child(parsed, parsed.nodes[base_node.index as usize], 0usize)
            }
            if let present(Binding.LoadField(_, member) | Binding.ProjectPlace(_, member) | Binding.Project(_, member)) = fact.binding,
                let present(base_fact) = expressions.expression(base_node) {
                let root_slot = match base_fact.binding {
                    present(Binding.Local(slot)) => present(slot),
                    present(Binding.Parameter(index)) => present(signature.local_count + index),
                    present(Binding.TakeOwned(parameter, index)) => present(if parameter { signature.local_count + index } else { index }),
                    _ => none
                }
                if let present(slot) = root_slot, let present(base) = builder.split_local(slot) {
                    let position = try builder.local_position(base + member, span)
                    let value = builder.locals[position].value
                    if value.root.is_none() && builder.types.stored_type(value.value_type).is_none() {
                        builder.values.push(value)
                        return
                    }
                }
                if let present(Binding.Local(slot)) = base_fact.binding, builder.field_tracks.get(slot).is_present() {
                    builder.emit_field_event_read(slot, member, span)
                    if let present(Binding.Project(product, member)) = fact.binding,
                        let present(res_ty) = value_type(mut builder.types, fact) {
                        let position = try builder.local_position(slot, span)
                        let value = builder.locals[position].value
                        let proj_ty = builder.types.stored_type(res_ty).or(res_ty)
                        if value.root.is_none() && builder.types.stored_type(value.value_type).is_none() &&
                            value.value_type.is(builder.types.product_data(product)) {
                            builder.emit_value(Operation.Project(product, member, value.slot), proj_ty, span)
                            return
                        }
                        if builder.types.place_of(value.value_type).is_present() {
                            builder.emit_value(Operation.LoadField(product, member, value.slot), proj_ty, span)
                            return
                        }
                    }
                }
            }
            if let present(Binding.LoadField(product, member)) = fact.binding {
                let present(result) = value_type(mut builder.types, fact) else { throw LoweringError.Inconsistent(span) }
                let place = try storage_place(mut builder, source, parsed, checked, expressions, signature, base_id)
                if is_union(builder.types, product) {
                    let field = try union_load(mut builder, checked, product, member, place, span)
                    builder.values.push(field)
                    return
                }
                builder.emit_value(Operation.LoadField(product, member, place.slot), result, span)
                return
            }
            if let present(Binding.ProjectPlace(product, member)) = fact.binding {
                if is_union(builder.types, product) {
                    let place = try storage_place(mut builder, source, parsed, checked, expressions, signature, base_id)
                    if let present(view) = fact.view, builder.types.is_place(view) {
                        let writable = !builder.types.is_read_place(view)
                        let field = try union_place(mut builder, checked, product, member, place, writable, span)
                        builder.values.push(field)
                        return
                    }
                    let field = try union_load(mut builder, checked, product, member, place, span)
                    builder.values.push(field)
                    return
                }
                if let present(base_fact) = expressions.expression(base_node) {
                    let root_slot = match base_fact.binding {
                        present(Binding.Local(slot)) => present(slot),
                        present(Binding.Parameter(index)) => present(signature.local_count + index),
                        _ => none
                    }
                    if let present(slot) = root_slot, builder.local_indices[slot].is_present() {
                        let position = try builder.local_position(slot, span)
                        let value = builder.locals[position].value
                        if value.root.is_none() && builder.types.stored_type(value.value_type).is_none() && value.value_type.is(builder.types.product_data(product)),
                            let present(res_ty) = value_type(mut builder.types, fact) {
                            let proj_ty = builder.types.stored_type(res_ty).or(res_ty)
                            if builder.types.array_of(proj_ty).is_none() {
                                builder.emit_value(Operation.Project(product, member, value.slot), proj_ty, span)
                                return
                            }
                        }
                    }
                }
                let base_node = parsed.nodes[child(parsed, item, 0usize).index as usize]
                if base_node.kind.is(NodeKind.Call) || base_node.kind.is(NodeKind.Index) {
                    builder.work.push(Work.Project(id))
                    builder.work.push(Work.Evaluate(child(parsed, item, 0usize)))
                    return
                }
                let place = try storage_place(mut builder, source, parsed, checked, expressions, signature, id)
                let loaded = if let present(view) = fact.view, builder.types.product_place(view).is_present() { place }
                    else if let present(st) = builder.types.stored_type(place.value_type), owns_value(checked, builder.types, st) { place }
                    else { try builder.load(place, span) }
                builder.values.push(loaded)
                return
            } else if let present(Binding.Project(_, _)) = fact.binding { builder.work.push(Work.Project(id)) }
            else if value_type(mut builder.types, fact).is_present() { throw LoweringError.Inconsistent(span) }
            builder.work.push(Work.Evaluate(child(parsed, item, 0usize)))
        },
        NodeKind.GenericApply => {
            throw LoweringError.Inconsistent(span)
        },
        _ => { throw LoweringError.Unsupported(span) }
    }
}

// Lower an expression the checker coerced to an erased view (frontend ErasedArgument): the erased
// view it upcasts, or the place it erases, then the erasure itself.
pub parent fn schedule_erasure<region r>(mut builder: Builder<region r>, read expressions: BodyFacts, id: NodeId, at: Span): bool {
    let present(erasure) = expressions.erasure(id) else { return false }
    builder.work.push(Work.Erase(id, at))
    if let present(inner) = erasure.upcast { builder.work.push(Work.EvaluateDirect(inner)) }
    else if let present(borrowed) = expressions.mutable_argument(id) { builder.work.push(Work.Borrow(borrowed, at, true)) }
    else { builder.work.push(Work.EvaluateDirect(id)) }
    true
}
