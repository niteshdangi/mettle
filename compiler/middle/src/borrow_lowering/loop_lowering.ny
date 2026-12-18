import alloc.vec.List
import nylon_frontend.{ Binding, BodyFacts, SourceFile }
import nylon_ir.borrow_ir.{ BorrowExit, BorrowOp, BorrowValue, Place, Projection, ValueAccess }
import nylon_syntax.{ NodeId, NodeKind }
import nylon_types.{ DataType }
import nylon_types.store.records.{ AggregateKind, ParameterMode, TypeId }
import super.super.{ Operator, child, optional_operator }
import super.{ Context, LoopTargets, Lowering, Unsupported }
import super.builtin_calls.{ name_use_type }
import super.dispatch_lowering.{ expression }
import super.pattern_lowering.{ close_loop, label_text, pattern_bind }
import super.place_lowering.{ binding_of, element_of, fact_type, lower_place, through_views }
import super.signature_building.{ arity, fat_pair, node, text }
import super.view_tracking.{ borrowed_operand, consuming_sequence }

// `for pattern in sequence`: a borrowed sequence stays borrowed for the loop.
pub parent fn iterate(mut state: Lowering, read source: SourceFile, read facts: BodyFacts, read context: Context, mut types: nylon_types.TypeStore, id: NodeId): BorrowValue throws Unsupported {
    let item = node(source, id)
    let name = label_text(source, item)
    let offset = if name.is_empty() { 0usize } else { 1usize }
    if arity(item) != offset + 3usize { throw Unsupported(item.span, 980u32) }
    let pattern = child(source.syntax, item, offset)
    let sequence_id = child(source.syntax, item, offset + 1usize)
    let sequence = node(source, sequence_id)
    let _ = state.open_scope()
    let visible = state.names.len()
    var held: usize? = none
    var element = Place.of_local(0usize)
    var index_type = TypeId.unknown()
    var owned_elements = false
    if sequence.kind.is(NodeKind.Range) {
        for bound in 0usize..arity(sequence) {
            let value = try expression(mut state, source, facts, context, mut types, child(source.syntax, sequence, bound))
            index_type = value.ty
        }
    } else {
        // `for x in take items` consumes the sequence: each element is moved out, owned, not a
        // view of the sequence's storage.
        var consumed: usize? = none
        var place = Place.of_local(0usize)
        let exclusive_seq = (node(source, sequence_id).kind.is(NodeKind.Unary) &&
            (if let present(Operator.Mut) = optional_operator(source, node(source, sequence_id)) { true } else { false })) ||
            !facts.mutable_argument(sequence_id).is_none()
        if consuming_sequence(source, sequence_id) {
            let taken = try expression(mut state, source, facts, context, mut types, sequence_id)
            var taken_type = taken.ty
            if taken_type.is_unknown(), let present(st) = fact_type(mut types, facts, sequence_id) { taken_type = st }
            let slot = state.declare(b"<sequence>".to_vec(), taken_type, true, item.span)
            state.store(Place.of_local(slot), taken, item.span)
            consumed = present(slot)
            place = Place.of_local(slot)
        } else {
            state.exclusive = exclusive_seq
            place = try lower_place(mut state, source, facts, context, mut types, borrowed_operand(source, sequence_id))
            state.exclusive = false
        }
        let ty = try through_views(state, types, mut place, item.span)
        var element_type = element_of(types, ty)
        // A map's loop variable is its bucket (`entry.key`, `entry.value`), not its first type argument:
        // the checker's fact for the pattern names the product each step reads.
        var pattern_type = fact_type(mut types, facts, pattern)
        if pattern_type.is_none() && node(source, pattern).kind.is(NodeKind.Name) {
            let wanted = text(source, node(source, pattern).span)
            pattern_type = name_use_type(source, facts, mut types, child(source.syntax, item, offset + 2usize), wanted.as_slice(), 0u32)
        }
        if !types.is_slice(ty), let present(pt) = pattern_type {
            let payload = if types.is_view(pt) { types.view(pt).payload } else { pt }
            if types.is_product(payload) && !fat_pair(types, payload) && element_type.index != payload.index { element_type = payload }
        }
        if element_type.is_unknown() {
            if let present(Binding.IteratorLoop(next_fn, _) | Binding.IterableLoop(_, next_fn, _)) = binding_of(facts, id),
                next_fn.module_index < context.offsets.len() {
                let sig_idx = context.offsets[next_fn.module_index] + next_fn.index
                if sig_idx < context.signatures.len() {
                    let next_res = context.signatures[sig_idx].result
                    if let present(payload) = types.optional_payload(next_res) {
                        element_type = payload
                    } else if types.is_product(next_res) && !types.product(next_res).components.is_empty() {
                        element_type = types.product(next_res).components[0usize]
                    }
                }
            }
            if element_type.is_unknown(), let present(pt) = fact_type(mut types, facts, pattern) {
                element_type = pt
            }
            // The sequence's own fact names its element even where the lowered place has no type.
            if element_type.is_unknown(), let present(st) = fact_type(mut types, facts, sequence_id) {
                let seen = if types.is_view(st) { types.view(st).payload } else { st }
                element_type = element_of(types, seen)
            }
        }
        // A tracked slice lowered to a `{ data, len }` pair keeps its element in the store's slice table.
        if element_type.is_unknown(), let present((tracked, _)) = types.tracked_slice_of(DataType.Store(ty)) {
            element_type = types.slice_element_type(tracked)
        }
        if element_type.is_unknown() { throw Unsupported(item.span, 1015u32) }
        if let present(slot) = consumed {
            held = present(slot)
            owned_elements = true
            element = Place.of_local(slot)
            element.project(Projection.opaque(element_type))
        } else {
            let view = types.view_type(ty, if exclusive_seq { ParameterMode.Mut } else { ParameterMode.Read })
            let handle = state.emit(if exclusive_seq { BorrowOp.ViewMut } else { BorrowOp.ViewRead }, view,
                ValueAccess.Owned, List<BorrowValue>(), present(place.duplicate()), item.span)
            let slot = state.declare(b"<sequence>".to_vec(), view, false, item.span)
            state.store(Place.of_local(slot), handle, item.span)
            held = present(slot)
            element = Place.of_local(slot)
            element.project(Projection.dereference())
            element.project(Projection.opaque(element_type))
        }
    }
    let header = state.block()
    let body = state.block()
    let done = state.block()
    state.jump(header, item.span)
    state.enter(header)
    // The sequence loan stays live around the back edge.
    if let present(slot) = held {
        let present(view) = state.place_type(types, Place.of_local(slot)) else { throw Unsupported(item.span, 1032u32) }
        let _ = state.emit(BorrowOp.Load, view, ValueAccess.Owned, List<BorrowValue>(), present(Place.of_local(slot)), item.span)
    }
    let more = state.unit(types, item.span)
    state.terminate(BorrowExit.Branch, present(more), body, done, item.span)
    state.enter(body)
    let _ = state.open_scope()
    if owned_elements {
        let element_type = state.place_type(types, element).or(TypeId.unknown())
        let value = state.emit(BorrowOp.Load, element_type, ValueAccess.Owned, List<BorrowValue>(), present(element.duplicate()), item.span)
        let owned = state.declare(b"<element>".to_vec(), element_type, true, item.span)
        state.store(Place.of_local(owned), value, item.span)
        try pattern_bind(mut state, source, mut types, pattern, Place.of_local(owned), ParameterMode.Take)
    } else if held.is_present() {
        try pattern_bind(mut state, source, mut types, pattern, element, ParameterMode.Read)
    } else {
        let binding = text(source, node(source, pattern).span)
        let slot = state.declare(take binding, index_type, false, item.span)
        let value = state.emit(BorrowOp.Constant, index_type, ValueAccess.Owned, List<BorrowValue>(), none, item.span)
        state.store(Place.of_local(slot), value, item.span)
    }
    let depth = state.scopes.len() - 1usize
    state.loops.push(LoopTargets(header, done, depth, take name, List<BorrowValue>(), List<usize>()))
    let _ = try expression(mut state, source, facts, context, mut types, child(source.syntax, item, offset + 2usize))
    state.close_scope(types, item.span)
    state.jump(header, item.span)
    let result = close_loop(mut state, types, done, item.span)
    state.close_scope(types, item.span)
    while state.names.len() > visible { let _ = state.names.pop() }
    result
}

