import alloc.vec.List
import nylon_foundation.Span
import nylon_frontend.{ Binding, BodyFacts, SourceFile }
import nylon_frontend as frontend
import nylon_ir.borrow_ir.{ BorrowExit, BorrowOp, BorrowValue, Place, Projection, ValueAccess }
import nylon_syntax.{ NodeId, NodeKind, SyntaxNode }
import nylon_types.store.records.{ ParameterMode, TypeId }
import super.super.{ Operator, child, optional_operator }
import super.{ Context, LoopTargets, Lowering, Unsupported }
import super.dispatch_lowering.{ expression }
import super.operator_lowering.{ merge }
import super.place_lowering.{ binding_of, compare, element_of, fact_type, field_index, literal_value, lower_place, nullable_pointer_variant, pattern_parts, pointer_branch, through_views, variant_branch, variant_index }
import super.program.{ note_type }
import super.signature_building.{ arity, node, text, type_id, view_like }
import super.view_tracking.{ borrowed_operand }

// The sub-patterns of a variant, tuple or product pattern and the places they match.
fn operand_places(read source: SourceFile, read types: nylon_types.TypeStore, id: NodeId, ty: TypeId, read place: Place, mut parts: List<NodeId>, mut paths: List<Place>): Unit throws Unsupported {
    let item = node(source, id)
    if item.kind.is(NodeKind.PatternTuple) {
        for index in 0usize..arity(item) {
            var inner = place.duplicate()
            inner.project(Projection.field(index as u32))
            { let copied0 = child(source.syntax, item, index); parts.push(copied0) }
            paths.push(take inner)
        }
        return
    }
    if item.kind.is(NodeKind.PatternVariant) {
        let (name, first) = pattern_parts(source, id)
        if nullable_pointer_variant(types, ty, name) {
            // `present(p)` on a nullable pointer binds the pointer itself; `none` binds nothing.
            for position in first..arity(item) {
                let sub_id = child(source.syntax, item, position)
                if node(source, sub_id).kind.is(NodeKind.PatternRest) { continue }
                { let copied0 = sub_id; parts.push(copied0) }
                paths.push(place.duplicate())
            }
            return
        }
        let present(variant) = variant_index(types, ty, name) else {
            note_type(b"variant pattern on".as_slice(), types, ty)
            throw Unsupported(item.span, 566u32)
        }
        for position in first..arity(item) {
            let sub_id = child(source.syntax, item, position)
            let sub = node(source, sub_id)
            if sub.kind.is(NodeKind.PatternRest) { continue }
            if sub.kind.is(NodeKind.PatternField) && arity(sub) >= 1usize {
                let name_id = child(source.syntax, sub, 0usize)
                let fname = text(source, node(source, name_id).span)
                var matched_field: u32? = none
                let vfields = read types.product(ty).variants[variant].fields
                for vi in 0usize..vfields.len() {
                    let fidx = vfields[vi] as usize
                    if fidx < types.product(ty).fields.len() && types.product(ty).fields[fidx].name.as_slice() == fname.as_slice() {
                        matched_field = present(vfields[vi])
                        break
                    }
                }
                let present(fslot) = matched_field else { throw Unsupported(sub.span, 583u32) }
                var inner = place.duplicate()
                inner.project(Projection.field(fslot))
                let target = if arity(sub) > 1usize { child(source.syntax, sub, 1usize) } else { name_id }
                { let copied0 = target; parts.push(copied0) }
                paths.push(take inner)
                continue
            }
            let slot = position - first
            if slot >= types.product(ty).variants[variant].fields.len() { throw Unsupported(item.span, 592u32) }
            var inner = place.duplicate()
            inner.project(Projection.field(types.product(ty).variants[variant].fields[slot]))
            { let copied0 = sub_id; parts.push(copied0) }
            paths.push(take inner)
        }
        return
    }
    if item.kind.is(NodeKind.PatternArray) {
        let elem = element_of(types, ty)
        if elem.is_unknown() { throw Unsupported(item.span, 602u32) }
        for index in 0usize..arity(item) {
            let sub_id = child(source.syntax, item, index)
            if node(source, sub_id).kind.is(NodeKind.PatternRest) { continue }
            var inner = place.duplicate()
            inner.project(Projection.opaque(elem))
            { let copied0 = sub_id; parts.push(copied0) }
            paths.push(take inner)
        }
        return
    }
    if !item.kind.is(NodeKind.PatternProduct) { throw Unsupported(item.span, 613u32) }
    for index in 0usize..arity(item) {
        let field_id = child(source.syntax, item, index)
        let field = node(source, field_id)
        if !field.kind.is(NodeKind.PatternField) { continue }
        let name_id = child(source.syntax, field, 0usize)
        let name = text(source, node(source, name_id).span)
        // `Shape.Heap { w, h }` on an enumeration: the fields belong to the named variant.
        var position_found: usize? = field_index(types, ty, name)
        if position_found.is_none() && types.is_product(ty) && !types.product(ty).variants.is_empty() {
            let (variant_name, _) = pattern_parts(source, id)
            if let present(variant) = variant_index(types, ty, variant_name) {
                let vfields = read types.product(ty).variants[variant].fields
                for vi in 0usize..vfields.len() {
                    let fidx = vfields[vi] as usize
                    if fidx < types.product(ty).fields.len() && types.product(ty).fields[fidx].name.as_slice() == name.as_slice() {
                        position_found = present(fidx)
                        break
                    }
                }
            }
        }
        let present(position) = position_found else { throw Unsupported(field.span, 620u32) }
        var inner = place.duplicate()
        inner.project(Projection.field(position as u32))
        let target = if arity(field) > 1usize { child(source.syntax, field, 1usize) } else { name_id }
        { let copied0 = target; parts.push(copied0) }
        paths.push(take inner)
    }
}

