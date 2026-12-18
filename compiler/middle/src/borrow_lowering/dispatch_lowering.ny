import alloc.vec.List
import nylon_frontend.{ Binding, BodyFacts, SourceFile }
import nylon_frontend as frontend
import nylon_ir.borrow_ir.{ BorrowExit, BorrowOp, BorrowValue, Place, Projection, ValueAccess }
import nylon_syntax.{ NodeId, NodeKind }
import nylon_types.{ DataType }
import nylon_types.store.records.{ AggregateKind, ParameterMode, TypeId }
import super.super.{ Operator, child }
import super.{ Context, DEPTH_LIMIT, Lowering, Unsupported }
import super.builtin_calls.{ optional_member, unwrap_or }
import super.closure_lowering.{ closure }
import super.invocations.{ call }
import super.loop_lowering.{ aggregate, iterate, transfer }
import super.operator_lowering.{ assign, binary, bind, braces, branch, literal, load, unary }
import super.pattern_lowering.{ attempt, construct_variant, leave, matching, repeat }
import super.place_lowering.{ binding_of, fact_type, index_place, lower_place }
import super.signature_building.{ arity, declared_with, node, remap_cell_type, text, type_id }
import super.view_tracking.{ static_binding, static_item_name }

fn dispatch(mut state: Lowering, read source: SourceFile, read facts: BodyFacts, read context: Context,
    mut types: nylon_types.TypeStore, id: NodeId): BorrowValue throws Unsupported {
    let item = node(source, id)
    match item.kind {
        NodeKind.Match => { return try matching(mut state, source, facts, context, mut types, id) },
        NodeKind.For => { return try iterate(mut state, source, facts, context, mut types, id) },
        NodeKind.Try => { return try attempt(mut state, source, facts, context, mut types, id) },
        NodeKind.Array | NodeKind.Tuple | NodeKind.Repeat => { return try aggregate(mut state, source, facts, context, mut types, id) },
        NodeKind.Unsafe => {
            if arity(item) != 1usize { throw Unsupported(item.span, 2136u32) }
            return try expression(mut state, source, facts, context, mut types, child(source.syntax, item, 0usize))
        },
        NodeKind.Text => { return try literal(mut state, facts, mut types, id, item.span) },
        NodeKind.Cast => {
            if arity(item) == 0usize { throw Unsupported(item.span, 2141u32) }
            let present(ty) = fact_type(mut types, facts, id) else { throw Unsupported(item.span, 2142u32) }
            let value = try expression(mut state, source, facts, context, mut types, child(source.syntax, item, 0usize))
            var operands = List<BorrowValue>()
            { let copied0 = value; operands.push(copied0) }
            return state.emit(BorrowOp.Cast, ty, ValueAccess.Owned, take operands, none, item.span)
        },
        NodeKind.Index => {
            let place = try index_place(mut state, source, facts, context, mut types, id)
            return try load(mut state, facts, mut types, take place, id, false, item.span)
        },
        NodeKind.None | NodeKind.Present | NodeKind.Success | NodeKind.Failure => {
            let present(found_ty) = fact_type(mut types, facts, id) else { throw Unsupported(item.span, 2153u32) }
            var ty = remap_cell_type(context.cell_remap, mut types, found_ty)
            var operands = List<BorrowValue>()
            if arity(item) == 1usize {
                let value = try expression(mut state, source, facts, context, mut types, child(source.syntax, item, 0usize))
                let vty = value.ty
                if item.kind.is(NodeKind.Present) && types.is_optional(ty) && types.is_product(ty) &&
                    types.product(ty).components.len() == 1usize && types.is_view(vty) &&
                    !types.is_view(types.product(ty).components[0usize]) {
                    var comps = List<TypeId>()
                    comps.push(vty)
                    ty = types.structural(AggregateKind.Optional, take comps)
                }
                operands.push(value)
            }
            let second = item.kind.is(NodeKind.Present) || item.kind.is(NodeKind.Failure)
            return construct_variant(mut state, ty, if second { 1usize } else { 0usize }, take operands, item.span)
        },
        NodeKind.Throw => {
            if arity(item) != 1usize || state.error.is_unknown() { throw Unsupported(item.span, 2163u32) }
            let value = try expression(mut state, source, facts, context, mut types, child(source.syntax, item, 0usize))
            leave(mut state, types, value, true, item.span)
            return BorrowValue(none, TypeId.unknown(), ValueAccess.Owned)
        },
        NodeKind.Closure => {
            if let present(fact) = facts.expression(id), let present(Binding.ClosureConstruct(_)) = fact.binding {
                let ty = fact_type(mut types, facts, id).or(TypeId.unknown())
                var operands = List<BorrowValue>()
                if !ty.is_unknown() && types.is_product(ty) {
                    let taking = declared_with(source, item, Operator.Take)
                    let fcount = types.product(ty).fields.len()
                    for fi in 0usize..fcount {
                        let fname = types.product(ty).fields[fi].name.as_slice().to_vec()
                        let fty = types.product(ty).fields[fi].ty
                        if let present(found_place) = state.lookup(fname) {
                            var captured = found_place.duplicate()
                            let cap_ty = state.place_type(types, captured).or(TypeId.unknown())
                            let op = if types.is_view(fty) {
                                if !cap_ty.is_unknown() && types.is_view(cap_ty) &&
                                    types.view(cap_ty).payload.index == types.view(fty).payload.index {
                                    if taking { BorrowOp.Move } else {
                                        captured.project(Projection.dereference())
                                        if let ParameterMode.Mut = types.view(fty).mode { BorrowOp.ViewMut } else { BorrowOp.ViewRead }
                                    }
                                } else if let ParameterMode.Mut = types.view(fty).mode { BorrowOp.ViewMut } else { BorrowOp.ViewRead }
                            } else if taking || !types.is_copy(fty) { BorrowOp.Move } else { BorrowOp.Load }
                            let val = state.emit(op, fty, ValueAccess.Owned, List<BorrowValue>(), present(take captured), item.span)
                            operands.push(val)
                        } else {
                            let val = state.emit(BorrowOp.Constant, fty, ValueAccess.Owned, List<BorrowValue>(), none, item.span)
                            operands.push(val)
                        }
                    }
                }
                return state.emit(BorrowOp.Construct, ty, ValueAccess.Owned, take operands, none, item.span)
            }
            return try closure(mut state, source, facts, context, mut types, id)
        },
        NodeKind.Coalesce => {
            if arity(item) != 2usize { throw Unsupported(item.span, 2170u32) }
            let value = try expression(mut state, source, facts, context, mut types, child(source.syntax, item, 0usize))
            return try unwrap_or(mut state, source, facts, context, mut types, value, child(source.syntax, item, 1usize), item.span)
        },
        NodeKind.OptionalField => {
            if arity(item) != 2usize { throw Unsupported(item.span, 2171u32) }
            let present(Binding.OptionalMember(operand, owner, member)) = binding_of(facts, id) else { throw Unsupported(item.span, 2172u32) }
            return try optional_member(mut state, source, facts, context, mut types, id, operand, owner, member)
        },
        NodeKind.Capture => {
            if arity(item) != 1usize { throw Unsupported(item.span, 2175u32) }
            let value = try expression(mut state, source, facts, context, mut types, child(source.syntax, item, 0usize))
            let present(ty) = fact_type(mut types, facts, id) else { return value }
            if ty.index == value.ty.index || !types.is_product(ty) || types.product(ty).variants.len() != 2usize { return value }
            if types.is_product(value.ty) && types.product(value.ty).variants.len() == 2usize { return value }
            var operands = List<BorrowValue>()
            { let copied0 = value; operands.push(copied0) }
            return construct_variant(mut state, ty, 0usize, take operands, item.span)
        },
        // Awaiting suspends across the future poll and resumes in a successor block.
        NodeKind.Await => {
            if arity(item) != 1usize { throw Unsupported(item.span, 2186u32) }
            let value = try expression(mut state, source, facts, context, mut types, child(source.syntax, item, 0usize))
            let resumed = state.block()
            state.terminate(BorrowExit.Suspend, present(value), resumed, 0usize, item.span)
            state.enter(resumed)
            let present(ty) = fact_type(mut types, facts, id) else { return value }
            var operands = List<BorrowValue>()
            { let copied0 = value; operands.push(copied0) }
            return state.emit(BorrowOp.Cast, ty, ValueAccess.Owned, take operands, none, item.span)
        },
        // Formatting reads its holes and produces owned text.
        NodeKind.Interpolation => {
            for index in 0usize..arity(item) {
                let piece_id = child(source.syntax, item, index)
                let piece = node(source, piece_id)
                if !piece.kind.is(NodeKind.FormatHole) || arity(piece) == 0usize { continue }
                let hole_expr = child(source.syntax, piece, 0usize)
                let place = try lower_place(mut state, source, facts, context, mut types, hole_expr)
                if let present(pty) = state.place_type(types, place) {
                    let _ = state.emit(BorrowOp.Load, pty, ValueAccess.Owned, List<BorrowValue>(), present(take place), piece.span)
                }
            }
            return try literal(mut state, facts, mut types, id, item.span)
        },
        NodeKind.Block => { return try braces(mut state, source, facts, context, mut types, id) },
        NodeKind.Binding => { return try bind(mut state, source, facts, context, mut types, id) },
        NodeKind.Assign => { return try assign(mut state, source, facts, context, mut types, id) },
        NodeKind.If => { return try branch(mut state, source, facts, context, mut types, id) },
        NodeKind.While | NodeKind.Loop => { return try repeat(mut state, source, facts, context, mut types, id) },
        NodeKind.Call => { return try call(mut state, source, facts, context, mut types, id) },
        NodeKind.Unary => { return try unary(mut state, source, facts, context, mut types, id) },
        NodeKind.Binary => { return try binary(mut state, source, facts, context, mut types, id) },
        NodeKind.Group | NodeKind.DefaultValue => {
            if arity(item) != 1usize { throw Unsupported(item.span, 2219u32) }
            return try expression(mut state, source, facts, context, mut types, child(source.syntax, item, 0usize))
        },
        NodeKind.Unit => { return state.unit(types, item.span) },
        NodeKind.Integer | NodeKind.Floating | NodeKind.Boolean | NodeKind.Character | NodeKind.Byte => {
            return try literal(mut state, facts, mut types, id, item.span)
        },
        NodeKind.NamedArgument => {
            if arity(item) == 2usize {
                return try expression(mut state, source, facts, context, mut types, child(source.syntax, item, 1usize))
            }
            throw Unsupported(item.span, 2230u32)
        },
        NodeKind.Range => {
            for bound in 0usize..arity(item) {
                let _ = try expression(mut state, source, facts, context, mut types, child(source.syntax, item, bound))
            }
            if let present(ty) = fact_type(mut types, facts, id) {
                return state.emit(BorrowOp.Constant, ty, ValueAccess.Owned, List<BorrowValue>(), none, item.span)
            }
            return state.unit(types, item.span)
        },
        NodeKind.Owner => {
            if arity(item) >= 1usize {
                var target = child(source.syntax, item, arity(item) - 1usize)
                let target_node = node(source, target)
                if target_node.kind.is(NodeKind.Arguments) && arity(target_node) >= 1usize {
                    target = child(source.syntax, target_node, 0usize)
                }
                let inner = try expression(mut state, source, facts, context, mut types, target)
                if let present(raw_ty) = fact_type(mut types, facts, id) {
                    let ty = remap_cell_type(context.cell_remap, mut types, raw_ty)
                    if ty.index != inner.ty.index {
                        var operands = List<BorrowValue>()
                        { let copied0 = inner; operands.push(copied0) }
                        return state.emit(BorrowOp.Construct, ty, ValueAccess.Owned, take operands, none, item.span)
                    }
                }
                return inner
            }
            return state.unit(types, item.span)
        },
        NodeKind.Assembly => {
            var operands = List<BorrowValue>()
            let ty = fact_type(mut types, facts, id).or(type_id(DataType.from_scalar(nylon_types.Scalar.Unit)))
            if let success(spec) = take capture frontend.assembly.describe(source, item) {
                for inp in 0usize..spec.inputs.len() {
                    let value = try expression(mut state, source, facts, context, mut types, spec.inputs[inp].0)
                    { let copied0 = value; operands.push(copied0) }
                }
                let asm_ty = ty
                let emitted = state.emit(BorrowOp.Assembly, asm_ty, ValueAccess.Owned, take operands, none, item.span)
                for out_idx in 0usize..spec.outputs.len() {
                    let out_id = spec.outputs[out_idx].0
                    state.exclusive = true
                    let out_place = try lower_place(mut state, source, facts, context, mut types, out_id)
                    state.exclusive = false
                    let fallback_ty = ty
                    let out_ty = state.place_type(types, out_place).or(fallback_ty)
                    let out_val = state.emit(BorrowOp.Constant, out_ty, ValueAccess.Owned, List<BorrowValue>(), none, item.span)
                    state.store(take out_place, out_val, item.span)
                }
                return emitted
            }
            return state.emit(BorrowOp.Assembly, ty, ValueAccess.Owned, take operands, none, item.span)
        },
        NodeKind.GenericApply => {
            if let present(fact) = facts.expression(id), fact.integer.is_present() {
                return try literal(mut state, facts, mut types, id, item.span)
            }
            if let present(binding) = binding_of(facts, id) {
                match binding {
                    Binding.ConstructVariant(ordinal) => {
                        let present(ty) = fact_type(mut types, facts, id) else { throw Unsupported(item.span, 2278u32) }
                        return construct_variant(mut state, ty, ordinal, List<BorrowValue>(), item.span)
                    },
                    Binding.FunctionAddress(_) | Binding.Function(_) | Binding.Constant(_) | Binding.StaticScalar(_) | Binding.StaticAtomic(_) | Binding.EnumVariant(_) | Binding.TypeIdentity(_) | Binding.TypeName(_) => {
                        return try literal(mut state, facts, mut types, id, item.span)
                    },
                    _ => {}
                }
            }
            if let present(ty) = fact_type(mut types, facts, id) {
                return state.emit(BorrowOp.Constant, ty, ValueAccess.Owned, List<BorrowValue>(), none, item.span)
            }
            // A generic function named with explicit arguments (`render<region r>`) is a constant too.
            if arity(item) > 0usize {
                let base_kind = node(source, child(source.syntax, item, 0usize)).kind
                if base_kind.is(NodeKind.Name) || base_kind.is(NodeKind.Field) {
                    return state.emit(BorrowOp.Constant, TypeId.unknown(), ValueAccess.Owned, List<BorrowValue>(), none, item.span)
                }
            }
            throw Unsupported(item.span, 2290u32)
        },
        NodeKind.Name => {
            let name = text(source, item.span)
            if let present(found) = state.lookup(name) {
                return try load(mut state, facts, mut types, found.duplicate(), id, false, item.span)
            }
            if let present(fact) = facts.expression(id), fact.integer.is_present() {
                return try literal(mut state, facts, mut types, id, item.span)
            }
            if let present(binding) = binding_of(facts, id) {
                match binding {
                    Binding.ConstructVariant(ordinal) => {
                        let present(ty) = fact_type(mut types, facts, id) else { throw Unsupported(item.span, 2303u32) }
                        return construct_variant(mut state, ty, ordinal, List<BorrowValue>(), item.span)
                    },
                    Binding.StaticScalar(sid) | Binding.StaticAtomic(sid) => {
                        if let present(ty) = fact_type(mut types, facts, id) {
                            let loc = state.static_local(sid, ty, false, item.span)
                            return state.emit(BorrowOp.Load, ty, ValueAccess.Owned, List<BorrowValue>(), present(Place.of_local(loc)), item.span)
                        }
                        return try literal(mut state, facts, mut types, id, item.span)
                    },
                    Binding.Constant(_) | Binding.ConstantText(_, _) | Binding.StaticArrayView(_) | Binding.ReadOptionalCell(_, _) | Binding.EnumVariant(_) | Binding.AtomicOrder(_) | Binding.TypeIdentity(_) | Binding.TypeName(_) | Binding.CallerLocation(_) | Binding.NullPointer | Binding.DirectCallbackArgument | Binding.DiscardPlace => {
                        return try literal(mut state, facts, mut types, id, item.span)
                    },
                    Binding.FunctionAddress(_) | Binding.Function(_) => {
                        return try literal(mut state, facts, mut types, id, item.span)
                    },
                    _ => {}
                }
            }
            // A name the body does not declare (a capture or a constant the facts only type)
            // holds no loan of this body.
            if let present(ty) = fact_type(mut types, facts, id) {
                return state.emit(BorrowOp.Constant, ty, ValueAccess.Owned, List<BorrowValue>(), none, item.span)
            }
            // An untyped static item holds no loan of this body.
            if static_binding(facts, id) && static_item_name(name.as_slice()) {
                return state.emit(BorrowOp.Constant, TypeId.unknown(), ValueAccess.Owned, List<BorrowValue>(), none, item.span)
            }
            // A type name used as the base of a variant or associated item holds no loan either.
            if !name.is_empty() && name[0usize] >= b'A' && name[0usize] <= b'Z' {
                return state.emit(BorrowOp.Constant, TypeId.unknown(), ValueAccess.Owned, List<BorrowValue>(), none, item.span)
            }
            throw Unsupported(item.span, 2322u32)
        },
        NodeKind.Field => {
            if let present(Binding.SliceLength(_)) = binding_of(facts, id), arity(item) == 2usize {
                let place = try lower_place(mut state, source, facts, context, mut types, child(source.syntax, item, 0usize))
                let present(ty) = fact_type(mut types, facts, id) else { throw Unsupported(item.span, 2327u32) }
                return state.emit(BorrowOp.SliceLength, ty, ValueAccess.Owned, List<BorrowValue>(), present(take place), item.span)
            }
            if let present(fact) = facts.expression(id), fact.integer.is_present() {
                return try literal(mut state, facts, mut types, id, item.span)
            }
            if let present(binding) = binding_of(facts, id) {
                match binding {
                    Binding.ConstructVariant(ordinal) => {
                        let present(ty) = fact_type(mut types, facts, id) else { throw Unsupported(item.span, 2336u32) }
                        return construct_variant(mut state, ty, ordinal, List<BorrowValue>(), item.span)
                    },
                    Binding.StaticScalar(sid) | Binding.StaticAtomic(sid) => {
                        if let present(ty) = fact_type(mut types, facts, id) {
                            let loc = state.static_local(sid, ty, false, item.span)
                            return state.emit(BorrowOp.Load, ty, ValueAccess.Owned, List<BorrowValue>(), present(Place.of_local(loc)), item.span)
                        }
                        return try literal(mut state, facts, mut types, id, item.span)
                    },
                    Binding.Constant(_) | Binding.ConstantText(_, _) | Binding.StaticArrayView(_) | Binding.ReadOptionalCell(_, _) | Binding.EnumVariant(_) | Binding.AtomicOrder(_) | Binding.TypeIdentity(_) | Binding.TypeName(_) | Binding.CallerLocation(_) | Binding.NullPointer | Binding.DirectCallbackArgument | Binding.FunctionAddress(_) | Binding.Function(_) => {
                        return try literal(mut state, facts, mut types, id, item.span)
                    },
                    _ => {}
                }
            }
            let place = try lower_place(mut state, source, facts, context, mut types, id)
            return try load(mut state, facts, mut types, take place, id, false, item.span)
        },
        NodeKind.Return => {
            var value = BorrowValue(none, TypeId.unknown(), ValueAccess.Owned)
            if arity(item) == 0usize { value = state.unit(types, item.span) }
            else { value = try expression(mut state, source, facts, context, mut types, child(source.syntax, item, 0usize)) }
            leave(mut state, types, value, false, item.span)
            return value
        },
        NodeKind.Break | NodeKind.Continue => { return try transfer(mut state, source, facts, context, mut types, id) },
        _ => { throw Unsupported(item.span, 2363u32) }
    }
}

pub parent fn expression(mut state: Lowering, read source: SourceFile, read facts: BodyFacts, read context: Context,
    mut types: nylon_types.TypeStore, id: NodeId): BorrowValue throws Unsupported {
    if state.depth >= DEPTH_LIMIT { throw Unsupported(node(source, id).span, 2369u32) }
    state.depth += 1usize
    let value = try dispatch(mut state, source, facts, context, mut types, id)
    state.depth -= 1usize
    value
}