pub parent fn transfer(mut state: Lowering, read source: SourceFile, read facts: BodyFacts, read context: Context, mut types: nylon_types.TypeStore, id: NodeId): BorrowValue throws Unsupported {
    let item = node(source, id)
    let name = label_text(source, item)
    let offset = if name.is_empty() { 0usize } else { 1usize }
    var found: usize? = none
    var position = state.loops.len()
    while position > 0usize && found.is_none() {
        position -= 1usize
        if name.is_empty() || state.loops[position].name.as_slice() == name.as_slice() { found = present(position + 0usize) }
    }
    let present(at) = found else { throw Unsupported(item.span, 1068u32) }
    var value: BorrowValue? = none
    if arity(item) > offset {
        value = present(try expression(mut state, source, facts, context, mut types, child(source.syntax, item, offset)))
    }
    let depth = state.loops[at].depth
    state.exit_to(types, depth, item.span)
    if state.live {
        if let present(carried) = value {
            { let copied0 = carried; state.loops[at].values.push(copied0) }
            { let copied0 = state.current; state.loops[at].blocks.push(copied0) }
        }
        let target = if item.kind.is(NodeKind.Break) { state.loops[at].done } else { state.loops[at].header }
        state.jump(target, item.span)
    }
    BorrowValue(none, TypeId.unknown(), ValueAccess.Owned)
}