// Ends the current block going to `yes` when `matched` matches and to `no` otherwise.
pub parent fn pattern_test(mut state: Lowering, read source: SourceFile, mut types: nylon_types.TypeStore, id: NodeId, read matched: Place, yes: usize, no: usize): Unit throws Unsupported {
    let item = node(source, id)
    if item.kind.is(NodeKind.PatternWildcard) || item.kind.is(NodeKind.PatternRest) {
        state.jump(yes, item.span)
        return
    }
    if item.kind.is(NodeKind.PatternAt) && arity(item) == 2usize {
        return try pattern_test(mut state, source, mut types, child(source.syntax, item, 1usize), matched, yes, no)
    }
    if item.kind.is(NodeKind.PatternOr) {
        for index in 0usize..arity(item) {
            let next = if index + 1usize == arity(item) { no } else { state.block() }
            try pattern_test(mut state, source, mut types, child(source.syntax, item, index), matched, yes, next)
            if next != no { state.enter(next) }
        }
        return
    }
    var place = matched.duplicate()
    let ty = try through_views(state, types, mut place, item.span)
    if item.kind.is(NodeKind.PatternLiteral) || item.kind.is(NodeKind.PatternRange) {
        let value = state.emit(BorrowOp.Load, ty, ValueAccess.Owned, List<BorrowValue>(), present(take place), item.span)
        let first = if item.kind.is(NodeKind.PatternRange) { child(source.syntax, item, 0usize) } else { id }
        let expected = literal_value(mut state, source, ty, first)
        var test = compare(mut state, value, expected, item.span)
        if item.kind.is(NodeKind.PatternRange) {
            let upper = literal_value(mut state, source, ty, child(source.syntax, item, 1usize))
            let below = compare(mut state, value, upper, item.span)
            test = compare(mut state, test, below, item.span)
        }
        state.terminate(BorrowExit.Branch, present(test), yes, no, item.span)
        return
    }
    if item.kind.is(NodeKind.Name) {
        let name = text(source, item.span)
        if nullable_pointer_variant(types, ty, name) {
            pointer_branch(mut state, place, ty, yes, no, item.span)
            return
        }
        if let present(variant) = variant_index(types, ty, name) {
            variant_branch(mut state, place, variant, yes, no, item.span)
        } else { state.jump(yes, item.span) }
        return
    }
    var parts = List<NodeId>()
    var paths = List<Place>()
    try operand_places(source, types, id, ty, place, mut parts, mut paths)
    if item.kind.is(NodeKind.PatternVariant) {
        let (name, _) = pattern_parts(source, id)
        let payload = if parts.is_empty() { yes } else { state.block() }
        if nullable_pointer_variant(types, ty, name) {
            pointer_branch(mut state, place, ty, payload, no, item.span)
        } else {
            let present(variant) = variant_index(types, ty, name) else { throw Unsupported(item.span, 674u32) }
            variant_branch(mut state, place, variant, payload, no, item.span)
        }
        if parts.is_empty() { return }
        state.enter(payload)
    }
    for index in 0usize..parts.len() {
        let next = if index + 1usize == parts.len() { yes } else { state.block() }
        try pattern_test(mut state, source, mut types, parts[index], paths[index], next, no)
        if next != yes { state.enter(next) }
    }
    if parts.is_empty() { state.jump(yes, item.span) }
}

