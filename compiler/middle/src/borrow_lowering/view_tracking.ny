import alloc.vec.List
import nylon_frontend.{ Binding, BodyFacts, SourceFile }
import nylon_ir.borrow_ir.{ BorrowOp, BorrowValue, Place, Projection, ValueAccess }
import nylon_ir.borrow_views.{ static_view }
import nylon_syntax.{ NodeId, NodeKind }
import nylon_types.{ DataType }
import nylon_types.store.records.{ AggregateKind, ParameterMode, TypeId }
import super.super.{ Operator, child, optional_operator }
import super.{ Context, Lowering, Unsupported }
import super.dispatch_lowering.{ expression }
import super.loop_lowering.{ aggregate }
import super.place_lowering.{ binding_of, fact_type, lower_place }
import super.signature_building.{ arity, fat_pair, lowered_view, node, reference, seen_type }

// The operand under `read`, `mut` and parentheses.
// Whether every view `ty` holds is spelled with the static region (a diagnostic's
// `read Text from static` message, also on an outcome's error side): such a value carries no
// loan of any input.
pub parent fn static_views_only(read types: nylon_types.TypeStore, ty: TypeId): bool {
    !lowered_view(types, ty, 0u32) && view_reach(types, ty, 0u32, false) == 1u32
}

// 0: holds no view; 1: holds only static views; 2: holds a view of some other region.
// As in the seed, a declared product or enum with no region or type parameters holds only
// static erased values (`Heap<any CoreError>` in `io.Error`); its views must still say `static`.
fn view_reach(read types: nylon_types.TypeStore, ty: TypeId, depth: u32, declared: bool): u32 {
    var seen = List<TypeId>()
    var seen_declared = List<TypeId>()
    view_reach_in(types, ty, depth, declared, mut seen, mut seen_declared)
}

// A type already reached under the same `declared` answers 0 here: its views were counted where first
// reached, and the overall answer is the largest found anywhere.
fn view_reach_in(read types: nylon_types.TypeStore, ty: TypeId, depth: u32, declared: bool,
    mut seen: List<TypeId>, mut seen_declared: List<TypeId>): u32 {
    if ty.is_unknown() || !types.contains(ty) { return 0u32 }
    if types.is_view(ty) { return if static_view(types, ty) { 1u32 } else { 2u32 } }
    if types.is_erased(ty) {
        return if static_view(types, ty) || (declared && types.erased(ty).bound.is_unspecified()) { 1u32 } else { 2u32 }
    }
    if depth > 64u32 { return 2u32 }
    if declared { if seen_type(mut seen_declared, ty) { return 0u32 } } else if seen_type(mut seen, ty) { return 0u32 }
    if types.is_slice(ty) { return view_reach_in(types, types.slice(ty).element, depth + 1u32, declared, mut seen, mut seen_declared) }
    if !types.is_product(ty) { return 0u32 }
    var reach = 0u32
    let aggregate = read types.product(ty)
    let nominal = (if let AggregateKind.Product = aggregate.kind { true } else if let AggregateKind.Enumeration = aggregate.kind { true } else { false })
    let inner_declared = declared || (nominal && aggregate.region_arguments.is_empty() && aggregate.region_origin.is_unknown() &&
        aggregate.generic_arguments.is_empty())
    for index in 0usize..aggregate.fields.len() {
        let inner = view_reach_in(types, aggregate.fields[index].ty, depth + 1u32, inner_declared, mut seen, mut seen_declared)
        if inner > reach { reach = inner }
    }
    for index in 0usize..aggregate.components.len() {
        let inner = view_reach_in(types, aggregate.components[index], depth + 1u32, declared, mut seen, mut seen_declared)
        if inner > reach { reach = inner }
    }
    for index in 0usize..aggregate.generic_arguments.len() {
        let inner = view_reach_in(types, aggregate.generic_arguments[index], depth + 1u32, declared, mut seen, mut seen_declared)
        if inner > reach { reach = inner }
    }
    reach
}

// Whether a loop's sequence is spelled `take items` (through groups).
pub parent fn consuming_sequence(read source: SourceFile, start: NodeId): bool {
    var id = start
    loop {
        let item = node(source, id)
        if arity(item) != 1usize { return false }
        if item.kind.is(NodeKind.Group) { id = child(source.syntax, item, 0usize); continue }
        return item.kind.is(NodeKind.Unary) && (if let present(Operator.Take) = optional_operator(source, item) { true } else { false })
    }
}

// A static item the facts leave unbound, or bind only as a static cell passed by reference
// (`stream_state(STDIN_STATE, ...)`).
pub parent fn static_binding(read facts: BodyFacts, id: NodeId): bool {
    let present(binding) = binding_of(facts, id) else { return true }
    match binding {
        Binding.OptionalCellArgument(_, _) | Binding.ReadOptionalCell(_, _) | Binding.ReplaceOptionalCell(_, _) => true,
        _ => false
    }
}

// Whether `name` is spelled as a static item (upper case, digits and underscores).
pub parent fn static_item_name(read name: [u8]): bool {
    if name.len() < 2usize || name[0usize] < b'A' || name[0usize] > b'Z' { return false }
    for index in 0usize..name.len() {
        let b = name[index]
        if !((b >= b'A' && b <= b'Z') || (b >= b'0' && b <= b'9') || b == b'_') { return false }
    }
    true
}