pub parent fn aggregate(mut state: Lowering, read source: SourceFile, read facts: BodyFacts, read context: Context, mut types: nylon_types.TypeStore, id: NodeId): BorrowValue throws Unsupported {
    let item = node(source, id)
    var operands = List<BorrowValue>()
    let repeated = item.kind.is(NodeKind.Repeat)
    let count = if repeated { 1usize } else { arity(item) }
    for index in 0usize..count {
        let value = try expression(mut state, source, facts, context, mut types, child(source.syntax, item, index))
        { let copied0 = value; operands.push(copied0) }
    }
    // A tuple spelled only to be matched on, such as `match (self, other)`, has no fact of its
    // own: its type is the tuple of its parts.
    let ty = if let present(found) = fact_type(mut types, facts, id) { found } else if item.kind.is(NodeKind.Array) && !operands.is_empty() && !operands[0usize].ty.is_unknown() {
        // An array literal of untyped parts (`[(1usize, a), (2usize, b)]` in a `for`) is an array of its first part's type.
        var element = List<TypeId>()
        { let copied0 = operands[0usize].ty; element.push(copied0) }
        types.structural(AggregateKind.Array, take element, operands.len() as u32)
    } else {
        if !item.kind.is(NodeKind.Tuple) { throw Unsupported(item.span, 1088u32) }
        var parts = List<TypeId>()
        for index in 0usize..operands.len() {
            if operands[index].ty.is_unknown() { throw Unsupported(item.span, 1088u32) }
            { let copied0 = operands[index].ty; parts.push(copied0) }
        }
        types.structural(AggregateKind.Tuple, take parts)
    }
    // An array spelled where a view is expected (`for x in [a, b]`, a `read [Text]` constant)
    // carries every view its elements hold.
    if !types.is_product(ty) {
        return state.emit(BorrowOp.Cast, ty, ValueAccess.Owned, take operands, none, item.span)
    }
    state.emit(if repeated { BorrowOp.ArrayRepeat } else { BorrowOp.Construct }, ty, ValueAccess.Owned, take operands, none, item.span)
}