// Binds one name to a matched place: by value, or as a view of it.
fn bind_name(mut state: Lowering, mut types: nylon_types.TypeStore, take name: List<u8>, take place: Place, mode: ParameterMode, span: Span): Unit throws Unsupported {
    let present(ty) = state.place_type(types, place) else { throw Unsupported(span, 690u32) }
    // A shared view is copied out as is (`present(name)` on a `(read OsStr from self)?`), so the
    // name holds the view's own loans, not a loan of the place that stores it.
    let shared_view = types.is_view(ty) && (if let ParameterMode.Read = types.view(ty).mode { true } else { false })
    // An unsized payload stored in place (an optional view `(read OsStr from self)?` keeps the
    // OsStr view as its payload) is that view itself, copied out like any shared view.
    let stored_view = !types.is_sized(ty, List<TypeId>().as_slice()) && !place.fields.is_empty() &&
        !place.fields[place.fields.len() - 1usize].is_dereference()
    let copies = types.is_copy(ty) || shared_view || stored_view
    let taking = if let ParameterMode.Take = mode { true } else { false }
    var held = if stored_view && !shared_view { types.view_type(ty, ParameterMode.Read) } else { ty }
    var op = BorrowOp.Load
    if !copies {
        if taking { op = BorrowOp.Move }
        else {
            let exclusive = if let ParameterMode.Mut = mode { true } else { false }
            held = types.view_type(ty, if exclusive { ParameterMode.Mut } else { ParameterMode.Read })
            op = if exclusive { BorrowOp.ViewMut } else { BorrowOp.ViewRead }
        }
    }
    let value = state.emit(op, held, ValueAccess.Owned, List<BorrowValue>(), present(take place), span)
    var existing: usize? = none
    if let present(mark) = state.reuse_from {
        for index in mark..state.names.len() {
            if state.names[index].name.as_slice() == name.as_slice() { existing = present(state.names[index].local_id + 0usize) }
        }
    }
    var slot = 0usize
    if let present(found) = existing {
        slot = found
        let _ = state.emit(BorrowOp.Declare, TypeId.unknown(), ValueAccess.Owned, List<BorrowValue>(), present(Place.of_local(found)), span)
    } else { slot = state.declare(take name, held, false, span) }
    state.store(Place.of_local(slot), value, span)
}

fn binds_names(read source: SourceFile, id: NodeId): bool {
    let item = node(source, id)
    if item.kind.is(NodeKind.Name) || item.kind.is(NodeKind.PatternAt) || item.kind.is(NodeKind.PatternProduct) { return true }
    var first = 0usize
    if item.kind.is(NodeKind.PatternVariant) {
        let (_, operands) = pattern_parts(source, id)
        first = operands
    }
    for index in first..arity(item) {
        if binds_names(source, child(source.syntax, item, index)) { return true }
    }
    false
}

pub parent fn pattern_bind(mut state: Lowering, read source: SourceFile, mut types: nylon_types.TypeStore, id: NodeId, read matched: Place, mode: ParameterMode): Unit throws Unsupported {
    let item = node(source, id)
    if item.kind.is(NodeKind.PatternWildcard) || item.kind.is(NodeKind.PatternRest) || item.kind.is(NodeKind.PatternLiteral) || item.kind.is(NodeKind.PatternRange) { return }
    if item.kind.is(NodeKind.PatternOr) {
        if !binds_names(source, id) { return }
        let done = state.block()
        let mark = state.names.len()
        let outer = state.reuse_from
        for index in 0usize..arity(item) {
            let selected = state.block()
            let next = state.block()
            let alternative = child(source.syntax, item, index)
            try pattern_test(mut state, source, mut types, alternative, matched, selected, next)
            state.enter(selected)
            if index != 0usize { state.reuse_from = present(mark + 0usize) }
            try pattern_bind(mut state, source, mut types, alternative, matched, mode)
            state.reuse_from = outer
            state.jump(done, item.span)
            state.enter(next)
        }
        state.terminate(BorrowExit.Unreachable, none, 0usize, 0usize, item.span)
        state.enter(done)
        return
    }
    if item.kind.is(NodeKind.PatternAt) && arity(item) == 2usize {
        let name = text(source, node(source, child(source.syntax, item, 0usize)).span)
        try bind_name(mut state, mut types, take name, matched.duplicate(), ParameterMode.Read, item.span)
        return try pattern_bind(mut state, source, mut types, child(source.syntax, item, 1usize), matched, mode)
    }
    var place = matched.duplicate()
    let ty = try through_views(state, types, mut place, item.span)
    if item.kind.is(NodeKind.Name) {
        let name = text(source, item.span)
        if variant_index(types, ty, name).is_present() { return }
        return try bind_name(mut state, mut types, take name, matched.duplicate(), mode, item.span)
    }
    var parts = List<NodeId>()
    var paths = List<Place>()
    try operand_places(source, types, id, ty, place, mut parts, mut paths)
    for index in 0usize..parts.len() {
        try pattern_bind(mut state, source, mut types, parts[index], paths[index], mode)
    }
}