pub parent fn borrowed_operand(read source: SourceFile, start: NodeId): NodeId {
    var id = start
    loop {
        let item = node(source, id)
        if arity(item) != 1usize { return id }
        if item.kind.is(NodeKind.Group) || item.kind.is(NodeKind.Unsafe) {
            id = child(source.syntax, item, 0usize)
            continue
        }
        // `unsafe { read *p }` borrows what its one expression names.
        if item.kind.is(NodeKind.Block) {
            let only = child(source.syntax, item, 0usize)
            if node(source, only).semicolon { return id }
            id = only
            continue
        }
        if !item.kind.is(NodeKind.Unary) { return id }
        let spelled = optional_operator(source, item)
        if let present(Operator.Read | Operator.Mut) = spelled {} else { return id }
        id = child(source.syntax, item, 0usize)
    }
}

pub parent fn argument(mut state: Lowering, read source: SourceFile, read facts: BodyFacts, read context: Context,
    mut types: nylon_types.TypeStore, id: NodeId, expected: TypeId, mode: ParameterMode, reserved: bool): BorrowValue throws Unsupported {
    let span = node(source, id).span
    // A view in its lowered form (`<slice_u8>`, `<text>`, `ptr<read [u8]>`) passed by read
    // (or returned from a call) passes that view on as is: borrowing the local/temporary
    // holding it would tie the callee's result to this frame.
    if reference(mode), let present(found) = fact_type(mut types, facts, id) {
        let is_read = if let ParameterMode.Read = mode { true } else { false }
        let is_byte_ptr = types.byte_slice_pointer_of(DataType.Store(found)).is_present()
        if (fat_pair(types, found) && (is_read || node(source, id).kind.is(NodeKind.Call))) ||
            (is_byte_ptr && (is_read || found.index != expected.index)) {
            return try expression(mut state, source, facts, context, mut types, id)
        }
    }
    if reference(mode) {
        state.exclusive = if let ParameterMode.Mut = mode { true } else { false }
        var place = try lower_place(mut state, source, facts, context, mut types, borrowed_operand(source, id))
        state.exclusive = false
        var present_type = state.place_type(types, place)
        // A local holding a lowered read view (`<slice_u8>`, `<text>`, `ptr<read [u8]>`) whose
        // expression fact was typed as a view still passes that view directly rather than
        // borrowing the local slot holding it.
        if let present(current) = present_type {
            let is_read = if let ParameterMode.Read = mode { true } else { false }
            let is_byte_ptr = types.byte_slice_pointer_of(DataType.Store(current)).is_present()
            if (fat_pair(types, current) && is_read) ||
                (is_byte_ptr && (is_read || current.index != expected.index)) {
                return state.emit(BorrowOp.Load, current, ValueAccess.Owned, List<BorrowValue>(), present(take place), span)
            }
        }
        // An implicit product method borrows the pointee, not the binding holding a raw pointer.
        if let present(current) = present_type, types.is_pointer(current) {
            let pointee = if types.is_view(expected) { types.view(expected).payload } else { expected }
            if types.pointer(current).payload.same(pointee), types.product_of(DataType.Store(pointee)).is_present() {
                let _ = state.emit(BorrowOp.Load, current, ValueAccess.Owned, List<BorrowValue>(), present(take place), span)
                let slot = state.declare(b"<raw>".to_vec(), current, false, span)
                place = Place.of_local(slot)
                place.project(Projection.dereference())
                present_type = present(pointee)
            }
        }
        // Passing a reference through reborrows what it refers to.
        if let present(current) = present_type, current.index != expected.index, types.is_view(current) {
            place.project(Projection.dereference())
            present_type = present(types.view(current).payload)
        } else if let present(current) = present_type, current.index == expected.index, types.is_view(current) {
            if let ParameterMode.Read = mode {
                return state.emit(BorrowOp.Load, current, ValueAccess.Owned, List<BorrowValue>(), present(take place), span)
            }
            place.project(Projection.dereference())
            return state.emit(BorrowOp.ViewMut, current, ValueAccess.Owned, List<BorrowValue>(), present(take place), span)
        }
        let op = if let ParameterMode.Read = mode { BorrowOp.BorrowRead } else if reserved { BorrowOp.ReserveMut } else { BorrowOp.BorrowMut }
        let access = if let ParameterMode.Read = mode { ValueAccess.Read } else { ValueAccess.Mut }
        let ty = present_type.or(expected)
        return state.emit(op, ty, access, List<BorrowValue>(), present(take place), span)
    }
    // A plain place passed where a view is declared is borrowed implicitly.
    if types.is_view(expected) {
        let actual = fact_type(mut types, facts, id)
        let is_view = if let present(found) = actual { types.is_view(found) } else { false }
        if !is_view && node(source, id).kind.is(NodeKind.Name) {
            var place = try lower_place(mut state, source, facts, context, mut types, id)
            let held = state.place_type(types, place)
            let already = if let present(found) = held { types.is_view(found) } else { false }
            if !already {
                let exclusive = if let ParameterMode.Mut = types.view(expected).mode { true } else { false }
                return state.emit(if exclusive { BorrowOp.ViewMut } else { BorrowOp.ViewRead }, expected,
                    ValueAccess.Owned, List<BorrowValue>(), present(take place), span)
            }
        }
    }
    try expression(mut state, source, facts, context, mut types, id)
}
