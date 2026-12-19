import alloc.vec.{ List }
import nylon_foundation.{ Span }
import nylon_frontend.{ Binding, BodyFacts, CheckedModule, SourceFile, SourceModule }
import nylon_ir.{ Operation }
import nylon_syntax.{ NodeId, NodeKind }
import nylon_types.{ Scalar }
import nylon_frontend as frontend
import super.{ Builder, LoweringError, UnsupportedReason, Work, child, emit_literal_view, parameter_value, value_type }
import evaluate_arms.{ evaluate_assign, evaluate_binding, evaluate_call, evaluate_field, evaluate_for, evaluate_if, evaluate_index, evaluate_integer, evaluate_name, evaluate_none, evaluate_while }
import alloc.vec.{ with_capacity }
import nylon_foundation.{ Diagnostics }
import nylon_frontend.{ MutArgument, source_file }
import nylon_ir.{ ExtOp, FunctionId, StaticId }
import nylon_syntax.{ text_literal }
import nylon_types.{ CopyPayload, DataType, Pointee, PointerAccess, SliceBacking }
import super.{ LocalEvent, Operator, operator, owns_value, type_name_bytes }
import super.places.{ storage_place }
import super.intrinsics.{ schedule_ptr_intrinsic }
import super.match_arms.{ optional_cell_address }
import super.patterns.{ field_data_type }

internal module evaluate_arms;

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
            if sp.is(Operator.Mut) || sp.is(Operator.Read) || sp.is(Operator.Take) || sp.is(Operator.Dereference) {
                let inner = child(parsed, item, 0)
                if (sp.is(Operator.Mut) || sp.is(Operator.Read)), parsed.nodes[inner.index as usize].kind.is(NodeKind.Name),
                    let present(inf) = expressions.expression(inner),
                    let present(Binding.TakeOwned(a_param, a_idx)) = inf.binding {
                    let slot_id = if a_param { signature.local_count + a_idx } else { a_idx }
                    builder.work.push(Work.Borrow(if a_param { MutArgument.Parameter(a_idx) } else { MutArgument.Local(slot_id, parsed.nodes[inner.index as usize].span) }, parsed.nodes[inner.index as usize].span, sp.is(Operator.Mut)))
                    return
                }
                if (sp.is(Operator.Mut) || sp.is(Operator.Read)), parsed.nodes[inner.index as usize].kind.is(NodeKind.Index),
                    let present(inf) = expressions.expression(inner), inf.binding.is_none() {
                    let idx_node = parsed.nodes[inner.index as usize]
                    builder.work.push(Work.SliceIndex(idx_node.span, sp.is(Operator.Mut)))
                    builder.work.push(Work.Evaluate(child(parsed, idx_node, 1usize)))
                    builder.work.push(Work.Evaluate(child(parsed, idx_node, 0usize)))
                    return
                }
                if sp.is(Operator.Take), parsed.nodes[inner.index as usize].kind.is(NodeKind.Field),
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
                                builder.work.push(Work.MoveLocal(fbase + member, span))
                                builder.has_field_events = true
                            }
                        }
                    }
                }
                if sp.is(Operator.Dereference) { builder.work.push(Work.LoadView(span)) }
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
            builder.blocks[builder.current].locals.push(LocalEvent.Move(slot, span))
        }
        // Preserve the place itself. Loading it would copy the pointee.
        builder.values.push(builder.locals[position].value)
        return
    }
    if let present(Binding.TakeOwned(parameter, index)) = fact.binding {
        let slot_id = if parameter { signature.local_count + index } else { index }
        let unary_op: (bool, bool, bool) = if item.kind.is(NodeKind.Unary), item.operation.is_present() {
            let kind = try operator(source, item)
            (kind.is(Operator.Take), kind.is(Operator.Mut), kind.is(Operator.Read))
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
    if let present(Binding.StaticAggregate(index)) = fact.binding {
        if item.kind.is(NodeKind.Assign) { return }
        if item.kind.is(NodeKind.Field) {
            let parent = try storage_place(mut builder, source, parsed, checked, expressions, signature, id)
            let value = try builder.load(parent, span)
            builder.values.push(value)
            return
        }
        let present(value) = value_type(mut builder.types, fact) else { throw LoweringError.Inconsistent(span) }
        let present(place) = builder.types.as_place(value) else { throw LoweringError.Inconsistent(span) }
        builder.emit_value(Operation.StaticAddress(StaticId(index)), place, span)
        if !item.kind.is(NodeKind.Name) { return }
        let address = try builder.pop_value(span)
        let loaded = try builder.load(address, span)
        builder.values.push(loaded)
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
        NodeKind.None => { try evaluate_none(mut builder, source, expressions, signature, checked, id) },
        NodeKind.Throw => {
            builder.work.push(Work.Raise(span))
            builder.work.push(Work.Evaluate(child(parsed, item, 0usize)))
        },
        NodeKind.Assembly => {
            let success(spec) = take capture frontend.assembly.describe(source, item, false, builder.types.target()) else {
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
        NodeKind.If => { try evaluate_if(mut builder, source, expressions, signature, checked, id) },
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
        NodeKind.While | NodeKind.Loop => { try evaluate_while(mut builder, source, expressions, checked, id) },
        NodeKind.For => { try evaluate_for(mut builder, source, expressions, id) },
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
            if spelling.is(Operator.ShortAnd) || spelling.is(Operator.ShortOr) {
                builder.work.push(Work.SelectShort(id, spelling.is(Operator.ShortAnd)))
                builder.work.push(Work.Evaluate(left))
            } else {
                let is_cmp = spelling.comparison()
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
        NodeKind.Call | NodeKind.Owner => { try evaluate_call(mut builder, sources, source, expressions, signature, checked, id) },
        NodeKind.Integer | NodeKind.Floating | NodeKind.Character | NodeKind.Byte | NodeKind.Unary => { try evaluate_integer(mut builder, source, expressions, signature, checked, id) },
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
        NodeKind.Index => { try evaluate_index(mut builder, source, expressions, signature, checked, id) },
        NodeKind.Text => {
            let present(view) = fact.view else { throw LoweringError.Inconsistent(span) }
            try emit_literal_view(mut builder, source, span, view, span)
        },
        NodeKind.Boolean => builder.emit(Operation.Boolean(source.bytes[span.begin as usize] == b't'), Scalar.Bool, span),
        NodeKind.Unit => builder.emit(Operation.Unit, Scalar.Unit, span),
        NodeKind.Binding => { try evaluate_binding(mut builder, source, expressions, checked, id) },
        NodeKind.Assign => { try evaluate_assign(mut builder, source, expressions, signature, checked, id) },
        NodeKind.Return => {
            builder.work.push(Work.Return(span))
            if item.children.begin == item.children.end {
                builder.work.push(Work.Unit(span))
            } else {
                builder.work.push(Work.Evaluate(child(parsed, item, 0)))
            }
        },
        NodeKind.Name => { try evaluate_name(mut builder, source, expressions, signature, checked, id) },
        NodeKind.Field => { try evaluate_field(mut builder, source, expressions, signature, checked, id) },
        NodeKind.GenericApply => {
            throw LoweringError.Inconsistent(span)
        },
        _ => { throw LoweringError.Unsupported(span, UnsupportedReason.ExpressionKind) }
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