// Each condition of a chain must hold; bindings stay visible on the `yes` path.
pub parent fn condition_chain(mut state: Lowering, read source: SourceFile, read facts: BodyFacts, read context: Context, mut types: nylon_types.TypeStore, id: NodeId, yes: usize, no: usize): Unit throws Unsupported {
    let item = node(source, id)
    if item.kind.is(NodeKind.Conditions) {
        for index in 0usize..arity(item) {
            if !state.live { return }
            let next = if index + 1usize == arity(item) { yes } else { state.block() }
            try condition_chain(mut state, source, facts, context, mut types, child(source.syntax, item, index), next, no)
            if next != yes { state.enter(next) }
        }
        return
    }
    if item.kind.is(NodeKind.Condition) {
        if arity(item) != 2usize { throw Unsupported(item.span, 789u32) }
        let pattern = child(source.syntax, item, 0usize)
        let place = try lower_place(mut state, source, facts, context, mut types, child(source.syntax, item, 1usize))
        let matched = state.block()
        try pattern_test(mut state, source, mut types, pattern, place, matched, no)
        state.enter(matched)
        try pattern_bind(mut state, source, mut types, pattern, place, ParameterMode.Read)
        state.jump(yes, item.span)
        return
    }
    let tested = try expression(mut state, source, facts, context, mut types, id)
    state.terminate(BorrowExit.Branch, present(tested), yes, no, item.span)
}

pub parent fn matching(mut state: Lowering, read source: SourceFile, read facts: BodyFacts, read context: Context, mut types: nylon_types.TypeStore, id: NodeId): BorrowValue throws Unsupported {
    let item = node(source, id)
    let subject_id = child(source.syntax, item, 0usize)
    var spelled = optional_operator(source, item)
    if spelled.is_none() && node(source, subject_id).kind.is(NodeKind.Unary) {
        spelled = optional_operator(source, node(source, subject_id))
    }
    let mode = match spelled {
        present(Operator.Take) => ParameterMode.Take,
        present(Operator.Mut) => ParameterMode.Mut,
        _ => ParameterMode.Read
    }
    let taking = if let ParameterMode.Take = mode { true } else { false }
    var subject = Place.of_local(0usize)
    // A match on an optional cell (`match unsafe { read *cell.get() }`) reads the cell's payload
    // through a view of the cell: `present(state)` binds that view, which borrows the cell itself.
    if !taking, let present(Binding.ReadOptionalCell(storage, payload)) = binding_of(facts, subject_id) {
        let payload_ty = type_id(types.product_data(payload))
        let view_ty = types.view_type(payload_ty, ParameterMode.Read)
        var cell = Place.of_local(0usize)
        match storage {
            frontend.CellSource.Parameter(index) => {
                if index >= state.function.parameters { throw Unsupported(item.span, 568u32) }
                cell = Place.of_local(index)
                if let present(found) = state.place_type(types, cell), types.is_view(found) { cell.project(Projection.dereference()) }
            },
            frontend.CellSource.Static(_) => {
                cell = Place.of_local(state.unchecked_local(context.literal_static + 1usize, payload_ty, item.span))
            }
        }
        let value = state.emit(BorrowOp.ViewRead, view_ty, ValueAccess.Owned, List<BorrowValue>(), present(take cell), item.span)
        let held = state.declare(b"<cell>".to_vec(), view_ty, true, item.span)
        state.store(Place.of_local(held), value, item.span)
        subject = Place.of_local(held)
    } else if taking {
        let value = try expression(mut state, source, facts, context, mut types, subject_id)
        let held = state.declare(b"<subject>".to_vec(), value.ty, true, item.span)
        state.store(Place.of_local(held), value, item.span)
        subject = Place.of_local(held)
    } else {
        state.exclusive = if let ParameterMode.Mut = mode { true } else { false }
        subject = try lower_place(mut state, source, facts, context, mut types, borrowed_operand(source, subject_id))
        state.exclusive = false
    }
    let done = state.block()
    var values = List<BorrowValue>()
    var blocks = List<usize>()
    var result = TypeId.unknown()
    for arm_index in 1usize..arity(item) {
        let arm_id = child(source.syntax, item, arm_index)
        let arm = node(source, arm_id)
        if arity(arm) < 2usize { throw Unsupported(arm.span, 827u32) }
        let pattern = child(source.syntax, arm, 0usize)
        let matched = state.block()
        let next = state.block()
        try pattern_test(mut state, source, mut types, pattern, subject, matched, next)
        state.enter(matched)
        let _ = state.open_scope()
        let visible = state.names.len()
        let guarded = arity(arm) == 3usize
        try pattern_bind(mut state, source, mut types, pattern, subject, if guarded && taking { ParameterMode.Read } else { mode })
        if guarded {
            let guard = node(source, child(source.syntax, arm, 1usize))
            let tested = try expression(mut state, source, facts, context, mut types, child(source.syntax, guard, 0usize))
            let accepted = state.block()
            let rejected = state.block()
            state.terminate(BorrowExit.Branch, present(tested), accepted, rejected, arm.span)
            state.enter(rejected)
            let scope = state.scope()
            state.scope_exit(types, scope, arm.span)
            state.jump(next, arm.span)
            state.enter(accepted)
            if taking { try pattern_bind(mut state, source, mut types, pattern, subject, mode) }
        }
        let value = try expression(mut state, source, facts, context, mut types, child(source.syntax, arm, arity(arm) - 1usize))
        state.close_scope(types, arm.span)
        while state.names.len() > visible { let _ = state.names.pop() }
        if state.live {
            if result.is_unknown() || types.contains_views(value.ty, true) || view_like(types, value.ty) ||
                (!types.contains_views(result, true) && !view_like(types, result)) {
                result = value.ty
            }
            { let copied0 = value; values.push(copied0) }
            { let copied0 = state.current; blocks.push(copied0) }
            state.jump(done, arm.span)
        }
        state.enter(next)
    }
    state.terminate(BorrowExit.Unreachable, none, 0usize, 0usize, item.span)
    state.enter(done)
    if values.is_empty() {
        state.terminate(BorrowExit.Unreachable, none, 0usize, 0usize, item.span)
        return BorrowValue(none, result, ValueAccess.Owned)
    }
    merge(mut state, result, take values, take blocks, item.span)
}

pub parent fn construct_variant(mut state: Lowering, ty: TypeId, variant: usize, take operands: List<BorrowValue>, span: Span): BorrowValue {
    let value = state.emit(BorrowOp.VariantConstruct, ty, ValueAccess.Owned, take operands, none, span)
    if state.live {
        let at = state.last()
        state.function.blocks[state.current].instructions[at].number = variant as i64
    }
    value
}

// Leaves the function, wrapping the value when the function throws.
pub parent fn leave(mut state: Lowering, read types: nylon_types.TypeStore, value: BorrowValue, failed: bool, span: Span, result_at: Span? = none): Unit {
    var result = value
    if !state.error.is_unknown() {
        var operands = List<BorrowValue>()
        { let copied0 = value; operands.push(copied0) }
        let outcome = state.function.result
        result = construct_variant(mut state, outcome, if failed { 1usize } else { 0usize }, take operands, span)
    }
    state.exit_to(types, 0usize, span)
    state.terminate(BorrowExit.Return, present(result), 0usize, 0usize, result_at.or(span))
}

pub parent fn attempt(mut state: Lowering, read source: SourceFile, read facts: BodyFacts, read context: Context, mut types: nylon_types.TypeStore, id: NodeId): BorrowValue throws Unsupported {
    let item = node(source, id)
    if arity(item) != 1usize || state.error.is_unknown() { throw Unsupported(item.span, 894u32) }
    let outcome = try expression(mut state, source, facts, context, mut types, child(source.syntax, item, 0usize))
    // A call already typed by its success value (an optional `T?` looks like a two-way product too).
    if !types.is_outcome(outcome.ty), let present(expected) = fact_type(mut types, facts, id), expected.index == outcome.ty.index {
        return outcome
    }
    if !types.is_product(outcome.ty) || types.product(outcome.ty).variants.len() != 2usize {
        if let present(expected) = fact_type(mut types, facts, id), expected.index == outcome.ty.index {
            return outcome
        }
        throw Unsupported(item.span, 900u32)
    }
    let held = state.declare(b"<outcome>".to_vec(), outcome.ty, true, item.span)
    state.store(Place.of_local(held), outcome, item.span)
    let failed = state.block()
    let passed = state.block()
    let place = Place.of_local(held)
    variant_branch(mut state, place, 1usize, failed, passed, item.span)
    state.enter(failed)
    var thrown = Place.of_local(held)
    thrown.project(Projection.field(2u32))
    let present(error_type) = state.place_type(types, thrown) else {
        note_type(b"try on outcome".as_slice(), types, outcome.ty)
        throw Unsupported(item.span, 911u32)
    }
    let error = state.emit(BorrowOp.Move, error_type, ValueAccess.Owned, List<BorrowValue>(), present(take thrown), item.span)
    leave(mut state, types, error, true, item.span)
    state.enter(passed)
    var success_place = Place.of_local(held)
    success_place.project(Projection.field(1u32))
    let present(ok) = state.place_type(types, success_place) else { throw Unsupported(item.span, 917u32) }
    state.emit(BorrowOp.Move, ok, ValueAccess.Owned, List<BorrowValue>(), present(take success_place), item.span)
}

pub parent fn label_text(read source: SourceFile, item: SyntaxNode): List<u8> {
    if arity(item) == 0usize { return List<u8>() }
    let first = node(source, child(source.syntax, item, 0usize))
    if !first.kind.is(NodeKind.Label) || arity(first) == 0usize { return List<u8>() }
    text(source, node(source, child(source.syntax, first, 0usize)).span)
}

pub parent fn close_loop(mut state: Lowering, read types: nylon_types.TypeStore, done: usize, span: Span): BorrowValue {
    let present(targets) = state.loops.pop() else { return state.unit(types, span) }
    state.enter(done)
    var values = List<BorrowValue>()
    var blocks = List<usize>()
    var result = TypeId.unknown()
    for index in 0usize..targets.values.len() {
        let value = targets.values[index]
        result = value.ty
        { let copied0 = value; values.push(copied0) }
        { let copied0 = targets.blocks[index]; blocks.push(copied0) }
    }
    if values.is_empty() { return state.unit(types, span) }
    merge(mut state, result, take values, take blocks, span)
}

pub parent fn repeat(mut state: Lowering, read source: SourceFile, read facts: BodyFacts, read context: Context, mut types: nylon_types.TypeStore, id: NodeId): BorrowValue throws Unsupported {
    let item = node(source, id)
    let conditional = item.kind.is(NodeKind.While)
    let name = label_text(source, item)
    let offset = if name.is_empty() { 0usize } else { 1usize }
    if arity(item) != offset + (if conditional { 2usize } else { 1usize }) { throw Unsupported(item.span, 949u32) }
    let header = state.block()
    let body = state.block()
    let done = state.block()
    state.jump(header, item.span)
    state.enter(header)
    let _ = state.open_scope()
    let visible = state.names.len()
    // The loop's targets are in place before its condition: a labeled `continue` or `break` may
    // sit inside the condition block (`label l: while { ... continue label l ... } { }`).
    let depth = state.scopes.len() - 1usize
    state.loops.push(LoopTargets(header, done, depth, take name, List<BorrowValue>(), List<usize>()))
    if conditional {
        let failed = state.block()
        try condition_chain(mut state, source, facts, context, mut types, child(source.syntax, item, offset), body, failed)
        state.enter(failed)
        let scope = state.scope()
        state.scope_exit(types, scope, item.span)
        state.jump(done, item.span)
    } else { state.jump(body, item.span) }
    state.enter(body)
    let _ = try expression(mut state, source, facts, context, mut types, child(source.syntax, item, offset + (if conditional { 1usize } else { 0usize })))
    state.close_scope(types, item.span)
    while state.names.len() > visible { let _ = state.names.pop() }
    state.jump(header, item.span)
    close_loop(mut state, types, done, item.span)
}
