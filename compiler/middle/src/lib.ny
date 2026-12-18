import alloc.hash_map.{ Map, Set }
import alloc.vec.{ List, with_capacity }
import core.text.Text
import nylon_foundation.{ Diagnostics, Span }
import nylon_frontend.{ AsyncKind, Binding, BodyFacts, CheckedModule, Expression, IntegerMethod, ModuleLink, MutArgument, SourceFile, SourceModule, source_file }
import nylon_frontend as frontend
import nylon_ir.{ ArrayArgument, Assembly, Arithmetic, Bitwise, Block, Comparison, Edge, ExtOp, Function, FunctionId, Instruction,
    Enumeration, InvalidIr, Module, Operation, OwnedRoot, Product, Program, Shift, StaticArray, StaticId, StaticStorage,
    Terminator, VariantFields, VerifiedProgram, verify }
import nylon_syntax.{ Kind, NodeId, NodeKind, Parsed, SyntaxNode, byte_string, text_literal }
import nylon_types.{ AssemblyRegister, CopyPayload, DataType, EffectPayload, EnumId, EnumRepresentation, FieldType, InlineHint, OutcomeType, Pointee, PointerAccess, ProductId, Scalar, ScalarArray, SliceBacking, SliceElement, TypeId, TypeIdentity }


module initialization;
module patterns;
module match_arms;
module coroutine;
module coercions;
module intrinsics;
module expressions;
module control_flow;
module places;
module values;
module borrow_lowering;
module unions;

import initialization.verify_initialization;
import coercions.{ callee_param_names, coerce_call_arg, coerce_value_to };
import intrinsics.{ lower_bytes_eq, lower_pointer_method, lower_ptr_intrinsic, schedule_ptr_intrinsic };
import expressions.{ evaluate, schedule_erasure };
import control_flow.{ lower_if_guard, lower_if_optional, lower_for_start, lower_for_array,
    lower_for_windows, lower_loop_body, lower_while_single, lower_while_clause, lower_while_guard, lower_transfer };
import borrow_lowering.{ enrich_async_coro_fields, lower_borrow_program, lower_borrow_program_with_reused, restore_async_coro_fields };
import nylon_ir.borrow_effects.FunctionEffects;
import nylon_ir.borrow_loans.{ check_program, check_program_with_summaries };
import nylon_ir.borrow_check.LoanViolation;
import values.{ lower_aggregate_work, lower_assignment, lower_binary, lower_call, lower_value_work };
import unions.{ is_union, union_backing };
import places.lower_place_work;
import places.storage_place;
import coroutine.{ AsyncState, CoroutinePlan, init_async_entry, lower_async_constructor, lower_await, plan_coroutine_product };
import match_arms.{ lower_match, optional_cell_address, optional_cell_pointer };
import patterns.{ dispatch_pattern, field_data_type, lower_nested_pattern, lower_pattern_test,
    lower_pattern_work, lower_tuple_pattern, nested_miss_edge,
    pattern_alternative, pattern_count, split_owned_product };
pub copy enum LoweringError { Inconsistent(Span), Unsupported(Span), Invalid(InvalidIr), Uninitialized(Span), DelayedBinding(Span, bool), Borrow(Span, LoanViolation), BorrowGap(Span) }

pub fn borrow_message(violation: LoanViolation): read Text from static {
    match violation {
        LoanViolation.EscapingStore => "cannot store a view of local storage into caller-owned storage",
        LoanViolation.EscapingResult => "returned view escapes local storage or its declared input sources",
        LoanViolation.ReservationNotActivated => "receiver reservation was not activated on every incoming path",
        LoanViolation.InvalidActivation => "invalid receiver reservation activation",
        LoanViolation.ExclusiveConflict => "access or storage conflicts with a live exclusive loan",
        LoanViolation.ReadConflict => "access or storage conflicts with a live read loan",
        LoanViolation.Limit => "borrow analysis limit exceeded"
    }
}

fn child(read parsed: Parsed, parent: SyntaxNode, index: usize): NodeId {
    parsed.children[parent.children.begin as usize + index]
}

copy type Value { slot: usize; value_type: DataType; root: usize? }

fn owns_value(read checked: List<CheckedModule>, read types: nylon_types.TypeStore, ty: DataType): bool {
    if let present(id) = types.product_of(ty) {
        let p = read checked[id.module_index].products[id.index]
        return !p.copyable && !(p.layout.is_none() && p.fields.len() == 1usize)
    }
    if let present(id) = types.enumeration_of(ty) {
        return !checked[id.module_index].enumerations[id.index].copyable
    }
    if types.callable_of(ty).is_present() || types.erased_of(ty).is_present() ||
        types.read_byte_product_of(ty).is_present() || types.optional_cell_of(ty).is_present() ||
        types.is_raw_byte_pointer(ty) || types.array_of(ty).is_present() ||
        types.text_backing_of(ty).is_present() || types.mutable_bytes_of(ty).is_present() ||
        types.tracked_slice_of(ty).is_present() || types.exclusive_byte_descriptor_of(ty).is_present() {
        return false
    }
    if let present(payload) = types.optional_payload_of(ty) {
        return owns_value(checked, types, types.copy_value_type(payload))
    }
    if let present(outcome) = types.outcome_of(ty) {
        return owns_value(checked, types, types.effect_value_type(outcome.ok)) || owns_value(checked, types, types.effect_value_type(outcome.err))
    }
    if let present((id, _)) = types.region_product_of(ty) {
        let p = read checked[id.module_index].products[id.index]
        return !p.copyable && !(p.layout.is_none() && p.fields.len() == 1usize)
    }
    let id = ty.id()
    !checked.is_empty() && types.contains(id) && types.needs_drop(id)
}

internal fn store_builtin_scalar(id: TypeId): Scalar? {
    if id.same(TypeId.i32()) { return present(Scalar.I32) }
    if id.same(TypeId.bool()) { return present(Scalar.Bool) }
    if id.same(TypeId.unit()) { return present(Scalar.Unit) }
    if id.same(TypeId.never()) { return present(Scalar.Never) }
    if id.same(TypeId.char()) { return present(Scalar.Char) }
    if id.same(TypeId.u8()) { return present(Scalar.U8) }
    if id.same(TypeId.i8()) { return present(Scalar.I8) }
    if id.same(TypeId.i16()) { return present(Scalar.I16) }
    if id.same(TypeId.i64()) { return present(Scalar.I64) }
    if id.same(TypeId.i128()) { return present(Scalar.I128) }
    if id.same(TypeId.isize()) { return present(Scalar.Isize) }
    if id.same(TypeId.u16()) { return present(Scalar.U16) }
    if id.same(TypeId.u32()) { return present(Scalar.U32) }
    if id.same(TypeId.u64()) { return present(Scalar.U64) }
    if id.same(TypeId.u128()) { return present(Scalar.U128) }
    if id.same(TypeId.usize()) { return present(Scalar.Usize) }
    if id.same(TypeId.f32()) { return present(Scalar.F32) }
    if id.same(TypeId.f64()) { return present(Scalar.F64) }
    none
}

internal fn store_backing_array(size: u64, align: u64): ScalarArray {
    if size == 0u64 { return ScalarArray(Scalar.U8, 1usize) }
    if align >= 16u64 { return ScalarArray(Scalar.U128, ((size + 15u64) / 16u64) as usize) }
    if align >= 8u64 { return ScalarArray(Scalar.U64, ((size + 7u64) / 8u64) as usize) }
    if align >= 4u64 { return ScalarArray(Scalar.U32, ((size + 3u64) / 4u64) as usize) }
    if align >= 2u64 { return ScalarArray(Scalar.U16, ((size + 1u64) / 2u64) as usize) }
    ScalarArray(Scalar.U8, size as usize)
}

internal fn emit_zero_array_place<region r>(mut builder: Builder<region r>, arr: ScalarArray, span: Span): Value throws LoweringError {
    builder.emit(Operation.Integer(arr.element, 0u128), arr.element, span)
    let zero = try builder.pop_value(span)
    let arr_ty = builder.types.array_data(arr)
    builder.emit_value(Operation.RepeatArray(arr, zero.slot), arr_ty, span)
    let rep = try builder.pop_value(span)
    builder.emit_value(Operation.LocalStorage(arr_ty, rep.slot), builder.types.place(Pointee.Array(arr), PointerAccess.Mut), span)
    try builder.pop_value(span)
}

internal fn spill_store_value<region r>(mut builder: Builder<region r>, read checked: List<CheckedModule>, value: Value, span: Span): (Value, u64) throws LoweringError {
    let DataType.Store(id) = value.value_type else { throw LoweringError.Inconsistent(span) }
    if checked.is_empty() || !builder.types.contains(id) { throw LoweringError.Inconsistent(span) }
    let present(lay) = nylon_types.store.layout.object_layout(builder.types, id) else { throw LoweringError.Unsupported(span) }
    let arr = store_backing_array(lay.size, lay.alignment)
    let place = try emit_zero_array_place(mut builder, arr, span)
    if lay.size > 0u64 {
        builder.emit(Operation.Ext(ExtOp.make(6u8, value.value_type, place.slot, value.slot, 0usize, 2u8)), Scalar.Unit, span)
        let _ = try builder.pop_value(span)
    }
    (place, lay.size)
}

internal fn address_value<region r>(mut builder: Builder<region r>, read checked: List<CheckedModule>, value: Value, span: Span): Value throws LoweringError {
    if builder.types.stored_type(value.value_type).is_present() { return value }
    if builder.types.product_of(value.value_type).is_none() && builder.types.enumeration_of(value.value_type).is_none() &&
        builder.types.byte_slice_pointer_of(value.value_type).is_none() && builder.types.read_atomic_of(value.value_type).is_none() &&
        !builder.types.is_ordering(value.value_type) && builder.types.callable_of(value.value_type).is_none() &&
        builder.types.erased_of(value.value_type).is_none() && builder.types.read_byte_product_of(value.value_type).is_none() &&
        builder.types.optional_cell_of(value.value_type).is_none() && !builder.types.is_raw_byte_pointer(value.value_type) &&
        builder.types.array_of(value.value_type).is_none() && builder.types.optional_payload_of(value.value_type).is_none() &&
        builder.types.outcome_of(value.value_type).is_none() &&
        builder.types.text_backing_of(value.value_type).is_none() && builder.types.mutable_bytes_of(value.value_type).is_none() &&
        builder.types.tracked_slice_of(value.value_type).is_none() && builder.types.region_product_of(value.value_type).is_none() &&
        builder.types.exclusive_byte_descriptor_of(value.value_type).is_none(),
        let DataType.Store(id) = value.value_type {
        let (place, _) = try spill_store_value(mut builder, checked, value, span)
        let ptr_ty = builder.types.ensure_thin_pointer(nylon_types.ThinPointer(nylon_types.PointerAccess.Mut, Pointee.Store(id)))
        builder.emit_value(Operation.Ext(ExtOp.make(3u8, ptr_ty, place.slot)), ptr_ty, span)
        return try builder.pop_value(span)
    }
    try builder.address(value, span)
    try builder.pop_value(span)
}

extend Value {
    fn scalar(span: Span): Scalar throws LoweringError {
        let present(scalar) = self.value_type.scalar() else { throw LoweringError.Inconsistent(span) }
        scalar
    }
}

// The borrowed view a branch yields: its own fact's view, or that of a block's tail.
fn branch_view(read types: nylon_types.TypeStore, read parsed: Parsed, read expressions: BodyFacts, start: NodeId): DataType? {
    var node = start
    loop {
        if let present(fact) = expressions.expression(node) {
            if let present(view) = fact.view { return present(view) }
            // `optional.or_panic()` on an optional borrow yields the borrow.
            if let present(Binding.OptionalUnwrap(source_id)) = fact.binding,
                let present(source_fact) = expressions.expression(source_id),
                let present(CopyPayload.ReadProduct(product)) = source_fact.optional {
                return present(types.place(Pointee.Product(product), PointerAccess.Read))
            }
        }
        let item = parsed.nodes[node.index as usize]
        if !item.kind.is(NodeKind.Block) || item.children.begin == item.children.end { return none }
        node = parsed.children[(item.children.end - 1u32) as usize]
    }
}

fn value_type(mut types: nylon_types.TypeStore, fact: Expression): DataType? {
    if fact.view.is_present() { fact.view }
    else if let present(id) = fact.product { present(types.product_data(id)) }
    else if let present(id) = fact.enumeration { present(types.enumeration_data(id)) }
    else if let present(callable) = fact.callable { present(types.callable_data(callable)) }
    else if let present(pointer) = fact.pointer { present(types.ensure_thin_pointer(pointer)) }
    else if let present(outcome) = fact.outcome { present(types.outcome_data(outcome)) }
    else if let present(payload) = fact.optional { present(types.optional_data(payload)) }
    else if let present(scalar) = fact.scalar { present(DataType.from_scalar(scalar)) }
    else { none }
}

copy type LocalValue { id: usize; value: Value }
copy type LoopFrame {
    id: u32
    header: usize
    exit: usize?
    locals: usize
    pending: usize
    value_exit: bool
    loop_state: usize
    advance: usize?
    first_root: usize
}
type PendingBlock {
    parameters: List<DataType>
    instructions: List<Instruction>
    terminator: Terminator?
    span: Span
    locals: List<LocalEvent>
    pending_roots: List<(usize, Value)>
    result_root: Value?
}

copy enum LocalEvent {
    Read(usize, Span), Move(usize), Initialize(usize),
    Declare(usize, bool), Assign(usize, Span)
}
pub copy type SortTargets {
    pub ins_swap: usize
    pub ins_next: usize
    pub quick_need: usize
    pub sym_pop: usize
    pub bs_lt: usize
    pub bs_ge: usize
}

copy enum Work {
    ClosureParameter(usize, Span),
    // Erase the value just lowered for an argument (see frontend ErasedArgument).
    Erase(NodeId, Span), EvaluateDirect(NodeId),
    // After `*` on a scalar view (a call returning `read S from self`): load the viewed scalar.
    LoadView(Span),
    Evaluate(NodeId), Binary(NodeId), Negate(Span), Complement(Span), Cast(NodeId), Call(NodeId, usize), Chain(NodeId, u32),
    // `-x` or `!x` on a product: call its Neg or Not overload on the operand just lowered.
    UnaryOperator(FunctionId, Span),
    // `a op= b` on a product: call its compound-assignment overload with the place of `a` and the value of `b`.
    CompoundOperator(FunctionId, Span),
    CallWithArrays(NodeId, bool), StackSlice(NodeId, NodeId), FormatRecipe(NodeId), ByteArrayView(u32, bool, ProductId?, Span),
    ByteSliceReborrow(u32, usize, bool, ProductId?, Span),
    PointerMethod(NodeId), PtrIntrinsic(NodeId), ListIndex(ProductId, NodeId, NodeId, bool, Span), ToVec(FunctionId, NodeId, Span), IntegerMethod(IntegerMethod, Span), IntegerBigEndianBytes(Span),
    SelectIf(NodeId), SelectIfOptional(NodeId, usize?), SelectOptionalOr(NodeId, Span), OptionalMember(nylon_types.ProductId, usize, Span), SelectMatch(NodeId), EnterReadArm(usize, usize), TestPattern(NodeId), SelectShort(NodeId, bool), SelectChain(NodeId, u32),
    IfClause(NodeId, NodeId, u32, u32, usize, usize?, usize), IfGuard(NodeId, NodeId, u32, u32, usize, usize?, usize),
    GuardBranch(NodeId, usize, usize?, usize, Span, usize, usize?, (nylon_types.EnumId, usize, usize, NodeId, u32)?),
    LoopBody(NodeId, NodeId?), LoopEnd(Span), Transfer(NodeId),
    WhileClause(NodeId, u32, u32), WhileGuard(NodeId, u32, u32), WhileSingle(NodeId, NodeId),
    ForStart(NodeId, NodeId), ForArray(NodeId, NodeId), ForWindows(NodeId), ForStep(Span, bool), ContinueLoop(Span),
    CopyOptional(usize, Span, bool), ListEnd(bool, Span),
    Bind(NodeId), Assign(NodeId), Assembly(NodeId), Project(NodeId), SliceLength(Span, bool), SliceIndex(Span, bool),
    PartitionPoint(NodeId, usize, ProductId?, Span), PartitionStep(usize, usize, usize, usize, Span),
    ArrayTryFrom(ProductId, TypeId, usize, Span),
    SortSlice(NodeId, usize, Pointee, bool, bool, bool, Scalar?, Span), SortKeyFirst(NodeId, usize, Pointee, usize, usize, usize, usize, Span),
    SortFinishCompare(Pointee, bool, usize, usize, usize, usize, Span),
    SortCacheStart(NodeId, usize, Pointee, Scalar, usize, usize, Span),
    SortCacheKey(Scalar, usize, usize, usize, Span),
    SortStableCached(usize, Scalar, usize, SortTargets, Span),
    SortStableKeyFirst(NodeId, usize, Pointee, usize, usize, SortTargets, Span),
    SortStableFinish(bool, usize, usize, SortTargets, Span),
    RetainCollection(NodeId, usize, Pointee, bool, bool, Span),
    RetainStep(Pointee, bool, usize, usize, usize, Span),
    ResizeWith(NodeId, ProductId, Pointee, FunctionId, Span),
    ResizeGrowStep(ProductId, FunctionId, usize, usize, usize, Span),
    StaticArrayIndex(NodeId, usize), StaticArrayView(usize, Span), ArrayLiteral(NodeId), ArrayIndex(NodeId, bool), Return(Span), LeaveScope(usize, Span), LeaveScopeKeep(usize),
    SliceRange(bool, bool, bool, bool, Span),
    BytePointer(NodeId),
    Borrow(MutArgument, Span, bool), BorrowTemporary(Span), Raise(Span), UnwrapOutcome(Span), Await(NodeId),
    ConstructOutcome(OutcomeType, bool, Span), BindPayload(usize, Span), BindOwnedPayload(usize?, usize, Span),
    StageArmPayloads(usize), LoadStagedPayload(usize),
    BindTuplePattern(NodeId), BindOwnedTuplePattern(NodeId, usize),
    BindNestedPattern(NodeId, usize?, usize?, usize, NodeId?),
    ConstructPresent(CopyPayload, Span), BlackBox(NodeId),
    Unit(Span), Boolean(bool, Span), Discard(Span), DropRoot(usize, Span), ForgetRoot(usize, Span), Enter(usize), Jump(usize), MoveLocal(usize)
}

type Builder<region r> {
    blocks: List<PendingBlock>
    current: usize
    values: List<Value>
    locals: List<LocalValue>
    local_indices: List<usize?>
    work: List<Work>
    loops: List<LoopFrame>
    error_exit: usize?
    owned: List<OwnedRoot>
    split_targets: Set<usize>
    split_locals: Map<usize, (usize, usize, usize)>
    field_tracks: Map<usize, (usize, usize)>
    declared_locals: Set<usize>
    next_track_slot: usize
    has_field_events: bool
    format_roots: List<usize>
    cell_products: Set<(usize, usize)>
    async_state: AsyncState?
    // Block shared by failing calls when owned roots exist, with its error type.
    // It is filled in once lowering ends, so it drops every root of the function;
    // live flags make drops of roots that are not initialized no-ops.
    failure_cleanup: usize?
    failure_error: DataType
    // The compilation's TypeStore, mutable while lowering.
    types: mut nylon_types.TypeStore from r
}

extend<region r> Builder<region r> {
    mut fn add_block(take parameters: List<DataType>, span: Span): usize {
        let index = self.blocks.len()
        self.blocks.push(PendingBlock(take parameters, List<Instruction>(), none, span, List<LocalEvent>(), List<(usize, Value)>(), none))
        index
    }

    mut fn continuation(tail: DataType?, span: Span, owned_tail: bool = false,
        take leading: List<DataType> = List<DataType>()): usize {
        var parameters = take leading
        parameters.reserve_exact(parameters.len() + self.locals.len() + self.values.len() +
            (if tail.is_present() { 1usize } else { 0usize }))
        for binding in self.locals.as_slice() {
            if binding.value.root.is_none() { parameters.push(binding.value.value_type) }
        }
        var pending_roots = List<(usize, Value)>()
        for position in 0usize..self.values.len() {
            let value = self.values[position]
            if value.root.is_present() { pending_roots.push((position, value)) }
            else { parameters.push(value.value_type) }
        }
        let result_root = if let present(ty) = tail {
            if owned_tail { present(self.new_root(ty)) } else { parameters.push(ty); none }
        } else { none }
        let block = self.add_block(take parameters, span)
        self.blocks[block].pending_roots = take pending_roots
        self.blocks[block].result_root = result_root
        block
    }

    mut fn enter(index: usize, prefix: usize = 0usize): Unit {
        self.current = index
        self.values.clear()
        var slot = prefix
        for position in 0usize..self.locals.len() {
            if self.locals[position].value.root.is_none() {
                self.locals[position].value.slot = slot
                slot += 1usize
            }
        }
        let parameters = read self.blocks[index].parameters
        for (position, value) in self.blocks[index].pending_roots.as_slice() {
            while self.values.len() < position {
                self.values.push(Value(slot, parameters[slot], none))
                slot += 1usize
            }
            self.values.push(value)
        }
        for position in slot..parameters.len() { self.values.push(Value(position, parameters[position], none)) }
        if let present(value) = self.blocks[index].result_root { self.values.push(value) }
        for position in 0usize..prefix { self.values.push(Value(position, parameters[position], none)) }
    }

    fn local_position(id: usize, span: Span): usize throws LoweringError {
        if id >= self.local_indices.len() { throw LoweringError.Inconsistent(span) }
        let present(position) = self.local_indices[id] else { throw LoweringError.Inconsistent(span) }
        position
    }

    fn split_local(id: usize): usize? {
        if let present(parts) = self.split_locals.get(id), let present(position) = self.local_indices[parts.0],
            position < self.locals.len() && self.locals[position].id == parts.0 {
            return present(parts.0)
        }
        none
    }

    mut fn bind_raw(id: usize, value: Value, span: Span, tracks_initialization: bool): Unit throws LoweringError {
        if id >= self.local_indices.len() || self.local_indices[id].is_present() {
            throw LoweringError.Inconsistent(span)
        }
        self.local_indices[id] = present(self.locals.len())
        self.locals.push(LocalValue(id, value))
        if tracks_initialization { self.blocks[self.current].locals.push(LocalEvent.Initialize(id)) }
    }

    mut fn bind(read expressions: BodyFacts, id: usize, value: Value, span: Span, tracked_parameter: bool = false): Unit throws LoweringError {
        try self.bind_raw(id, value, span, true)
    }

    mut fn track_temporary(value: Value): Unit {
        self.locals.push(LocalValue(usize.MAX, value))
    }

    mut fn bind_maybe_split(read expressions: BodyFacts, read checked: List<CheckedModule>, id: usize, value: Value, span: Span,
        tracked_parameter: bool = false): Unit throws LoweringError {
        if self.split_targets.contains(id), let present(product) = self.types.product_of(value.value_type), let present(source_root) = value.root {
            let _ = try self.bind_split_product(checked, id, product, source_root, span)
            return
        }
        try self.bind(expressions, id, value, span, tracked_parameter)
    }

    mut fn bind_split_product(read checked: List<CheckedModule>, id: usize, product: ProductId,
        source_root: usize, span: Span): usize throws LoweringError {
        let parts = try split_owned_product(mut self, checked, product, source_root, span, true)
        let base = self.local_indices.len()
        self.local_indices.resize(base + parts.len(), none)
        let stored_base = base
        let _ = self.split_locals.insert(id, (stored_base, source_root, parts.len()))
        var index = parts.len()
        while index > 0usize {
            index -= 1usize
            try self.bind_raw(base + index, parts[index], span, true)
        }
        base
    }

    mut fn leave_scope(size: usize, span: Span, reachable: bool): Unit {
        while self.locals.len() > size {
            let binding = self.locals.pop().or_panic()
            if binding.id < self.local_indices.len() { self.local_indices[binding.id] = none }
            let _ = self.field_tracks.remove(binding.id)
            let _ = self.declared_locals.remove(binding.id)
            // A `read` binding can share its owner's root; leaving the binding's scope must not drop the owner.
            var aliased = false
            if let present(root) = binding.value.root {
                for outer in self.locals.as_slice() {
                    if let present(other) = outer.value.root, other == root { aliased = true; break }
                }
            }
            if reachable && !aliased { self.drop_value(binding.value, span) }
        }
    }

    mut fn register_field_tracks(slot: usize, count: usize): usize {
        let base = self.next_track_slot
        self.next_track_slot += count
        let _ = self.field_tracks.insert(slot, (base, count))
        self.has_field_events = true
        base
    }

    mut fn emit_field_event_read(slot: usize, member: usize, span: Span): Unit {
        if let present(info) = self.field_tracks.get(slot) {
            let (base, count) = *info
            if member < count {
                self.blocks[self.current].locals.push(LocalEvent.Read(base + member, span))
                self.has_field_events = true
            }
        }
    }

    mut fn emit_field_event_assign(slot: usize, member: usize, span: Span): Unit {
        if let present(info) = self.field_tracks.get(slot) {
            let (base, count) = *info
            if member < count {
                self.blocks[self.current].locals.push(LocalEvent.Assign(base + member, span))
                self.has_field_events = true
            }
        }
    }

    mut fn emit_field_event_move(slot: usize, member: usize, span: Span): Unit {
        if let present(info) = self.field_tracks.get(slot) {
            let (base, count) = *info
            if member < count {
                self.blocks[self.current].locals.push(LocalEvent.Read(base + member, span))
                self.blocks[self.current].locals.push(LocalEvent.Move(base + member))
                self.has_field_events = true
            }
        }
    }

    mut fn emit_whole_read(slot: usize, span: Span): Unit {
        if let present(info) = self.field_tracks.get(slot) {
            let (base, count) = *info
            for m in 0usize..count {
                self.blocks[self.current].locals.push(LocalEvent.Read(base + m, span))
            }
            self.has_field_events = true
        }
    }

    mut fn emit_whole_assign(slot: usize, span: Span): Unit {
        if let present(info) = self.field_tracks.get(slot) {
            let (base, count) = *info
            for m in 0usize..count {
                self.blocks[self.current].locals.push(LocalEvent.Assign(base + m, span))
            }
            self.has_field_events = true
        }
    }

    mut fn emit(take operation: Operation, scalar: Scalar, span: Span): Unit {
        self.emit_value(take operation, DataType.from_scalar(scalar), span)
    }

    mut fn emit_value(take operation: Operation, value_type: DataType, span: Span): Unit {
        let block = mut self.blocks[self.current]
        let slot = block.parameters.len() + block.instructions.len()
        block.instructions.push(Instruction(take operation, span))
        self.values.push(Value(slot, value_type, none))
    }

    mut fn new_root(ty: DataType, parameter: usize? = none): Value {
        let owned_ty = if let present(id) = self.types.mut_product_place(ty) { self.types.product_data(id) } else { ty }
        let root = self.owned.len()
        self.owned.push(OwnedRoot(owned_ty, parameter))
        Value(0usize, owned_ty, present(root))
    }

    mut fn protect(ty: DataType, span: Span): Unit throws LoweringError {
        let raw = try self.pop_value(span)
        let root = self.new_root(ty)
        let present(index) = root.root else { throw LoweringError.Inconsistent(span) }
        self.blocks[self.current].instructions.push(Instruction(Operation.InitOwned(index, raw.slot), span))
        self.values.push(root)
    }

    // An owned outcome must sit in an owned root before a switch can move its payload out.
    mut fn root_owned_outcome(value: Value, owned: bool, span: Span): Value throws LoweringError {
        if value.root.is_present() || !owned || self.types.outcome_of(value.value_type).is_none() { return value }
        let ty = value.value_type
        self.values.push(value)
        try self.protect(ty, span)
        try self.pop_value(span)
    }

    mut fn take_value(value: Value, span: Span): Value throws LoweringError {
        if let present(root) = value.root {
            self.emit_value(Operation.MoveOwned(root), value.value_type, span)
            try self.pop_value(span)
        } else { value }
    }

    mut fn consume_local(id: usize, span: Span): Value throws LoweringError {
        if let present(base) = self.split_local(id) {
            // Every predecessor must have restored every moved component.
            let present(info) = self.split_locals.get(id) else { throw LoweringError.Inconsistent(span) }
            let (_, original, count) = *info
            let ty = self.owned[original].value_type
            let product = if let present(p) = self.types.product_of(ty) { p }
                else if let present((p, _)) = self.types.region_product_of(ty) { p }
                else { throw LoweringError.Inconsistent(span) }
            var fields = with_capacity<usize>(count)
            for member in 0usize..count {
                let part = try self.consume_component(base + member, span)
                let raw = try self.take_value(part, span)
                fields.push(raw.slot)
            }
            self.emit_value(Operation.Construct(product, take fields), ty, span)
            try self.protect(ty, span)
            return try self.pop_value(span)
        }
        try self.consume_component(id, span)
    }

    mut fn consume_component(id: usize, span: Span): Value throws LoweringError {
        let position = try self.local_position(id, span)
        let owner = self.locals[position].value
        self.blocks[self.current].locals.push(LocalEvent.Read(id, span))
        self.blocks[self.current].locals.push(LocalEvent.Move(id))
        owner
    }

    mut fn take_product_field(read checked: List<CheckedModule>, slot: usize, member: usize, span: Span): Value throws LoweringError {
        if let present(base) = self.split_local(slot) { return try self.consume_local(base + member, span) }
        let owner = try self.consume_local(slot, span)
        let product = if let present(p) = self.types.product_of(owner.value_type) { p }
            else if let present((p, _)) = self.types.region_product_of(owner.value_type) { p }
            else { throw LoweringError.Inconsistent(span) }
        let present(source) = owner.root else { throw LoweringError.Inconsistent(span) }
        let base = try self.bind_split_product(checked, slot, product, source, span)
        try self.consume_local(base + member, span)
    }

    mut fn drop_value(value: Value, span: Span): Unit {
        if let present(root) = value.root {
            self.blocks[self.current].instructions.push(Instruction(Operation.DropOwned(root), span))
        }
    }

    mut fn finish(value: Value, raised: bool, span: Span): Unit throws LoweringError {
        if let present(coro) = self.async_state.as_view() {
            let coro_id = coro.coro_id
            let poll_enum = coro.poll_enum
            let body_error = coro.body_error
            let body_result = coro.body_result
            self.drop_roots(0usize, span, value.root)
            self.emit_value(Operation.Parameter(0usize), self.types.place(Pointee.Product(coro_id), PointerAccess.Mut), span)
            let self_param = try self.pop_value(span)
            self.emit_value(Operation.ProjectStorage(coro_id, 0usize, self_param.slot), self.types.place(Pointee.Scalar(Scalar.I32), PointerAccess.Mut), span)
            let state_ptr = try self.pop_value(span)
            self.emit(Operation.Integer(Scalar.I32, 0xfffffffeu128), Scalar.I32, span)
            let done_code = try self.pop_value(span)
            try self.store(state_ptr, done_code, span)
            let output = try self.take_value(value, span)
            let payload_slot = if let present(err_ty) = body_error {
                let present(ok_payload) = self.types.effect_payload(body_result) else { throw LoweringError.Inconsistent(span) }
                let err_payload = if err_ty.is_scalar(Scalar.Never) { EffectPayload.Value(CopyPayload.Scalar(Scalar.Unit)) }
                    else if let present(payload) = self.types.effect_payload(err_ty) { payload } else { throw LoweringError.Inconsistent(span) }
                let outcome = OutcomeType(ok_payload, err_payload)
                let outcome_ty = self.types.outcome_data(outcome)
                self.emit_value(Operation.ConstructOutcome(outcome, raised, output.slot), outcome_ty, span)
                (try self.pop_value(span)).slot
            } else { output.slot }
            self.emit_value(Operation.ConstructVariant(poll_enum, 0usize, alloc.vec.from_array([payload_slot])),
                self.types.enumeration_data(poll_enum), span)
            let ready = try self.pop_value(span)
            self.close(Terminator.Return(ready.slot))
            return
        }
        self.drop_roots(0usize, span, value.root)
        let output = try self.take_value(value, span)
        self.close(if raised { Terminator.Raise(output.slot) } else { Terminator.Return(output.slot) })
    }

    mut fn finish_result(product: ProductId?, span: Span): Unit throws LoweringError {
        let value = try self.pop_value(span)
        if let present(id) = product {
            if value.value_type.is(self.types.place(Pointee.Product(id), PointerAccess.Mut)) {
                try self.finish(value, false, span)
                return
            }
            self.drop_roots(0usize, span, none)
            self.emit_value(Operation.FinishResult, self.types.place(Pointee.Product(id), PointerAccess.Mut), span)
            let result = try self.pop_value(span)
            self.close(Terminator.Return(result.slot))
        } else { try self.finish(value, false, span) }
    }

    mut fn read_value(value: Value, span: Span, writable: bool = false): Value throws LoweringError {
        if let present(root) = value.root {
            let projected = if let present((product, _)) = self.types.region_product_of(value.value_type) {
                present(if writable { self.types.place(Pointee.Product(product), PointerAccess.Mut) } else { self.types.place(Pointee.Product(product), PointerAccess.Read) })
            } else if writable { self.types.as_place(value.value_type) } else { self.types.as_read_place(value.value_type) }
            let place = if let present(p) = projected { p }
                else if self.types.product_of(value.value_type).is_present() || self.types.enumeration_of(value.value_type).is_present() ||
                    self.types.callable_of(value.value_type).is_present() || self.types.erased_of(value.value_type).is_present() ||
                    self.types.read_byte_product_of(value.value_type).is_present() || self.types.optional_cell_of(value.value_type).is_present() ||
                    self.types.is_raw_byte_pointer(value.value_type) || self.types.text_backing_of(value.value_type).is_present() ||
                    self.types.mutable_bytes_of(value.value_type).is_present() || self.types.tracked_slice_of(value.value_type).is_present() ||
                    self.types.exclusive_byte_descriptor_of(value.value_type).is_present() {
                    throw LoweringError.Unsupported(span)
                } else { value.value_type }
            self.emit_value(Operation.BorrowOwned(root, writable), place, span)
            try self.pop_value(span)
        } else { value }
    }

    mut fn borrow_owned_optional(value: Value, span: Span): Unit throws LoweringError {
        if let present((_, acc)) = self.types.optional_cell_of(value.value_type), let PointerAccess.Mut = acc {
            self.values.push(value)
            return
        }
        let present(root) = value.root else { throw LoweringError.Inconsistent(span) }
        let present(CopyPayload.Product(payload)) = self.types.optional_payload_of(value.value_type) else { throw LoweringError.Inconsistent(span) }
        self.emit_value(Operation.BorrowOwned(root, false), value.value_type, span)
        let address = try self.pop_value(span)
        let view = self.types.optional_cell(payload, PointerAccess.Mut)
        self.emit_value(Operation.Ext(ExtOp.make(3u8, view, address.slot)), view, span)
    }

    mut fn pop_value(span: Span): Value throws LoweringError {
        let present(value) = self.values.pop() else { throw LoweringError.Inconsistent(span) }
        value
    }

    mut fn load(value: Value, span: Span): Value throws LoweringError {
        if let present(stored) = self.types.stored_type(value.value_type) {
            self.emit_value(Operation.LoadStorage(value.slot), stored, span)
            try self.pop_value(span)
        } else { value }
    }

    mut fn address(value: Value, span: Span): Unit throws LoweringError {
        if let present((id, _)) = self.types.region_product_of(value.value_type) {
            self.emit_value(Operation.LocalStorage(self.types.product_data(id), value.slot), self.types.place(Pointee.Product(id), PointerAccess.Mut), span)
            return
        }
        let present(place) = self.types.as_place(value.value_type) else { throw LoweringError.Inconsistent(span) }
        self.emit_value(Operation.LocalStorage(value.value_type, value.slot), place, span)
    }

    mut fn store(place: Value, value: Value, span: Span): Unit throws LoweringError {
        let raw = try self.take_value(value, span)
        self.emit(Operation.StoreStorage(place.slot, raw.slot), Scalar.Unit, span)
        let _ = try self.pop_value(span)
    }

    fn edge(index: usize): Edge {
        var arguments = with_capacity<usize>(self.locals.len() + self.values.len())
        for binding in self.locals.as_slice() {
            if binding.value.root.is_none() { arguments.push(binding.value.slot) }
        }
        for value in self.values.as_slice() {
            if value.root.is_none() { arguments.push(value.slot) }
        }
        Edge(index, take arguments)
    }

    fn loop_edge(index: usize, frame: LoopFrame, pending: usize, result: usize?, span: Span): Edge throws LoweringError {
        if self.locals.len() < frame.locals || self.values.len() < pending {
            throw LoweringError.Inconsistent(span)
        }
        var arguments = with_capacity<usize>(frame.locals + pending +
            (if result.is_present() { 1usize } else { 0usize }))
        for position in 0usize..frame.locals {
            if self.locals[position].value.root.is_none() { arguments.push(self.locals[position].value.slot) }
        }
        for position in 0usize..pending {
            if self.values[position].root.is_none() { arguments.push(self.values[position].slot) }
        }
        if let present(slot) = result { arguments.push(slot) }
        Edge(index, take arguments)
    }

    mut fn close(take terminator: Terminator): Unit {
        self.blocks[self.current].terminator = present(take terminator)
    }

    mut fn borrow_default(value: Value, id: nylon_types.ProductId, copyable: bool, span: Span): Unit throws LoweringError {
        if copyable {
            try self.address(value, span)
        } else {
            let root = self.owned.len()
            self.owned.push(OwnedRoot(self.types.product_data(id), none))
            self.blocks[self.current].instructions.push(Instruction(Operation.InitOwned(root, value.slot), span))
            self.emit_value(Operation.BorrowOwned(root, false), self.types.place(Pointee.Product(id), PointerAccess.Read), span)
        }
    }

    mut fn drop_roots(first: usize, span: Span, except: usize? = none): Unit {
        var root = self.owned.len()
        while root > first {
            root -= 1usize
            if except != present(root) {
                self.blocks[self.current].instructions.push(Instruction(Operation.DropOwned(root), span))
            }
        }
    }

    mut fn invoke(target: nylon_ir.InvokeTarget, take arguments: List<usize>, result: DataType?, error: DataType,
        span: Span, first_default: usize? = none, owned_result: bool = false, owned_error: bool = false): Unit throws LoweringError {
        let error = if error.is_scalar(Scalar.Never) { DataType.from_scalar(Scalar.Unit) } else { error }
        let failed_owner = if owned_error { present(self.new_root(error)) } else { none }
        let succeeded = if result.is_present() { present(self.continuation(result, span, owned_result)) } else { none }
        let success_root = if let present(block) = succeeded, let present(value) = self.blocks[block].result_root { value.root } else { none }
        let failure_root = if let present(value) = failed_owner { value.root } else { none }
        let shared_failure = !owned_error && self.async_state.is_none() &&
            (self.failure_cleanup.is_none() || self.failure_error.is(error))
        let failed = if !self.owned.is_empty() && shared_failure {
            if let present(block) = self.failure_cleanup { block } else {
                let block = self.add_block(alloc.vec.from_array([error]), span)
                self.failure_cleanup = present(block)
                self.failure_error = error
                block
            }
        } else if !self.owned.is_empty() {
            let block = self.add_block(if owned_error { List<DataType>() } else { alloc.vec.from_array([error]) }, span)
            let previous = self.current
            self.current = block
            try self.finish(failed_owner.or(Value(0usize, error, none)), true, span)
            self.current = previous
            block
        } else if let present(block) = self.error_exit { block } else {
            let block = self.add_block(alloc.vec.from_array([error]), span)
            self.blocks[block].terminator = present(Terminator.Raise(0usize))
            self.error_exit = present(block)
            block
        }
        let edge = if let present(block) = succeeded { present(self.edge(block)) } else { none }
        let dispatch = if owned_result || owned_error {
            let nylon_ir.InvokeTarget.Direct(id) = target else { throw LoweringError.Inconsistent(span) }
            nylon_ir.InvokeTarget.DirectOwned(id, success_root, failure_root)
        } else { target }
        self.close(Terminator.Invoke(dispatch, take arguments, take edge, Edge(failed, List<usize>()), span))
        if let present(block) = succeeded {
            self.enter(block)
            if let present(first) = first_default { self.drop_roots(first, span, success_root) }
        }
    }

    mut fn branch(condition: usize, yes: usize, no: usize): Unit {
        let true_edge = self.edge(yes)
        let false_edge = self.edge(no)
        self.close(Terminator.Branch(condition, take true_edge, take false_edge))
    }

    mut fn continue_loop(index: usize, span: Span): Unit throws LoweringError {
        let frame = self.loops[index]
        self.drop_roots(frame.first_root, span)
        var target = frame.header
        var pending = frame.pending
        if frame.loop_state != 0usize {
            pending += frame.loop_state
            if let present(step) = frame.advance { target = step }
            else {
                let source = read self.blocks[frame.header].parameters
                var parameters = with_capacity<DataType>(source.len())
                for scalar in source.as_slice() { parameters.push(scalar) }
                let source_roots = read self.blocks[frame.header].pending_roots
                var roots = with_capacity<(usize, Value)>(source_roots.len())
                for (position, value) in source_roots.as_slice() { roots.push((position, value)) }
                target = self.add_block(take parameters, span)
                self.blocks[target].pending_roots = take roots
                self.loops[index].advance = present(target)
            }
        }
        let edge = try self.loop_edge(target, frame, pending, none, span)
        self.close(Terminator.Jump(take edge))
    }

    mut fn advance_range(span: Span, inclusive: bool): Unit throws LoweringError {
        let frame = self.loops[self.loops.len() - 1usize]
        let present(step) = frame.advance else { return }
        self.enter(step)
        let current = self.values[frame.pending]
        let end = self.values[frame.pending + 1usize]
        if inclusive {
            let present(exit) = frame.exit else { throw LoweringError.Inconsistent(span) }
            self.emit(Operation.Compare(Comparison.Equal, try current.scalar(span), current.slot, end.slot), Scalar.Bool, span)
            let done = try self.pop_value(span)
            let increment = self.continuation(none, span)
            let exit_edge = try self.loop_edge(exit, frame, frame.pending, none, span)
            let next_edge = self.edge(increment)
            self.close(Terminator.Branch(done.slot, take exit_edge, take next_edge))
            self.enter(increment)
        }
        let value = self.values[frame.pending]
        let scalar = try value.scalar(span)
        self.emit(Operation.Integer(scalar, 1u128), scalar, span)
        let one = try self.pop_value(span)
        self.emit(Operation.Arithmetic(Arithmetic.Add, scalar, value.slot, one.slot), scalar, span)
        self.values[frame.pending] = try self.pop_value(span)
        let back = self.edge(frame.header)
        self.close(Terminator.Jump(take back))
    }

    mut fn select(yes: Work, no: Work, result: DataType?, span: Span, owned_result: bool = false): Unit throws LoweringError {
        let condition = try self.pop_value(span)
        let consequent = self.continuation(none, span)
        let alternative = self.continuation(none, span)
        self.branch(condition.slot, consequent, alternative)
        let joined = if result.is_present() {
            let block = self.continuation(result, span, owned_result)
            self.work.push(Work.Enter(block))
            self.work.push(Work.Jump(block))
            present(block)
        } else { none }
        self.work.push(no)
        self.work.push(Work.Enter(alternative))
        if let present(block) = joined { self.work.push(Work.Jump(block)) }
        self.work.push(yes)
        self.work.push(Work.Enter(consequent))
    }
}

fn binary(read types: nylon_types.TypeStore, read spelling: [u8], left: Value, right: Value, span: Span): Operation throws LoweringError {
    let a = left.slot
    let b = right.slot
    if let present(_) = types.pointer_of(left.value_type) {
        if spelling.len() == 2usize && spelling[1usize] == b'=' {
            if spelling[0usize] == b'=' { return Operation.PointerEqual(true, a, b) }
            if spelling[0usize] == b'!' { return Operation.PointerEqual(false, a, b) }
        }
        throw LoweringError.Inconsistent(span)
    }
    let scalar = try left.scalar(span)
    if read spelling == b"<<" { return Operation.Shift(Shift.Left, scalar, try right.scalar(span), a, b) }
    if read spelling == b">>" { return Operation.Shift(Shift.Right, scalar, try right.scalar(span), a, b) }
    if spelling.len() == 2usize && spelling[1usize] == b'=' {
        let comparison = match spelling[0usize] {
            b'=' => Comparison.Equal, b'!' => Comparison.NotEqual,
            b'<' => Comparison.LessEqual, b'>' => Comparison.GreaterEqual,
            _ => { throw LoweringError.Unsupported(span) }
        }
        return Operation.Compare(comparison, scalar, a, b)
    }
    if spelling.len() != 1usize { throw LoweringError.Unsupported(span) }
    if spelling[0usize] == b'<' { return Operation.Compare(Comparison.Less, scalar, a, b) }
    if spelling[0usize] == b'>' { return Operation.Compare(Comparison.Greater, scalar, a, b) }
    if spelling[0usize] == b'&' { return Operation.Bitwise(Bitwise.And, scalar, a, b) }
    if spelling[0usize] == b'|' { return Operation.Bitwise(Bitwise.Or, scalar, a, b) }
    if spelling[0usize] == b'^' { return Operation.Bitwise(Bitwise.Xor, scalar, a, b) }
    let operation = match spelling[0usize] {
        b'+' => Arithmetic.Add, b'-' => Arithmetic.Subtract, b'*' => Arithmetic.Multiply,
        b'/' => Arithmetic.Divide, b'%' => Arithmetic.Remainder,
        _ => { throw LoweringError.Unsupported(span) }
    }
    Operation.Arithmetic(operation, scalar, a, b)
}

fn operator(read source: SourceFile, item: SyntaxNode): read [u8] from source throws LoweringError {
    let present(token) = item.operation else { throw LoweringError.Inconsistent(item.span) }
    let span = source.syntax.tokens[token as usize].span
    read source.bytes.as_slice()[span.begin as usize..span.end as usize]
}

fn parameter_value<region r>(mut builder: Builder<region r>, read expressions: BodyFacts, read signature: frontend.Function,
    index: usize, span: Span): Value throws LoweringError {
    if builder.local_indices[signature.local_count + index].is_present() {
        let id = signature.local_count + index
        let position = try builder.local_position(id, span)
        let value = builder.locals[position].value
        if value.root.is_present() || expressions.parameter_is_taken(index) {
            builder.blocks[builder.current].locals.push(LocalEvent.Read(id, span))
        }
        return value
    }
    builder.emit_value(Operation.Parameter(index), signature.parameters[index], span)
    try builder.pop_value(span)
}

fn eval_simple_index<region r>(mut builder: Builder<region r>, read source: SourceFile, read parsed: Parsed, read checked: List<CheckedModule>,
    read expressions: BodyFacts, read signature: frontend.Function, idx_id: NodeId): Value throws LoweringError {
    let idx_node = parsed.nodes[idx_id.index as usize]
    let span = idx_node.span
    if idx_node.kind.is(NodeKind.Group) {
        return try eval_simple_index(mut builder, source, parsed, checked, expressions, signature, child(parsed, idx_node, 0usize))
    }
    let present(idx_fact) = expressions.expression(idx_id) else { throw LoweringError.Inconsistent(span) }
    if let present(bits) = idx_fact.integer {
        let sc = idx_fact.scalar.or(Scalar.Usize)
        builder.emit(Operation.Integer(sc, bits), sc, span)
        return try builder.pop_value(span)
    }
    if idx_node.kind.is(NodeKind.Cast) {
        let inner = try eval_simple_index(mut builder, source, parsed, checked, expressions, signature, child(parsed, idx_node, 0usize))
        let dst = idx_fact.scalar.or(Scalar.Usize)
        let src = try inner.scalar(span)
        if !src.is(dst) {
            builder.emit(Operation.Cast(src, dst, inner.slot), dst, span)
            return try builder.pop_value(span)
        }
        return inner
    }
    if idx_node.kind.is(NodeKind.Unary), try operator(source, idx_node) == b"*" {
        let inner = try eval_simple_index(mut builder, source, parsed, checked, expressions, signature, child(parsed, idx_node, 0usize))
        return try builder.load(inner, span)
    }
    if idx_node.kind.is(NodeKind.Binary) {
        let lhs = try eval_simple_index(mut builder, source, parsed, checked, expressions, signature, child(parsed, idx_node, 0usize))
        let rhs = try eval_simple_index(mut builder, source, parsed, checked, expressions, signature, child(parsed, idx_node, 1usize))
        let op = try operator(source, idx_node)
        let operation = try binary(builder.types, op, lhs, rhs, span)
        let sc = try lhs.scalar(span)
        builder.emit(take operation, sc, span)
        return try builder.pop_value(span)
    }
    if idx_node.kind.is(NodeKind.Field) || idx_node.kind.is(NodeKind.Index) {
        let place = try storage_place(mut builder, source, parsed, checked, expressions, signature, idx_id, false)
        return try builder.load(place, span)
    }
    if idx_node.kind.is(NodeKind.Call) {
        if let present(Binding.SliceLength(empty)) = idx_fact.binding {
            let callee = parsed.nodes[child(parsed, idx_node, 0usize).index as usize]
            let recv_id = child(parsed, callee, 0usize)
            let recv_val = try eval_simple_index(mut builder, source, parsed, checked, expressions, signature, recv_id)
            builder.emit(Operation.SliceLength(recv_val.slot), Scalar.Usize, span)
            if empty {
                let l = try builder.pop_value(span)
                builder.emit(Operation.Integer(Scalar.Usize, 0u128), Scalar.Usize, span)
                let z = try builder.pop_value(span)
                builder.emit(Operation.Compare(Comparison.Equal, Scalar.Usize, l.slot, z.slot), Scalar.Bool, span)
            }
            return try builder.pop_value(span)
        }
        if let present(Binding.Function(target) | Binding.ValueReceiverCall(target)) = idx_fact.binding {
            let callee = parsed.nodes[child(parsed, idx_node, 0usize).index as usize]
            let args_node = parsed.nodes[child(parsed, idx_node, 1usize).index as usize]
            var call_args = List<usize>()
            if callee.kind.is(NodeKind.Field) {
                let recv_id = child(parsed, callee, 0usize)
                let recv_p = try storage_place(mut builder, source, parsed, checked, expressions, signature, recv_id, false)
                // A method reached through `Deref`: its member records the projecting call.
                let projector = if let present(member_fact) = expressions.expression(child(parsed, callee, 1usize)),
                    let present(Binding.Function(found)) = member_fact.binding,
                    checked[found.module_index].functions[found.index].parameters.len() == 1usize { present(found) } else { none }
                if let present(projecting) = projector {
                    let projected_ty = checked[projecting.module_index].functions[projecting.index].result
                    var projector_args = List<usize>()
                    projector_args.push(recv_p.slot)
                    builder.emit_value(Operation.Call(FunctionId(projecting.module_index, projecting.index), take projector_args), projected_ty, span)
                    let projected = try builder.pop_value(span)
                    call_args.push(projected.slot)
                } else {
                    call_args.push(recv_p.slot)
                }
            }
            for ai in args_node.children.begin..args_node.children.end {
                let av = try eval_simple_index(mut builder, source, parsed, checked, expressions, signature, parsed.children[ai as usize])
                call_args.push(av.slot)
            }
            let res_ty = checked[target.module_index].functions[target.index].result
            builder.emit_value(Operation.Call(FunctionId(target.module_index, target.index), take call_args), res_ty, span)
            return try builder.pop_value(span)
        }
    }
    if let present(Binding.Local(slot)) = idx_fact.binding {
        let pos = try builder.local_position(slot, span)
        return try builder.load(builder.locals[pos].value, span)
    }
    if let present(Binding.Parameter(index)) = idx_fact.binding {
        let pv = try parameter_value(mut builder, expressions, signature, index, span)
        return try builder.load(pv, span)
    }
    throw LoweringError.Inconsistent(span)
}

fn type_name_bytes(read checked: List<CheckedModule>, read types: nylon_types.TypeStore, identity: TypeIdentity): List<u8> {
    let tid = identity.id()
    if types.is_text_data(DataType.Store(tid)) { return b"Text".to_vec() }
    if tid.is_unknown() || types.erased_of(DataType.Store(tid)).is_present() { return b"any".to_vec() }
    if types.is_slice(tid) {
        let elem = type_name_bytes(checked, types, TypeIdentity.Store(types.slice(tid).element))
        var bytes = with_capacity<u8>(elem.len() + 2usize)
        bytes.push(b'[')
        bytes.extend_from_slice(elem.as_slice())
        bytes.push(b']')
        return take bytes
    }
    if let present(id) = types.product_of(DataType.Store(tid)) {
        return checked[id.module_index].products[id.index].name.as_slice().to_vec()
    }
    if let present(id) = types.enumeration_of(DataType.Store(tid)) {
        return checked[id.module_index].enumerations[id.index].name.as_slice().to_vec()
    }
    if let present(scalar) = nylon_types.id_scalar(tid) {
        return scalar.spelling().as_bytes().to_vec()
    }
    if let present(cp) = types.optional_payload_of(DataType.Store(tid)) {
        if let CopyPayload.Store(inner) = cp, !checked.is_empty() && types.contains(inner) {
            var name = types.name(inner).as_slice().to_vec()
            name.push(b'?')
            return take name
        }
        return b"Optional".to_vec()
    }
    if !checked.is_empty() && types.contains(tid) {
        return types.name(tid).as_slice().to_vec()
    }
    b"store".to_vec()
}

fn schedule_array_index<region r>(mut builder: Builder<region r>, read source: SourceFile, read parsed: Parsed, read checked: List<CheckedModule>, read expressions: BodyFacts,
    read signature: frontend.Function, id: NodeId, addressed: bool, load: bool): Unit throws LoweringError {
    let item = parsed.nodes[id.index as usize]
    let operand = child(parsed, item, 0usize)
    builder.work.push(Work.ArrayIndex(id, load))
    builder.work.push(Work.Evaluate(child(parsed, item, 1usize)))
    if load {
        if addressed {
            let place = try storage_place(mut builder, source, parsed, checked, expressions, signature, operand)
            builder.values.push(place)
        } else {
            builder.work.push(Work.BorrowTemporary(item.span))
            builder.work.push(Work.Evaluate(operand))
        }
    }
}

fn schedule_slice_bounds<region r>(mut builder: Builder<region r>, lower: NodeId?, upper: NodeId?): Unit {
    if let present(bound) = upper { builder.work.push(Work.Evaluate(bound)) }
    if let present(bound) = lower { builder.work.push(Work.Evaluate(bound)) }
}

fn emit_literal_view<region r>(mut builder: Builder<region r>, read source: SourceFile, literal: Span, view: DataType, span: Span): Unit throws LoweringError {
    var diagnostics = Diagnostics()
    let spelling = read source.bytes.as_slice()[literal.begin as usize..literal.end as usize]
    let text = if let present(SliceBacking.Static) = builder.types.text_backing_of(view) { true } else { false }
    let bytes = if text { text_literal(spelling, literal, mut diagnostics) }
        else if builder.types.is_static_bytes_data(view) { byte_string(spelling, literal, mut diagnostics) }
        else { throw LoweringError.Inconsistent(span) }
    let present(bytes) = take bytes else { throw LoweringError.Inconsistent(literal) }
    builder.emit_value(Operation.StaticView(take bytes, text), view, span)
}

fn find_local_slot_in_subtree<region r>(read source: SourceFile, read parsed: Parsed, read expressions: BodyFacts,
    read builder: Builder<region r>, root_id: NodeId, read target_name: [u8], min_byte: u32 = 0u32): usize? {
    var stack = List<NodeId>()
    stack.push(root_id)
    while let present(nid) = stack.pop() {
        let n = parsed.nodes[nid.index as usize]
        if n.span.end < min_byte { continue }
        if n.kind.is(NodeKind.Name) && n.span.begin >= min_byte {
            let sp = read source.bytes.as_slice()[n.span.begin as usize..n.span.end as usize]
            if sp == target_name {
                if let present(f) = expressions.expression(nid) {
                    let found: usize? = match f.binding {
                        present(Binding.Local(slot)) | present(Binding.TakeLocal(slot)) | present(Binding.TakeOwned(false, slot)) => present(slot),
                        _ => none
                    }
                    if let present(slot) = found, slot < builder.local_indices.len(), builder.local_indices[slot].is_none() {
                        return present(slot)
                    }
                }
                if let present(MutArgument.Local(slot, _)) = expressions.mutable_argument(nid),
                    slot < builder.local_indices.len(), builder.local_indices[slot].is_none() {
                    return present(slot)
                }
            }
        }
        if n.kind.is(NodeKind.Unary) && n.span.begin >= min_byte, let present(f) = expressions.expression(nid) {
            let found: usize? = match f.binding {
                present(Binding.TakeLocal(slot)) | present(Binding.TakeOwned(false, slot)) => present(slot),
                _ => none
            }
            if let present(slot) = found, n.children.end > n.children.begin,
                slot < builder.local_indices.len(), builder.local_indices[slot].is_none() {
                let ch = parsed.nodes[child(parsed, n, 0usize).index as usize]
                if ch.kind.is(NodeKind.Name) {
                    let sp = read source.bytes.as_slice()[ch.span.begin as usize..ch.span.end as usize]
                    if sp == target_name { return present(slot) }
                }
            }
        }
        var ci = n.children.end
        while ci > n.children.begin {
            ci -= 1u32
            let ch_id = parsed.children[ci as usize]
            stack.push(ch_id)
        }
    }
    none
}

fn find_local_type_in_subtree(mut types: nylon_types.TypeStore, read parsed: Parsed, read expressions: BodyFacts, root: NodeId, slot: usize): DataType? {
    var stack = alloc.vec.from_array([root])
    while let present(nid) = stack.pop() {
        if let present(f) = expressions.expression(nid) {
            match f.binding {
                present(Binding.Local(s)) | present(Binding.TakeLocal(s)) | present(Binding.TakeOwned(false, s)) => {
                    if s == slot, let present(vt) = value_type(mut types, f) { return present(vt) }
                },
                _ => {}
            }
        }
        let n = parsed.nodes[nid.index as usize]
        for ci in n.children.begin..n.children.end {
            let ch_id = parsed.children[ci as usize]
            stack.push(ch_id)
        }
    }
    none
}

fn find_iterator_next(read sources: List<SourceModule>, read checked: List<CheckedModule>, read types: nylon_types.TypeStore, iter_id: ProductId): (FunctionId, nylon_types.CopyPayload)? {
    let mod_idx = iter_id.module_index
    let src = source_file(sources, mod_idx)
    let fns = read checked[mod_idx].functions
    let bodies = read checked[mod_idx].bodies
    let target_param = types.place(Pointee.Product(iter_id), PointerAccess.Mut)
    for fi in 0usize..fns.len() {
        if bodies[fi].expression_count() == 0usize { continue }
        let f = read fns[fi]
        if f.parameters.len() != 1usize || f.error.is_present() { continue }
        if !f.parameters[0usize].is(target_param) { continue }
        let present(payload) = types.optional_payload_of(f.result) else { continue }
        let decl = src.syntax.nodes[f.declaration.index as usize]
        for ci in decl.children.begin..decl.children.end {
            let ch = src.syntax.nodes[src.syntax.children[ci as usize].index as usize]
            if ch.kind.is(NodeKind.Name) {
                let sp = read src.bytes.as_slice()[ch.span.begin as usize..ch.span.end as usize]
                if sp == b"next" { return present((FunctionId(mod_idx, fi), payload)) }
                break
            }
        }
    }
    none
}

fn find_product_by_name(read checked: List<CheckedModule>, read target_name: [u8]): ProductId? {
    for mi in 0usize..checked.len() {
        let prods = read checked[mi].products
        for pi in 0usize..prods.len() {
            if prods[pi].name.as_slice() == target_name { return present(ProductId(mi, pi)) }
        }
    }
    none
}

fn emit_zero_value<region r>(mut builder: Builder<region r>, read checked: List<CheckedModule>, ty: DataType, span: Span): Value throws LoweringError {
    if let present(pointer) = builder.types.pointer_of(ty) { builder.emit_value(Operation.NullPointer(pointer), ty, span); try builder.pop_value(span) } else if let present(scalar) = ty.scalar() {
        if scalar.is(Scalar.Unit) { builder.emit(Operation.Unit, Scalar.Unit, span) }
        else if scalar.is(Scalar.Bool) { builder.emit(Operation.Boolean(false), Scalar.Bool, span) }
        else if scalar.is_float() { builder.emit(Operation.Float(scalar, 0u64), scalar, span) }
        else { builder.emit(Operation.Integer(scalar, 0u128), scalar, span) }
        try builder.pop_value(span)
    } else if let present(id) = builder.types.enumeration_of(ty) {
        let enum_def = read checked[id.module_index].enumerations[id.index]
        if !enum_def.has_payloads {
            let first_tag = if enum_def.variants.is_empty() { 0u128 } else { enum_def.variants[0usize].discriminant_bits }
            builder.emit_value(Operation.EnumVariant(id, first_tag), ty, span)
        } else {
            let first_fields = read enum_def.variants[0usize].types
            var vargs = with_capacity<usize>(first_fields.len())
            for fty in first_fields.as_slice() {
                let zv = try emit_zero_value(mut builder, checked, fty, span)
                vargs.push(zv.slot)
            }
            builder.emit_value(Operation.ConstructVariant(id, 0usize, take vargs), ty, span)
        }
        try builder.pop_value(span)
    } else if let present(id) = builder.types.product_of(ty) {
        if is_union(builder.types, id) {
            let present(backing) = try union_backing(mut builder.types, checked, id, span) else { throw LoweringError.Inconsistent(span) }
            if backing.is_scalar(Scalar.Unit) {
                builder.emit_value(Operation.Construct(id, List<usize>()), ty, span)
            } else {
                let zero = try emit_zero_value(mut builder, checked, backing, span)
                builder.emit_value(Operation.Construct(id, alloc.vec.from_array([zero.slot])), ty, span)
            }
            return try builder.pop_value(span)
        }
        let fields = read checked[id.module_index].products[id.index].fields
        var args = with_capacity<usize>(fields.len())
        for field in fields.as_slice() {
            let ft = try field_data_type(mut builder.types, field.field_type, span)
            let v = try emit_zero_value(mut builder, checked, ft, span)
            args.push(v.slot)
        }
        builder.emit_value(Operation.Construct(id, take args), ty, span)
        try builder.pop_value(span)
    } else if let present(access) = builder.types.byte_slice_pointer_of(ty) {
        let static_bytes = builder.types.tracked_slice(SliceElement.Byte, SliceBacking.Static)
        builder.emit_value(Operation.StaticView(List<u8>(), false), static_bytes, span)
        let sv = try builder.pop_value(span)
        builder.emit_value(Operation.ByteSliceToRaw(access, sv.slot), ty, span)
        try builder.pop_value(span)
    } else if builder.types.callable_of(ty).is_present() {
        let ptr_ty = nylon_types.ThinPointer(nylon_types.PointerAccess.Read, Pointee.Scalar(Scalar.U8))
        let ptr_dt = builder.types.thin_pointer(ptr_ty)
        builder.emit_value(Operation.NullPointer(ptr_ty), ptr_dt, span)
        let np = try builder.pop_value(span)
        builder.emit_value(Operation.Ext(ExtOp.make(3u8, ty, np.slot)), ty, span)
        try builder.pop_value(span)
    } else if builder.types.read_atomic_of(ty).is_present() || builder.types.is_ordering(ty) ||
        builder.types.erased_of(ty).is_present() || builder.types.read_byte_product_of(ty).is_present() ||
        builder.types.optional_cell_of(ty).is_present() || builder.types.is_raw_byte_pointer(ty) {
        throw LoweringError.Unsupported(span)
    } else if let present(payload) = builder.types.optional_payload_of(ty) {
        builder.emit_value(Operation.ConstructOptional(payload, none), ty, span)
        try builder.pop_value(span)
    } else if let present(arr) = builder.types.array_of(ty) {
        let elem = try emit_zero_value(mut builder, checked, DataType.from_scalar(arr.element), span)
        builder.emit_value(Operation.RepeatArray(arr, elem.slot), ty, span)
        try builder.pop_value(span)
    } else if let present(outcome) = builder.types.outcome_of(ty) {
        let ok_ty = builder.types.effect_value_type(outcome.ok)
        let ok_v = try emit_zero_value(mut builder, checked, ok_ty, span)
        builder.emit_value(Operation.ConstructOutcome(outcome, false, ok_v.slot), ty, span)
        try builder.pop_value(span)
    } else if let present((elem, backing)) = builder.types.tracked_slice_of(ty) {
        let is_plain_bytes = match (elem, backing) {
            (SliceElement.Byte, SliceBacking.Static) | (SliceElement.Byte, SliceBacking.Anonymous) => true,
            _ => false,
        }
        if is_plain_bytes {
            let static_bytes = builder.types.tracked_slice(SliceElement.Byte, SliceBacking.Static)
            builder.emit_value(Operation.StaticView(List<u8>(), false), static_bytes, span)
            try builder.pop_value(span)
        } else {
            let null_pt = nylon_types.ThinPointer(nylon_types.PointerAccess.Read, Pointee.Scalar(Scalar.U8))
            let null_dt = builder.types.thin_pointer(null_pt)
            builder.emit_value(Operation.NullPointer(null_pt), null_dt, span)
            let p = try builder.pop_value(span)
            builder.emit(Operation.Integer(Scalar.Usize, 0u128), Scalar.Usize, span)
            let z = try builder.pop_value(span)
            builder.emit_value(Operation.Ext(ExtOp.make(8u8, ty, p.slot, z.slot)), ty, span)
            try builder.pop_value(span)
        }
    } else if let present(backing) = builder.types.text_backing_of(ty) {
        match backing {
            SliceBacking.Static | SliceBacking.Anonymous => {
                let static_text = builder.types.text_data(SliceBacking.Static)
                builder.emit_value(Operation.StaticView(List<u8>(), true), static_text, span)
                try builder.pop_value(span)
            },
            _ => { throw LoweringError.Unsupported(span) },
        }
    } else if builder.types.mutable_bytes_of(ty).is_present() || builder.types.exclusive_byte_descriptor_of(ty).is_present() {
        throw LoweringError.Unsupported(span)
    } else if let present((id, _)) = builder.types.region_product_of(ty) {
        let fields = read checked[id.module_index].products[id.index].fields
        var args = with_capacity<usize>(fields.len())
        for field in fields.as_slice() {
            let ft = try field_data_type(mut builder.types, field.field_type, span)
            let v = try emit_zero_value(mut builder, checked, ft, span)
            args.push(v.slot)
        }
        builder.emit_value(Operation.Construct(id, take args), ty, span)
        try builder.pop_value(span)
    } else { match ty {
        DataType.Store(id) => {
            if checked.is_empty() || !builder.types.contains(id) { throw LoweringError.Inconsistent(span) }
            if let present(sc) = store_builtin_scalar(id) {
                let zv = try emit_zero_value(mut builder, checked, DataType.from_scalar(sc), span)
                builder.emit_value(Operation.Ext(ExtOp.make(3u8, ty, zv.slot)), ty, span)
                return try builder.pop_value(span)
            }
            if builder.types.is_pointer(id) || builder.types.is_callable_entry(id) {
                let ptr_ty = nylon_types.ThinPointer(nylon_types.PointerAccess.Read, Pointee.Scalar(Scalar.U8))
                let ptr_dt = builder.types.thin_pointer(ptr_ty)
                builder.emit_value(Operation.NullPointer(ptr_ty), ptr_dt, span)
                let np = try builder.pop_value(span)
                builder.emit_value(Operation.Ext(ExtOp.make(3u8, ty, np.slot)), ty, span)
                return try builder.pop_value(span)
            }
            if builder.types.is_slice(id) {
                let null_pt = nylon_types.ThinPointer(nylon_types.PointerAccess.Read, Pointee.Scalar(Scalar.U8))
                let null_dt = builder.types.thin_pointer(null_pt)
                builder.emit_value(Operation.NullPointer(null_pt), null_dt, span)
                let p = try builder.pop_value(span)
                builder.emit(Operation.Integer(Scalar.Usize, 0u128), Scalar.Usize, span)
                let z = try builder.pop_value(span)
                builder.emit_value(Operation.Ext(ExtOp.make(8u8, ty, p.slot, z.slot)), ty, span)
                return try builder.pop_value(span)
            }
            let present(lay) = nylon_types.store.layout.object_layout(builder.types, id) else { throw LoweringError.Unsupported(span) }
            if lay.size == 0u64 {
                builder.emit(Operation.Unit, Scalar.Unit, span)
                let u = try builder.pop_value(span)
                builder.emit_value(Operation.Ext(ExtOp.make(3u8, ty, u.slot)), ty, span)
                return try builder.pop_value(span)
            }
            let arr = store_backing_array(lay.size, lay.alignment)
            let place = try emit_zero_array_place(mut builder, arr, span)
            builder.emit_value(Operation.Ext(ExtOp.make(5u8, ty, place.slot)), ty, span)
            try builder.pop_value(span)
        }
    } }
}

fn lower_unwrap_outcome<region r>(mut builder: Builder<region r>, read checked: List<CheckedModule>, at: Span): Unit throws LoweringError {
    let popped = try builder.pop_value(at)
    let input = try builder.root_owned_outcome(popped, owns_value(checked, builder.types, popped.value_type), at)
    let present(outcome) = builder.types.outcome_of(input.value_type) else { throw LoweringError.Inconsistent(at) }
    let ok_ty = builder.types.effect_value_type(outcome.ok)
    let err_ty = builder.types.effect_value_type(outcome.err)
    let ok_owned = owns_value(checked, builder.types, ok_ty)
    let err_owned = owns_value(checked, builder.types, err_ty)
    let ok_root = if ok_owned { builder.new_root(ok_ty, none).root } else { none }
    let err_root = if err_owned { builder.new_root(err_ty, none).root } else { none }
    let ok_block = builder.continuation(if ok_owned { none } else { present(ok_ty) }, at)
    let err_block = builder.continuation(if err_owned { none } else { present(err_ty) }, at)
    let succeeded = builder.edge(ok_block)
    let failed = builder.edge(err_block)
    if let present(root) = input.root {
        builder.close(Terminator.SwitchOwnedOutcome(outcome, root, ok_root, err_root, take succeeded, take failed))
    } else {
        builder.close(Terminator.SwitchOutcome(outcome, input.slot, take succeeded, take failed))
    }
    builder.enter(err_block)
    let err_value = if let present(root) = err_root { Value(0usize, err_ty, present(root)) }
        else { try builder.pop_value(at) }
    try builder.finish(err_value, true, at)
    builder.enter(ok_block)
    if let present(root) = ok_root {
        builder.values.push(Value(0usize, ok_ty, present(root)))
    }
}

fn lower_to_vec<region r>(mut builder: Builder<region r>, read parsed: Parsed, read checked: List<CheckedModule>, read expressions: BodyFacts,
    push_fn: FunctionId, id: NodeId, span: Span): Unit throws LoweringError {
    let present(fact) = expressions.expression(id) else { throw LoweringError.Inconsistent(span) }
    let (recv_id, clone_fn) = match fact.binding {
        present(Binding.ToVec(_, recv)) => (recv, none),
        present(Binding.ClonedToVec(_, clone, recv)) => (recv, present(clone)),
        _ => { throw LoweringError.Inconsistent(span) }
    }
    let fact_vt = value_type(mut builder.types, fact)
    let present(list_id) = builder.types.product_or_place_opt(fact_vt) else {
        throw LoweringError.Inconsistent(span)
    }
    let list_ty = builder.types.product_data(list_id)
    let list_fields = read checked[list_id.module_index].products[list_id.index].fields
    var ctor_args = with_capacity<usize>(list_fields.len())
    for fi in 0usize..list_fields.len() {
        let ft = try field_data_type(mut builder.types, list_fields[fi].field_type, span)
        if fi == 0usize, let present(_) = builder.types.pointer_of(ft) {
            builder.emit(Operation.Integer(Scalar.Usize, 8u128), Scalar.Usize, span)
            let align_v = try builder.pop_value(span)
            builder.emit_value(Operation.Ext(ExtOp.make(0u8, ft, align_v.slot)), ft, span)
            let p_v = try builder.pop_value(span)
            ctor_args.push(p_v.slot)
        } else {
            let z = try emit_zero_value(mut builder, checked, ft, span)
            ctor_args.push(z.slot)
        }
    }
    let rn = parsed.nodes[recv_id.index as usize]
    if rn.kind.is(NodeKind.Array) {
        let count = (rn.children.end - rn.children.begin) as usize
        var elems = with_capacity<Value>(count)
        for _ in 0usize..count { elems.push(try builder.pop_value(span)) }
        elems.reverse()
        builder.emit_value(Operation.Construct(list_id, take ctor_args), list_ty, span)
        try builder.protect(list_ty, span)
        let list_root_val = try builder.pop_value(span)
        let present(list_root) = list_root_val.root else { throw LoweringError.Inconsistent(span) }
        for elem in elems.as_slice() {
            let ev = try builder.take_value(elem, span)
            builder.emit_value(Operation.BorrowOwned(list_root, true), builder.types.place(Pointee.Product(list_id), PointerAccess.Mut), span)
            let place = try builder.pop_value(span)
            builder.emit_value(Operation.Call(FunctionId(push_fn.module_index, push_fn.index), alloc.vec.from_array([place.slot, ev.slot])), DataType.from_scalar(Scalar.Unit), span)
            let _ = try builder.pop_value(span)
        }
        builder.values.push(list_root_val)
        return
    }
    let slice = try builder.pop_value(span)
    builder.emit_value(Operation.Construct(list_id, take ctor_args), list_ty, span)
    try builder.protect(list_ty, span)
    let list_root_val = try builder.pop_value(span)
    let present(list_root) = list_root_val.root else { throw LoweringError.Inconsistent(span) }
    builder.emit(Operation.SliceLength(slice.slot), Scalar.Usize, span)
    let len_val = try builder.pop_value(span)
    builder.emit(Operation.Integer(Scalar.Usize, 0u128), Scalar.Usize, span)
    let zero_idx = try builder.pop_value(span)
    let base_vals = builder.values.len()
    let done = builder.continuation(none, span)
    builder.values.push(zero_idx)
    builder.values.push(len_val)
    builder.values.push(slice)
    let header = builder.continuation(none, span)
    let body_block = builder.continuation(none, span)
    let enter_edge = builder.edge(header)
    builder.close(Terminator.Jump(take enter_edge))
    builder.enter(header)
    let h_idx = builder.values[base_vals]
    let h_len = builder.values[base_vals + 1usize]
    builder.emit(Operation.Compare(Comparison.Less, Scalar.Usize, h_idx.slot, h_len.slot), Scalar.Bool, span)
    let cond = try builder.pop_value(span)
    let yes_edge = builder.edge(body_block)
    let _ = builder.values.pop()
    let _ = builder.values.pop()
    let _ = builder.values.pop()
    let no_edge = builder.edge(done)
    builder.close(Terminator.Branch(cond.slot, take yes_edge, take no_edge))
    builder.enter(body_block)
    let b_idx = builder.values[base_vals]
    let b_len = builder.values[base_vals + 1usize]
    let b_slice = builder.values[base_vals + 2usize]
    let present(elem_ty) = builder.types.slice_element_of(b_slice.value_type) else { throw LoweringError.Inconsistent(span) }
    let elem = if let present(clone) = clone_fn {
        // Owned elements: borrow each in place and push its clone.
        let present(elem_id) = builder.types.product_of(builder.types.stored_type(elem_ty).or(elem_ty)) else { throw LoweringError.Inconsistent(span) }
        let place_ty = builder.types.place(Pointee.Product(elem_id), PointerAccess.Read)
        builder.emit_value(Operation.SliceIndex(b_slice.slot, b_idx.slot, Scalar.Usize, place_ty, false), place_ty, span)
        let place = try builder.pop_value(span)
        builder.emit_value(Operation.Call(FunctionId(clone.module_index, clone.index), alloc.vec.from_array([place.slot])), builder.types.product_data(elem_id), span)
        try builder.pop_value(span)
    } else {
        builder.emit_value(Operation.SliceIndex(b_slice.slot, b_idx.slot, Scalar.Usize, elem_ty, false), elem_ty, span)
        try builder.pop_value(span)
    }
    builder.emit_value(Operation.BorrowOwned(list_root, true), builder.types.place(Pointee.Product(list_id), PointerAccess.Mut), span)
    let place = try builder.pop_value(span)
    builder.emit_value(Operation.Call(FunctionId(push_fn.module_index, push_fn.index), alloc.vec.from_array([place.slot, elem.slot])), DataType.from_scalar(Scalar.Unit), span)
    let _ = try builder.pop_value(span)
    builder.emit(Operation.Integer(Scalar.Usize, 1u128), Scalar.Usize, span)
    let one = try builder.pop_value(span)
    builder.emit(Operation.Arithmetic(Arithmetic.Add, Scalar.Usize, b_idx.slot, one.slot), Scalar.Usize, span)
    let next_idx = try builder.pop_value(span)
    builder.values[base_vals] = next_idx
    builder.values[base_vals + 1usize] = b_len
    builder.values[base_vals + 2usize] = b_slice
    let back_edge = builder.edge(header)
    builder.close(Terminator.Jump(take back_edge))
    builder.enter(done)
    builder.values.push(list_root_val)
}

// A list index is a usize; an unsuffixed literal can reach here typed as another integer.
internal fn usize_index<region r>(mut builder: Builder<region r>, idx: Value, span: Span): Value throws LoweringError {
    let present(scalar) = idx.value_type.scalar() else { return idx }
    if scalar.is(Scalar.Usize) || scalar.integer_width() == 0u32 { return idx }
    builder.emit(Operation.Cast(scalar, Scalar.Usize, idx.slot), Scalar.Usize, span)
    try builder.pop_value(span)
}

internal fn emit_collection_index<region r>(mut builder: Builder<region r>, read checked: List<CheckedModule>,
    product: ProductId, base: Value, by_address: bool, given_idx: Value, elem_ty: DataType, span: Span): (Value, DataType) throws LoweringError {
    let idx = try usize_index(mut builder, given_idx, span)
    let prod = read checked[product.module_index].products[product.index]
    let ptr_dt = try field_data_type(mut builder.types, prod.fields[0usize].field_type, span)
    let is_deque = prod.fields.len() >= 4usize &&
        (try field_data_type(mut builder.types, prod.fields[1usize].field_type, span)).is_scalar(Scalar.Usize) &&
        (try field_data_type(mut builder.types, prod.fields[2usize].field_type, span)).is_scalar(Scalar.Usize) &&
        (try field_data_type(mut builder.types, prod.fields[3usize].field_type, span)).is_scalar(Scalar.Usize)
    if by_address {
        builder.emit_value(Operation.LoadField(product, 0usize, base.slot), ptr_dt, span)
    } else {
        builder.emit_value(Operation.Project(product, 0usize, base.slot), ptr_dt, span)
    }
    var ptr_val = try builder.pop_value(span)
    let len_field = if is_deque { 3usize } else { 1usize }
    if by_address {
        builder.emit_value(Operation.LoadField(product, len_field, base.slot), DataType.from_scalar(Scalar.Usize), span)
    } else {
        builder.emit_value(Operation.Project(product, len_field, base.slot), DataType.from_scalar(Scalar.Usize), span)
    }
    let len_val = try builder.pop_value(span)
    var cap_opt: Value? = none
    var head_opt: Value? = none
    if is_deque {
        if by_address {
            builder.emit_value(Operation.LoadField(product, 1usize, base.slot), DataType.from_scalar(Scalar.Usize), span)
        } else {
            builder.emit_value(Operation.Project(product, 1usize, base.slot), DataType.from_scalar(Scalar.Usize), span)
        }
        cap_opt = present(try builder.pop_value(span))
        if by_address {
            builder.emit_value(Operation.LoadField(product, 2usize, base.slot), DataType.from_scalar(Scalar.Usize), span)
        } else {
            builder.emit_value(Operation.Project(product, 2usize, base.slot), DataType.from_scalar(Scalar.Usize), span)
        }
        head_opt = present(try builder.pop_value(span))
    }
    builder.emit(Operation.Compare(Comparison.Less, Scalar.Usize, idx.slot, len_val.slot), Scalar.Bool, span)
    let in_b = try builder.pop_value(span)
    let static_text = builder.types.text_data(SliceBacking.Static)
    let base_vals = builder.values.len()
    builder.values.push(ptr_val)
    builder.values.push(idx)
    if let present(c) = cap_opt { builder.values.push(c) }
    if let present(h) = head_opt { builder.values.push(h) }
    let ok_b = builder.continuation(none, span)
    let bad_b = builder.continuation(none, span)
    let j_ok = builder.edge(ok_b)
    let j_bad = builder.edge(bad_b)
    builder.close(Terminator.Branch(in_b.slot, take j_ok, take j_bad))
    builder.enter(bad_b)
    builder.emit_value(Operation.StaticView(b"index out of bounds".to_vec(), true), static_text, span)
    let msg = try builder.pop_value(span)
    builder.close(Terminator.Panic(msg.slot))
    builder.enter(ok_b)
    ptr_val = builder.values[base_vals]
    var phys_idx = builder.values[base_vals + 1usize]
    if is_deque {
        let cap_val = builder.values[base_vals + 2usize]
        let head_val = builder.values[base_vals + 3usize]
        builder.values.truncate(base_vals)
        builder.emit(Operation.Arithmetic(Arithmetic.Add, Scalar.Usize, head_val.slot, phys_idx.slot), Scalar.Usize, span)
        let sum_val = try builder.pop_value(span)
        builder.emit(Operation.Compare(Comparison.Less, Scalar.Usize, sum_val.slot, cap_val.slot), Scalar.Bool, span)
        let no_wrap = try builder.pop_value(span)
        builder.values.push(ptr_val)
        let done_b = builder.continuation(present(DataType.from_scalar(Scalar.Usize)), span)
        builder.values.push(sum_val)
        builder.values.push(cap_val)
        let nowrap_b = builder.continuation(none, span)
        let wrap_b = builder.continuation(none, span)
        let j_nw = builder.edge(nowrap_b)
        let j_w = builder.edge(wrap_b)
        builder.close(Terminator.Branch(no_wrap.slot, take j_nw, take j_w))
        builder.enter(wrap_b)
        let w_cap = try builder.pop_value(span)
        let w_sum = try builder.pop_value(span)
        builder.emit(Operation.Arithmetic(Arithmetic.Subtract, Scalar.Usize, w_sum.slot, w_cap.slot), Scalar.Usize, span)
        let j_done_w = builder.edge(done_b)
        builder.close(Terminator.Jump(take j_done_w))
        builder.enter(nowrap_b)
        let _ = try builder.pop_value(span)
        let j_done_nw = builder.edge(done_b)
        builder.close(Terminator.Jump(take j_done_nw))
        builder.enter(done_b)
        phys_idx = try builder.pop_value(span)
        ptr_val = try builder.pop_value(span)
    } else {
        builder.values.truncate(base_vals)
    }
    builder.emit_value(Operation.Ext(ExtOp.make(4u8, elem_ty, ptr_val.slot, phys_idx.slot)), ptr_dt, span)
    (try builder.pop_value(span), ptr_dt)
}

fn lower_list_index<region r>(mut builder: Builder<region r>, read source: SourceFile, read parsed: Parsed, read checked: List<CheckedModule>, read expressions: BodyFacts,
    read signature: frontend.Function, product: ProductId, id: NodeId, base_id: NodeId, is_place: bool, span: Span): Unit throws LoweringError {
    let idx = try builder.pop_value(span)
    let base = if is_place {
        try storage_place(mut builder, source, parsed, checked, expressions, signature, base_id)
    } else {
        try builder.pop_value(span)
    }
    let present(fact) = expressions.expression(id) else { throw LoweringError.Inconsistent(span) }
    let present(elem_ty) = value_type(mut builder.types, fact) else { throw LoweringError.Inconsistent(span) }
    let base = if let present((rp, _)) = builder.types.region_product_of(base.value_type) {
        let place_ty = builder.types.place(Pointee.Product(rp), PointerAccess.Read)
        builder.emit_value(Operation.Ext(ExtOp.make(3u8, place_ty, base.slot)), place_ty, span)
        try builder.pop_value(span)
    } else { base }
    let by_address = builder.types.is_read_place(base.value_type) || base.value_type.is(builder.types.place(Pointee.Product(product), PointerAccess.Mut)) ||
        (if let present(pt) = builder.types.pointer_of(base.value_type), let Pointee.Product(pp) = pt.pointee { pp.is(product) } else { false })
    if let present(CopyPayload.Product(payload)) = builder.types.optional_payload_of(elem_ty), owns_value(checked, builder.types, elem_ty) {
        let (elem_ptr, _) = try emit_collection_index(mut builder, checked, product, base, by_address, idx, elem_ty, span)
        let cell = builder.types.optional_cell(payload, PointerAccess.Mut)
        builder.emit_value(Operation.Ext(ExtOp.make(3u8, cell, elem_ptr.slot)), cell, span)
        return
    }
    if let present(p) = builder.types.read_product_place(elem_ty) {
        let prod_ty = builder.types.product_data(p)
        let (elem_ptr, _) = try emit_collection_index(mut builder, checked, product, base, by_address, idx, prod_ty, span)
        builder.emit_value(Operation.Ext(ExtOp.make(3u8, elem_ty, elem_ptr.slot)), elem_ty, span)
        return
    }
    if let present(p) = builder.types.product_of(elem_ty), owns_value(checked, builder.types, elem_ty) {
        let (elem_ptr, _) = try emit_collection_index(mut builder, checked, product, base, by_address, idx, elem_ty, span)
        let rp = builder.types.place(Pointee.Product(p), PointerAccess.Read)
        builder.emit_value(Operation.Ext(ExtOp.make(3u8, rp, elem_ptr.slot)), rp, span)
        return
    }
    if let present(e) = builder.types.enumeration_of(elem_ty), owns_value(checked, builder.types, elem_ty) {
        let (elem_ptr, _) = try emit_collection_index(mut builder, checked, product, base, by_address, idx, elem_ty, span)
        let re = builder.types.place(Pointee.Enumeration(e), PointerAccess.Read)
        builder.emit_value(Operation.Ext(ExtOp.make(3u8, re, elem_ptr.slot)), re, span)
        return
    }
    let (elem_ptr, _) = try emit_collection_index(mut builder, checked, product, base, by_address, idx, elem_ty, span)
    builder.emit_value(Operation.Ext(ExtOp.make(5u8, elem_ty, elem_ptr.slot)), elem_ty, span)
}

fn unwrap_byte_list_chain(read checked: List<CheckedModule>, read types: nylon_types.TypeStore, start: ProductId): List<ProductId>? {
    var chain = List<ProductId>()
    var cur = start
    var depth = 0usize
    while depth < 4usize {
        let cur_m = cur.module_index
        let cur_i = cur.index
        chain.push(ProductId(cur_m, cur_i))
        let cf = read checked[cur_m].products[cur_i].fields
        if cf.len() == 4usize, let present(fpt) = types.field_pointer_of(cf[0usize].field_type),
            let Pointee.Scalar(Scalar.U8) = fpt.pointee {
            return present(take chain)
        }
        if cf.len() == 1usize, let FieldType.Store(ft0) = cf[0usize].field_type,
            let present(inner) = types.product_of(DataType.Store(ft0)) {
            cur = inner
            depth += 1usize
        } else { break }
    }
    none
}

fn lower_function(read sources: List<SourceModule>, owner: usize, read expressions: BodyFacts, read signature: frontend.Function,
    read checked: List<CheckedModule>, mut store: nylon_types.TypeStore, read arrays: Map<usize, usize>,
    take async_setup: (CoroutinePlan, ProductId, EnumId, DataType?, List<DataType>, DataType)? = none,
    closure_env: ProductId? = none): Function throws LoweringError {
    let source = source_file(sources, owner)
    let parsed = read source.syntax
    let span = parsed.nodes[signature.body.index as usize].span
    let constructed = if signature.result_source.is_none() && parsed.nodes[signature.declaration.index as usize].kind.is(NodeKind.Constructor),
        let present(id) = store.mut_product_place(signature.result) {
        present(id)
    } else { none }
    let param_slots = if let present(setup) = async_setup.as_view() { setup.4.len() } else { signature.parameters.len() }
    var local_indices = List<usize?>()
    local_indices.resize(signature.local_count + param_slots, none)
    let split_targets = places.split_bindings(source, parsed, expressions, signature.local_count)
    let cell_products = places.collect_cell_products(sources, checked)
    var builder = Builder(List<PendingBlock>(), 0usize, List<Value>(), List<LocalValue>(), take local_indices,
        List<Work>(), List<LoopFrame>(), none, List<OwnedRoot>(), take split_targets, Map<usize, (usize, usize, usize)>(),
        Map<usize, (usize, usize)>(), Set<usize>(), 0x4000_0000usize, false,
        List<usize>(), take cell_products, none, none, DataType.from_scalar(Scalar.Unit), mut store)
    let _ = builder.add_block(List<DataType>(), span)
    if let present(cursor) = expressions.variadic_cursor {
        let cursor_type = builder.types.va_list_data()
        let initial = try emit_zero_value(mut builder, checked, cursor_type, span)
        builder.values.push(initial)
        try builder.protect(cursor_type, span)
        let cursor_root = try builder.pop_value(span)
        let present(root) = cursor_root.root else { throw LoweringError.Inconsistent(span) }
        let place = try builder.read_value(cursor_root, span, true)
        builder.emit(Operation.Ext(ExtOp.make(50u8, DataType.from_scalar(Scalar.Unit), place.slot)), Scalar.Unit, span)
        let _ = try builder.pop_value(span)
        try builder.bind_raw(cursor, cursor_root, span, true)
    }
    match take async_setup {
        present((plan, coro_id, poll_enum, body_error, body_params, body_result)) => {
            try init_async_entry(mut builder, expressions, signature, take plan, coro_id, poll_enum,
                body_error, take body_params, body_result, span)
        },
        none => {
            for index in 0usize..signature.parameters.len() {
                let ty = signature.parameters[index]
                if owns_value(checked, builder.types, ty) { let _ = builder.new_root(ty, present(index)) }
            }
            var root = 0usize
            for index in 0usize..signature.parameters.len() {
                let ty = signature.parameters[index]
                if index == 0usize, let present(env_id) = closure_env {
                    let env_fields = read checked[env_id.module_index].products[env_id.index].fields
                    if owns_value(checked, builder.types, ty) {
                        let env_root = root
                        root += 1usize
                        if !env_fields.is_empty() {
                            let parts = try patterns.split_owned_product(mut builder, checked, env_id, env_root, span)
                            for fi in 0usize..parts.len() {
                                let part = parts[fi]
                                let stored = if expressions.local_is_addressed(fi) && part.root.is_none() &&
                                    builder.types.stored_type(part.value_type).is_none() && builder.types.as_place(part.value_type).is_present() {
                                    try builder.address(part, span)
                                    try builder.pop_value(span)
                                } else { part }
                                try builder.bind_maybe_split(expressions, checked, fi, stored, span)
                            }
                        }
                    } else if !env_fields.is_empty() {
                        builder.emit_value(Operation.Parameter(0usize), ty, span)
                        let env_val = try builder.pop_value(span)
                        // A `mut` environment arrives as its place; a copyable or taken one
                        // arrives by value and is addressed so its fields can be loaded.
                        let env_place = if builder.types.stored_type(ty).is_present() || builder.types.pointer_of(ty).is_present() {
                            env_val
                        } else {
                            try builder.address(env_val, span)
                            try builder.pop_value(span)
                        }
                        for fi in 0usize..env_fields.len() {
                            let fty = try patterns.field_data_type(mut builder.types, env_fields[fi].field_type, span)
                            builder.emit_value(Operation.LoadField(env_id, fi, env_place.slot), fty, span)
                            let fv = try builder.pop_value(span)
                            let stored = if expressions.local_is_addressed(fi) &&
                                builder.types.stored_type(fv.value_type).is_none() && builder.types.as_place(fv.value_type).is_present() {
                                try builder.address(fv, span)
                                try builder.pop_value(span)
                            } else { fv }
                            try builder.bind_maybe_split(expressions, checked, fi, stored, span)
                        }
                    }
                    continue
                }
                if owns_value(checked, builder.types, ty) {
                    let value = Value(0usize, ty, present(root))
                    root += 1usize
                    try builder.bind_maybe_split(expressions, checked, signature.local_count + index, value, span)
                } else if expressions.parameter_is_taken(index) {
                    builder.emit_value(Operation.Parameter(index), ty, span)
                    let value = try builder.pop_value(span)
                    try builder.bind(expressions, signature.local_count + index, value, span, true)
                }
            }
            for index in 0usize..signature.parameters.len() {
                if !expressions.parameter_is_addressed(index) || builder.types.as_place(signature.parameters[index]).is_none() { continue }
                builder.emit_value(Operation.Parameter(index), signature.parameters[index], span)
                let input = try builder.pop_value(span)
                try builder.address(input, span)
                let place = try builder.pop_value(span)
                try builder.bind(expressions, signature.local_count + index, place, span)
            }
        }
    }
    let parameter_locals = builder.locals.len()
    builder.work.push(Work.Evaluate(signature.body))
    while let present(task) = builder.work.pop() {
        if builder.blocks[builder.current].terminator.is_present() {
            match task {
                Work.Enter(block) => builder.enter(block),
                Work.EnterReadArm(block, prefix) => builder.enter(block, prefix),
                Work.LeaveScope(size, at) => builder.leave_scope(size, at, false),
                Work.LeaveScopeKeep(size) => builder.leave_scope(size, span, false),
                Work.ForStep(at, inclusive) => { try builder.advance_range(at, inclusive) },
                Work.LoopEnd(at) => {
                    let present(frame) = builder.loops.pop() else { throw LoweringError.Inconsistent(at) }
                    if let present(exit) = frame.exit {
                        builder.enter(exit)
                        if !frame.value_exit { builder.emit(Operation.Unit, Scalar.Unit, at) }
                    }
                },
                _ => {}
            }
            continue
        }
        match task {
            Work.Evaluate(id) => {
                if !schedule_erasure(mut builder, expressions, id, parsed.nodes[id.index as usize].span) {
                    try evaluate(mut builder, sources, source, expressions, signature, checked, id)
                }
            },
            Work.EvaluateDirect(id) => { try evaluate(mut builder, sources, source, expressions, signature, checked, id) },
            Work.MoveLocal(slot) => builder.blocks[builder.current].locals.push(LocalEvent.Move(slot)),
            Work.LoadView(at) => {
                let value = try builder.pop_value(at)
                if let present((_, _)) = builder.types.scalar_place(value.value_type) {
                    let loaded = try builder.load(value, at)
                    builder.values.push(loaded)
                } else if let present(pointer) = builder.types.pointer_of(value.value_type) {
                    let elem_dt = builder.types.pointee_value_type(pointer.pointee)
                    builder.emit_value(Operation.Ext(ExtOp.make(5u8, elem_dt, value.slot)), elem_dt, at)
                } else { builder.values.push(value) }
            },
            Work.Erase(argument, at) => {
                let value = try builder.pop_value(at)
                let present(erasure) = expressions.erasure(argument) else { throw LoweringError.Inconsistent(at) }
                let owner_pair: (ProductId, ProductId)? = erasure.owner
                if let present(pair) = owner_pair, let present(table) = erasure.table.as_view() {
                    try unsize_owner(mut builder, checked, value, pair.0, pair.1, table, at)
                } else if let present(table) = erasure.table.as_view() {
                    let shape = table.shape
                    builder.emit_value(Operation.EraseView(table.duplicate(), value.slot), builder.types.erased_data(shape), at)
                } else {
                    let path = read erasure.path
                        var current = value
                        for parent in path.as_slice() {
                            let present(shape) = builder.types.erased_of(current.value_type) else { throw LoweringError.Inconsistent(at) }
                            let next = checked[0usize].erased_shapes[shape].parents[parent]
                            builder.emit_value(Operation.ErasedUpcast(current.slot, parent), builder.types.erased_data(next), at)
                            current = try builder.pop_value(at)
                        }
                        builder.values.push(current)
                }
            },
            Work.Borrow(argument, at, writable) => {
                match argument {
                    MutArgument.Local(id, operand) => {
                        let position = try builder.local_position(id, at)
                        let place = builder.locals[position].value
                        if expressions.local_is_taken(id) || place.root.is_present() {
                            builder.blocks[builder.current].locals.push(LocalEvent.Read(id, operand))
                        }
                        let address = try builder.read_value(place, at, writable || expressions.local_is_addressed(id))
                        if address.root.is_none() && builder.types.stored_type(address.value_type).is_none() && builder.types.as_place(address.value_type).is_present() {
                            try builder.address(address, at)
                        } else {
                            builder.values.push(address)
                        }
                    },
                    MutArgument.Parameter(index) => {
                        let place = try parameter_value(mut builder, expressions, signature, index, at)
                        let address = try builder.read_value(place, at, writable)
                        builder.values.push(address)
                    },
                    MutArgument.StaticScalar(index, scalar) =>
                        builder.emit_value(Operation.StaticAddress(StaticId(index)), builder.types.place(Pointee.Scalar(scalar), PointerAccess.Read), at),
                    MutArgument.AtomicPlace(node) => builder.work.push(Work.Evaluate(node)),
                    MutArgument.Projected(id) => {
                        let place = try storage_place(mut builder, source, parsed, checked, expressions, signature, id, writable)
                        builder.values.push(place)
                    },
                    MutArgument.Temporary(id) => {
                        builder.work.push(Work.BorrowTemporary(at))
                        builder.work.push(Work.EvaluateDirect(id))
                    }
                }
            },
            Work.BorrowTemporary(at) => {
                let value = try builder.pop_value(at)
                if value.root.is_present() {
                    let addr = try builder.read_value(value, at)
                    builder.values.push(addr)
                } else if builder.types.stored_type(value.value_type).is_present() {
                    builder.values.push(value)
                } else if builder.types.pointer_of(value.value_type).is_present() {
                    builder.values.push(value)
                } else if builder.types.read_byte_product_of(value.value_type).is_present() || builder.types.region_product_of(value.value_type).is_present() {
                    builder.values.push(value)
                } else if builder.types.is_text_data(value.value_type) || builder.types.is_byte_view_data(value.value_type) {
                    builder.values.push(value)
                } else { try builder.address(value, at) }
            },
            Work.ByteArrayView(site, writable, descriptor, at) => {
                let address = try builder.pop_value(at)
                let present(addr_stored) = builder.types.stored_type(address.value_type) else {
                    throw LoweringError.Inconsistent(at)
                }
                let present(array) = builder.types.array_of(addr_stored) else {
                    throw LoweringError.Inconsistent(at)
                }
                let backing = SliceBacking.Temporary(site)
                let ty = if let present(id) = descriptor { builder.types.exclusive_byte_descriptor(id, backing) } else { builder.types.backing_byte_view(backing, writable) }
                builder.emit_value(Operation.ByteArrayView(site, array.count, address.slot, writable, descriptor), ty, at)
            },
            Work.ByteSliceReborrow(site, parameter, writable, descriptor, at) => {
                let source = try parameter_value(mut builder, expressions, signature, parameter, at)
                let backing = SliceBacking.Temporary(site)
                let ty = if let present(id) = descriptor { builder.types.exclusive_byte_descriptor(id, backing) } else { builder.types.backing_byte_view(backing, writable) }
                builder.emit_value(Operation.ByteSliceReborrow(site, source.slot, writable, descriptor), ty, at)
            },
            Work.ClosureParameter(slot, at) => {
                let input = try builder.pop_value(at)
                try builder.bind(expressions, slot, input, at)
            },
            Work.Unit(at) => builder.emit(Operation.Unit, Scalar.Unit, at),
            Work.Boolean(value, at) => builder.emit(Operation.Boolean(value), Scalar.Bool, at),
            Work.Discard(at) => {
                let value = try builder.pop_value(at)
                builder.drop_value(value, at)
            },
            Work.DropRoot(root, at) => {
                builder.blocks[builder.current].instructions.push(Instruction(Operation.DropOwned(root), at))
            },
            Work.ForgetRoot(root, at) => {
                builder.emit_value(Operation.MoveOwned(root), builder.owned[root].value_type, at)
                let mv = try builder.pop_value(at)
                builder.emit(Operation.Ext(ExtOp.make(24u8, DataType.from_scalar(Scalar.Unit), mv.slot)), Scalar.Unit, at)
                let _ = try builder.pop_value(at)
            },
            Work.LeaveScope(size, at) => builder.leave_scope(size, at, true),
            Work.LeaveScopeKeep(size) => builder.leave_scope(size, span, false),
            Work.Return(at) => {
                if constructed.is_none() {
                    let val = try builder.pop_value(at)
                    let converted = try coerce_value_to(mut builder, checked, val, signature.result, at)
                    builder.values.push(converted)
                }
                try builder.finish_result(constructed, at)
            },
            Work.Raise(at) => {
                let error = try builder.pop_value(at)
                try builder.finish(error, true, at)
            },
            Work.UnwrapOutcome(at) => { try lower_unwrap_outcome(mut builder, checked, at) },
            Work.Await(id) => { try lower_await(mut builder, parsed, expressions, checked, id) },
            Work.ConstructOutcome(outcome, failed, at) => {
                var operand = try builder.pop_value(at)
                let target_ty = if failed { builder.types.effect_value_type(outcome.err) } else { builder.types.effect_value_type(outcome.ok) }
                if operand.root.is_none() && !operand.value_type.is(target_ty) {
                    operand = try coerce_value_to(mut builder, checked, operand, target_ty, at)
                }
                let operand = try builder.take_value(operand, at)
                let outcome_ty = builder.types.outcome_data(outcome)
                builder.emit_value(Operation.ConstructOutcome(outcome, failed, operand.slot), outcome_ty, at)
                if owns_value(checked, builder.types, outcome_ty) { try builder.protect(outcome_ty, at) }
            },
            Work.BlackBox(id) => {
                let at = parsed.nodes[id.index as usize].span
                let present(fact) = expressions.expression(id) else { throw LoweringError.Inconsistent(at) }
                let present(ty) = value_type(mut builder.types, fact) else { throw LoweringError.Inconsistent(at) }
                let input = try builder.pop_value(at)
                if !ty.is(input.value_type) { throw LoweringError.Inconsistent(at) }
                let operand = try builder.take_value(input, at)
                builder.emit_value(Operation.BlackBox(ty, operand.slot), ty, at)
                if owns_value(checked, builder.types, ty) { try builder.protect(ty, at) }
            },
            Work.ConstructPresent(payload, at) => {
                var operand = try builder.pop_value(at)
                if let CopyPayload.ReadProduct(p) = payload {
                    if operand.root.is_present() {
                        operand = try builder.read_value(operand, at, false)
                    } else if operand.value_type.is(builder.types.product_data(p)) {
                        try builder.address(operand, at)
                        operand = try builder.pop_value(at)
                    }
                } else if let CopyPayload.ReadEnumeration(e) = payload {
                    if operand.root.is_present() {
                        operand = try builder.read_value(operand, at, false)
                    } else if operand.value_type.is(builder.types.enumeration_data(e)) {
                        try builder.address(operand, at)
                        operand = try builder.pop_value(at)
                    }
                } else if let present(st) = builder.types.stored_type(operand.value_type), st.is(builder.types.copy_value_type(payload)) {
                    let cp_ty = builder.types.copy_value_type(payload)
                    builder.emit_value(Operation.Ext(ExtOp.make(5u8, cp_ty, operand.slot)), cp_ty, at)
                    operand = try builder.pop_value(at)
                } else if operand.root.is_none() && !operand.value_type.is(builder.types.copy_value_type(payload)) {
                    let cp_ty = builder.types.copy_value_type(payload)
                    operand = try coerce_value_to(mut builder, checked, operand, cp_ty, at)
                }
                let operand = try builder.take_value(operand, at)
                let ty = builder.types.optional_data(payload)
                builder.emit_value(Operation.ConstructOptional(payload, present(operand.slot)), ty, at)
                if owns_value(checked, builder.types, ty) { try builder.protect(ty, at) }
            },
            Work.BindPayload(_, _) | Work.StageArmPayloads(_) | Work.LoadStagedPayload(_) =>
                try lower_pattern_work(mut builder, task, source, parsed, expressions, checked, signature),
            Work.BindOwnedPayload(_, _, _) =>
                try lower_pattern_work(mut builder, task, source, parsed, expressions, checked, signature),
            Work.BindTuplePattern(_) =>
                try lower_pattern_work(mut builder, task, source, parsed, expressions, checked, signature),
            Work.BindNestedPattern(_, _, _, _, _) =>
                try lower_pattern_work(mut builder, task, source, parsed, expressions, checked, signature),
            Work.BindOwnedTuplePattern(_, _) =>
                try lower_pattern_work(mut builder, task, source, parsed, expressions, checked, signature),
            Work.Bind(_) =>
                try lower_pattern_work(mut builder, task, source, parsed, expressions, checked, signature),
            Work.Assembly(_) =>
                try lower_place_work(mut builder, task, source, parsed, expressions, checked, signature, arrays),
            Work.Assign(id) => { try lower_assignment(mut builder, source, parsed, expressions, signature, checked, id) },
            Work.Enter(block) => builder.enter(block),
            Work.Jump(block) => {
                let result = builder.blocks[block].result_root
                let at = builder.blocks[block].span
                if let present(owner) = result, let present(root) = owner.root {
                    let value = try builder.pop_value(at)
                    var raw = try builder.take_value(value, at)
                    if let present(ep) = builder.types.product_of(owner.value_type), let present(ap) = builder.types.product_of(raw.value_type), !ep.is(ap) {
                        let efields = read checked[ep.module_index].products[ep.index].fields
                        let afields = read checked[ap.module_index].products[ap.index].fields
                        if efields.len() == afields.len() {
                            var parts = with_capacity<usize>(efields.len())
                            for fi in 0usize..efields.len() {
                                let fdt = try field_data_type(mut builder.types, afields[fi].field_type, at)
                                builder.emit_value(Operation.Project(ap, fi, raw.slot), fdt, at)
                                parts.push((try builder.pop_value(at)).slot)
                            }
                            builder.emit_value(Operation.Construct(ep, take parts), owner.value_type, at)
                            raw = try builder.pop_value(at)
                        }
                    }
                    builder.blocks[builder.current].instructions.push(Instruction(Operation.InitOwned(root, raw.slot), at))
                } else if !builder.blocks[block].parameters.is_empty() && !builder.values.is_empty() {
                    let pcount = builder.blocks[block].parameters.len()
                    var arg_count = 0usize
                    for lb in builder.locals.as_slice() {
                        if lb.value.root.is_none() { arg_count += 1usize }
                    }
                    for vv in builder.values.as_slice() {
                        if vv.root.is_none() { arg_count += 1usize }
                    }
                    if arg_count == pcount {
                        let exp_ty = builder.blocks[block].parameters[pcount - 1usize]
                        let top = builder.values[builder.values.len() - 1usize]
                        if top.root.is_none() && !top.value_type.is(exp_ty) {
                            let popped = try builder.pop_value(at)
                            let converted = try coerce_value_to(mut builder, checked, popped, exp_ty, at)
                            builder.values.push(converted)
                        }
                    } else if arg_count + 1usize == pcount {
                        let top = builder.values[builder.values.len() - 1usize]
                        if top.root.is_present() {
                            let exp_ty = builder.blocks[block].parameters[pcount - 1usize]
                            let popped = try builder.pop_value(at)
                            let unpacked = if builder.types.stored_type(exp_ty).is_present() {
                                try builder.read_value(popped, at, !builder.types.is_read_place(exp_ty))
                            } else {
                                try builder.take_value(popped, at)
                            }
                            let converted = try coerce_value_to(mut builder, checked, unpacked, exp_ty, at)
                            builder.values.push(converted)
                        }
                    }
                }
                let edge = builder.edge(block)
                builder.close(Terminator.Jump(take edge))
            },
            Work.Binary(_) => try lower_value_work(mut builder, task, sources, source, parsed, expressions, checked),
            Work.Negate(_) => try lower_value_work(mut builder, task, sources, source, parsed, expressions, checked),
            Work.UnaryOperator(_, _) => try lower_value_work(mut builder, task, sources, source, parsed, expressions, checked),
            Work.CompoundOperator(_, _) => try lower_value_work(mut builder, task, sources, source, parsed, expressions, checked),
            Work.Complement(span) => {
                let operand = try builder.pop_value(span)
                let scalar = try operand.scalar(span)
                if scalar.is(Scalar.Bool) {
                    builder.emit(Operation.Boolean(false), scalar, span)
                    let zero = try builder.pop_value(span)
                    builder.emit(Operation.Compare(Comparison.Equal, scalar, operand.slot, zero.slot), scalar, span)
                } else {
                    let width = scalar.integer_width()
                    if width == 0u32 { throw LoweringError.Inconsistent(span) }
                    builder.emit(Operation.Integer(scalar, scalar.integer_mask()), scalar, span)
                    let mask = try builder.pop_value(span)
                    builder.emit(Operation.Bitwise(Bitwise.Xor, scalar, operand.slot, mask.slot), scalar, span)
                }
            },
            Work.Cast(_) => try lower_value_work(mut builder, task, sources, source, parsed, expressions, checked),
            Work.Call(_, _) => try lower_value_work(mut builder, task, sources, source, parsed, expressions, checked),
            Work.StackSlice(_, _) =>
                try lower_value_work(mut builder, task, sources, source, parsed, expressions, checked),
            Work.FormatRecipe(_) =>
                try lower_value_work(mut builder, task, sources, source, parsed, expressions, checked),
            Work.CallWithArrays(_, _) =>
                try lower_value_work(mut builder, task, sources, source, parsed, expressions, checked),
            Work.IntegerMethod(_, _) =>
                try lower_value_work(mut builder, task, sources, source, parsed, expressions, checked),
            Work.IntegerBigEndianBytes(_) =>
                try lower_value_work(mut builder, task, sources, source, parsed, expressions, checked),
            Work.PointerMethod(id) => { try lower_pointer_method(mut builder, parsed, expressions, id) },
            Work.PtrIntrinsic(id) => { try lower_ptr_intrinsic(mut builder, source, parsed, checked, expressions, signature, id) },
            Work.ListIndex(_, _, _, _, _) =>
                try lower_place_work(mut builder, task, source, parsed, expressions, checked, signature, arrays),
            Work.ToVec(push_fn, id, span) => {
                try lower_to_vec(mut builder, parsed, checked, expressions, push_fn, id, span)
            },
            Work.Project(_) =>
                try lower_place_work(mut builder, task, source, parsed, expressions, checked, signature, arrays),
            Work.SliceLength(_, _) =>
                try lower_place_work(mut builder, task, source, parsed, expressions, checked, signature, arrays),
            Work.SliceIndex(_, _) =>
                try lower_place_work(mut builder, task, source, parsed, expressions, checked, signature, arrays),
            Work.PartitionPoint(_, _, _, _) | Work.PartitionStep(_, _, _, _, _) =>
                try control_flow.lower_partition(mut builder, checked, task),
            Work.ArrayTryFrom(_, _, _, _) =>
                try control_flow.lower_partition(mut builder, checked, task),
            Work.SortSlice(_, _, _, _, _, _, _, _) | Work.SortKeyFirst(_, _, _, _, _, _, _, _) | Work.SortFinishCompare(_, _, _, _, _, _, _) =>
                try control_flow.lower_partition(mut builder, checked, task),
            Work.SortStableKeyFirst(_, _, _, _, _, _, _) | Work.SortStableFinish(_, _, _, _, _) =>
                try control_flow.lower_partition(mut builder, checked, task),
            Work.SortCacheStart(_, _, _, _, _, _, _) | Work.SortCacheKey(_, _, _, _, _) | Work.SortStableCached(_, _, _, _, _) =>
                try control_flow.lower_partition(mut builder, checked, task),
            Work.RetainCollection(_, _, _, _, _, _) | Work.RetainStep(_, _, _, _, _, _) | Work.ResizeWith(_, _, _, _, _) | Work.ResizeGrowStep(_, _, _, _, _, _) =>
                try control_flow.lower_partition(mut builder, checked, task),
            Work.StaticArrayIndex(_, _) | Work.StaticArrayView(_, _) =>
                try lower_place_work(mut builder, task, source, parsed, expressions, checked, signature, arrays),
            Work.ArrayLiteral(_) =>
                try lower_aggregate_work(mut builder, task, source, parsed, expressions, checked),
            Work.ArrayIndex(_, _) =>
                try lower_place_work(mut builder, task, source, parsed, expressions, checked, signature, arrays),
            Work.BytePointer(_) =>
                try lower_place_work(mut builder, task, source, parsed, expressions, checked, signature, arrays),
            Work.SliceRange(_, _, _, _, _) =>
                try lower_place_work(mut builder, task, source, parsed, expressions, checked, signature, arrays),
            Work.Chain(id, position) => {
                let item = parsed.nodes[id.index as usize]
                if position >= item.children.end { throw LoweringError.Inconsistent(item.span) }
                if position + 1u32 < item.children.end {
                    builder.work.push(Work.SelectChain(id, position + 1u32))
                }
                builder.work.push(Work.Evaluate(parsed.children[position as usize]))
            },
            Work.SelectIf(id) => {
                let item = parsed.nodes[id.index as usize]
                let present(fact) = expressions.expression(id) else { throw LoweringError.Inconsistent(item.span) }
                let yes = Work.Evaluate(child(parsed, item, 1))
                let no = if item.children.end - item.children.begin == 3u32 {
                    Work.Evaluate(child(parsed, item, 2))
                } else { Work.Unit(item.span) }
                if let present(literal) = frontend.literal_condition(source, child(parsed, item, 0)) {
                    let _ = try builder.pop_value(item.span)
                    builder.work.push(if literal { yes } else { no })
                } else {
                    var result = value_type(mut builder.types, fact)
                    // An if choosing between borrowed products joins the borrow, not an owned copy.
                    if let present(res_ty) = result, let present(pid) = builder.types.product_of(res_ty), item.children.end - item.children.begin == 3u32,
                        let present(yes_view) = branch_view(builder.types, parsed, expressions, child(parsed, item, 1)), let present(yes_id) = builder.types.read_product_place(yes_view),
                        let present(no_view) = branch_view(builder.types, parsed, expressions, child(parsed, item, 2)), let present(no_id) = builder.types.read_product_place(no_view),
                        yes_id.is(pid) && no_id.is(pid) {
                        result = present(builder.types.place(Pointee.Product(pid), PointerAccess.Read))
                    }
                    let owned = if let present(ty) = result { owns_value(checked, builder.types, ty) } else { false }
                    try builder.select(yes, no, result, item.span, owned)
                }
            },
            Work.SelectIfOptional(id, binding_index) => {
                try lower_if_optional(mut builder, source, parsed, expressions, checked, id, binding_index)
            },
            Work.OptionalMember(owner, member, at) => {
                var input = try builder.pop_value(at)
                let field_dt = try field_data_type(mut builder.types, checked[owner.module_index].products[owner.index].fields[member].field_type, at)
                let present(carried) = builder.types.copy_payload(field_dt) else { throw LoweringError.Inconsistent(at) }
                let result_ty = builder.types.optional_data(carried)
                let field_owned = owns_value(checked, builder.types, field_dt)
                let result_owned = owns_value(checked, builder.types, result_ty)
                let joined = builder.continuation(present(result_ty), at, result_owned)
                let missed = builder.continuation(none, at)
                var borrowed = false
                var moved = false
                var destination: usize? = none
                loop {
                    let present(payload) = builder.types.optional_payload_of(input.value_type) else { throw LoweringError.Inconsistent(at) }
                    let nested = if let CopyPayload.Store(tid) = payload { builder.types.optional_payload(tid).is_present() } else { false }
                    if field_owned && input.root.is_none() && owns_value(checked, builder.types, input.value_type) {
                        let ty = input.value_type
                        builder.values.push(input)
                        try builder.protect(ty, at)
                        input = try builder.pop_value(at)
                    }
                    let ty = builder.types.copy_value_type(payload)
                    borrowed = !field_owned && !nested && input.root.is_present() && (if let CopyPayload.Product(p) = payload {
                        owns_value(checked, builder.types, builder.types.product_data(p))
                    } else { false })
                    moved = field_owned && !nested && input.root.is_present() && (if let CopyPayload.Product(_) = payload { true } else { false })
                    destination = if field_owned && input.root.is_present() { builder.new_root(ty).root } else { none }
                    let matched = if destination.is_present() {
                        builder.continuation(none, at)
                    } else if borrowed, let CopyPayload.Product(p) = payload {
                        let place = builder.types.place(Pointee.Product(p), PointerAccess.Read)
                        builder.continuation(none, at, false, alloc.vec.from_array([place]))
                    } else { builder.continuation(present(ty), at) }
                    let taken = builder.edge(matched)
                    let skipped = builder.edge(missed)
                    if borrowed {
                        try builder.borrow_owned_optional(input, at)
                        input = try builder.pop_value(at)
                        builder.close(Terminator.BranchOptionalCell(owner, input.slot, take taken, take skipped))
                    } else if let present(source) = input.root, let present(dest) = destination {
                        builder.close(Terminator.SwitchOwnedOptional(payload, source, dest, take taken, take skipped))
                    } else {
                        if input.root.is_present() { input = try builder.read_value(input, at, false) }
                        builder.close(Terminator.SwitchOptional(payload, input.slot, take taken, take skipped))
                    }
                    if borrowed { builder.enter(matched, 1usize) } else { builder.enter(matched) }
                    if !nested {
                        if moved { break }
                        input = try builder.pop_value(at)
                        break
                    }
                    if let present(dest) = destination { input = Value(0usize, ty, present(dest)) }
                    else { input = try builder.pop_value(at) }
                }
                var field = if moved {
                    let present(root) = destination else { throw LoweringError.Inconsistent(at) }
                    let parts = try patterns.split_owned_product(mut builder, checked, owner, root, at)
                    for fi in 0usize..parts.len() {
                        if fi != member { builder.drop_value(parts[fi], at) }
                    }
                    parts[member]
                } else {
                    if builder.types.product_of(input.value_type).is_present() {
                        try builder.address(input, at)
                        input = try builder.pop_value(at)
                    } else if !borrowed && owns_value(checked, builder.types, input.value_type) {
                        let ty = input.value_type
                        builder.values.push(input)
                        try builder.protect(ty, at)
                        input = try builder.pop_value(at)
                        input = try builder.read_value(input, at, false)
                    }
                    builder.emit_value(Operation.LoadField(owner, member, input.slot), field_dt, at)
                    try builder.pop_value(at)
                }
                if field_owned { field = try builder.take_value(field, at) }
                builder.emit_value(Operation.ConstructOptional(carried, present(field.slot)), result_ty, at)
                if result_owned {
                    let raw = try builder.pop_value(at)
                    let present(result) = builder.blocks[joined].result_root else { throw LoweringError.Inconsistent(at) }
                    let present(root) = result.root else { throw LoweringError.Inconsistent(at) }
                    builder.blocks[builder.current].instructions.push(Instruction(Operation.InitOwned(root, raw.slot), at))
                }
                let yes = builder.edge(joined)
                builder.close(Terminator.Jump(take yes))
                builder.enter(missed)
                builder.emit_value(Operation.ConstructOptional(carried, none), result_ty, at)
                if result_owned {
                    let raw = try builder.pop_value(at)
                    let present(result) = builder.blocks[joined].result_root else { throw LoweringError.Inconsistent(at) }
                    let present(root) = result.root else { throw LoweringError.Inconsistent(at) }
                    builder.blocks[builder.current].instructions.push(Instruction(Operation.InitOwned(root, raw.slot), at))
                }
                let no = builder.edge(joined)
                builder.close(Terminator.Jump(take no))
                builder.enter(joined)
            },
            Work.SelectOptionalOr(default_id, at) => {
                let input = try builder.pop_value(at)
                let present(payload) = builder.types.optional_payload_of(input.value_type) else { throw LoweringError.Inconsistent(at) }
                let ty = builder.types.copy_value_type(payload)
                let owned = owns_value(checked, builder.types, ty)
                let joined = builder.continuation(present(ty), at, owned)
                if let present(src_root) = input.root {
                    let present(owner) = builder.blocks[joined].result_root else { throw LoweringError.Inconsistent(at) }
                    let present(dest_root) = owner.root else { throw LoweringError.Inconsistent(at) }
                    let matched = builder.continuation(none, at)
                    let missed = builder.continuation(none, at)
                    let taken = builder.edge(matched)
                    let skipped = builder.edge(missed)
                    builder.close(Terminator.SwitchOwnedOptional(payload, src_root, dest_root, take taken, take skipped))
                    builder.enter(matched)
                    let yes = builder.edge(joined)
                    builder.close(Terminator.Jump(take yes))
                    builder.work.push(Work.Enter(joined))
                    builder.work.push(Work.Jump(joined))
                    builder.work.push(Work.Evaluate(default_id))
                    builder.enter(missed)
                    continue
                }
                let matched = builder.continuation(present(ty), at)
                let missed = builder.continuation(none, at)
                let taken = builder.edge(matched)
                let skipped = builder.edge(missed)
                builder.close(Terminator.SwitchOptional(payload, input.slot, take taken, take skipped))
                builder.enter(matched)
                let yes = builder.edge(joined)
                builder.close(Terminator.Jump(take yes))
                builder.work.push(Work.Enter(joined))
                builder.work.push(Work.Jump(joined))
                builder.work.push(Work.Evaluate(default_id))
                builder.enter(missed)
            },
            Work.IfClause(id, cond_id, position, end, alternative, joined, mark) => {
                let item = parsed.nodes[id.index as usize]
                if position == end {
                    if let present(block) = joined { builder.work.push(Work.Jump(block)) }
                    builder.work.push(Work.LeaveScope(mark, item.span))
                    builder.work.push(Work.Evaluate(child(parsed, item, 1)))
                } else {
                    let clause = parsed.children[position as usize]
                    let cnode = parsed.nodes[clause.index as usize]
                    builder.work.push(Work.IfGuard(id, cond_id, position, end, alternative, joined, mark))
                    if cnode.kind.is(NodeKind.Binding) {
                        builder.work.push(Work.Evaluate(clause))
                    } else if cnode.kind.is(NodeKind.Condition) {
                        let rhs = child(parsed, cnode, 1usize)
                        let rnode = parsed.nodes[rhs.index as usize]
                        if rnode.kind.is(NodeKind.Tuple) && expressions.expression(rhs).is_none() {
                            var pos = rnode.children.end
                            while pos > rnode.children.begin {
                                pos -= 1u32
                                builder.work.push(Work.Evaluate(parsed.children[pos as usize]))
                            }
                        } else if rnode.kind.is(NodeKind.Name),
                            let present(rf) = expressions.expression(rhs),
                            let present(slot_id) = match rf.binding {
                                present(Binding.TakeOwned(r_param, r_idx)) => present(if r_param { signature.local_count + r_idx } else { r_idx }),
                                present(Binding.TakeLocal(r_idx)) => present(r_idx),
                                _ => none
                            } {
                            builder.work.push(Work.CopyOptional(slot_id, rnode.span, false))
                        } else {
                            builder.work.push(Work.Evaluate(rhs))
                        }
                    } else { builder.work.push(Work.Evaluate(clause)) }
                }
            },
            Work.IfGuard(id, cond_id, position, end, alternative, joined, mark) => { try lower_if_guard(mut builder, source, parsed, expressions, checked, id, cond_id, position, end, alternative, joined, mark) },
            Work.GuardBranch(branch, missed, joined, mark, at, pop_count, guard_drop, consume_enum) => {
                let cond = try builder.pop_value(at)
                let body_blk = builder.continuation(none, at)
                let yes = builder.edge(body_blk)
                let no = nested_miss_edge(mut builder, present(missed), mark, at)
                builder.close(Terminator.Branch(cond.slot, take yes, take no))
                builder.enter(body_blk)
                for _ in 0usize..pop_count { let _ = try builder.pop_value(at) }
                if let present((owner, ordinal, source_root, pat_id, first)) = consume_enum {
                    builder.leave_scope(mark, at, true)
                    let owned_arm = builder.continuation(none, at)
                    let pat_node = parsed.nodes[pat_id.index as usize]
                    let end = pat_node.children.end
                    let vtypes = read checked[owner.module_index].enumerations[owner.index].variants[ordinal].types
                    var owned_fields = List<usize?>()
                    for position in first..end {
                        let fidx = (position - first) as usize
                        let id = parsed.children[position as usize]
                        let ty = if fidx < vtypes.len() { vtypes[fidx] }
                            else if let present(field) = expressions.expression(id), let present(t) = value_type(builder.types, field) { t }
                            else { throw LoweringError.Inconsistent(at) }
                        if owns_value(checked, builder.types, ty) {
                            owned_fields.push(builder.new_root(ty, none).root)
                        } else {
                            owned_fields.push(none)
                            builder.blocks[owned_arm].parameters.push(ty)
                        }
                    }
                    let yes_owned = builder.edge(owned_arm)
                    let abort_blk = builder.continuation(none, at)
                    let no_abort = builder.edge(abort_blk)
                    let saved_fields = owned_fields.as_slice().to_vec()
                    builder.close(Terminator.BranchOwnedVariant(owner, ordinal, source_root, take owned_fields, take yes_owned, take no_abort))
                    builder.enter(abort_blk)
                    builder.close(Terminator.Abort)
                    builder.enter(owned_arm)
                    if let present(j) = joined { builder.work.push(Work.Jump(j)) }
                    builder.work.push(Work.LeaveScope(mark, at))
                    builder.work.push(Work.Evaluate(branch))
                    for position in first..end {
                        let offset = (position - first) as usize
                        let id = parsed.children[position as usize]
                        let fat = parsed.nodes[id.index as usize].span
                        let slot = if let present(field) = expressions.expression(id), let present(Binding.Local(s)) = field.binding { present(s) } else { none }
                        if offset < saved_fields.len(), let present(root) = saved_fields[offset] {
                            builder.work.push(Work.BindOwnedPayload(slot, root, fat))
                        } else if let present(index) = slot {
                            builder.work.push(Work.BindPayload(index, fat))
                        } else {
                            builder.work.push(Work.Discard(fat))
                        }
                    }
                } else {
                    if let present(j) = joined { builder.work.push(Work.Jump(j)) }
                    builder.work.push(Work.LeaveScope(mark, at))
                    builder.work.push(Work.Evaluate(branch))
                    if let present(dr) = guard_drop { builder.work.push(Work.DropRoot(dr, at)) }
                }
            },
            Work.SelectMatch(id) =>
                try lower_match(mut builder, source, parsed, expressions, signature, id, checked),
            Work.EnterReadArm(block, prefix) => { builder.enter(block, prefix) },
            Work.TestPattern(_) =>
                try lower_pattern_work(mut builder, task, source, parsed, expressions, checked, signature),
            Work.LoopEnd(at) => { throw LoweringError.Inconsistent(at) },
            Work.ForStep(at, _) => { throw LoweringError.Inconsistent(at) },
            Work.ContinueLoop(at) => { try builder.continue_loop(builder.loops.len() - 1usize, at) },
            Work.Transfer(id) => {
                try lower_transfer(mut builder, parsed, expressions, id)
            },
            Work.CopyOptional(slot_id, at, load_value) => {
                let pos = try builder.local_position(slot_id, at)
                let owner = builder.locals[pos].value
                builder.blocks[builder.current].locals.push(LocalEvent.Read(slot_id, at))
                if let present(r) = owner.root {
                    if load_value {
                        builder.emit_value(Operation.BorrowOwned(r, false), owner.value_type, at)
                        let bv = try builder.pop_value(at)
                        builder.emit_value(Operation.Ext(ExtOp.make(5u8, owner.value_type, bv.slot)), owner.value_type, at)
                    } else if owns_value(checked, builder.types, owner.value_type), let present(CopyPayload.Product(_)) = builder.types.optional_payload_of(owner.value_type) {
                        try builder.borrow_owned_optional(owner, at)
                    } else if builder.types.optional_payload_of(owner.value_type).is_present() || builder.types.outcome_of(owner.value_type).is_present() {
                        builder.emit_value(Operation.BorrowOwned(r, false), owner.value_type, at)
                    } else if let present(rp) = builder.types.as_read_place(owner.value_type) {
                        builder.emit_value(Operation.BorrowOwned(r, false), rp, at)
                    } else {
                        builder.emit_value(Operation.BorrowOwned(r, false), owner.value_type, at)
                    }
                } else {
                    builder.values.push(owner)
                }
            },
            Work.ListEnd(_, _) =>
                try lower_aggregate_work(mut builder, task, source, parsed, expressions, checked),
            Work.ForArray(id, range_id) => { try lower_for_array(mut builder, source, parsed, expressions, checked, id, range_id) },
            Work.ForStart(id, range_id) => { try lower_for_start(mut builder, sources, source, parsed, expressions, checked, id, range_id) },
            Work.ForWindows(id) => { try lower_for_windows(mut builder, parsed, expressions, id) },
            Work.LoopBody(id, condition_id) => {
                try lower_loop_body(mut builder, source, parsed, id, condition_id)
            },
            Work.WhileSingle(id, clause) => {
                try lower_while_single(mut builder, source, parsed, expressions, checked, id, clause)
            },
            Work.WhileClause(id, position, end) => {
                try lower_while_clause(mut builder, parsed, expressions, id, position, end)
            },
            Work.WhileGuard(id, position, end) => {
                try lower_while_guard(mut builder, source, parsed, expressions, checked, id, position, end)
            },
            Work.SelectShort(id, and) => {
                let item = parsed.nodes[id.index as usize]
                let right = child(parsed, item, 1)
                let at = item.span
                if let present(literal) = frontend.literal_condition(source, child(parsed, item, 0)) {
                    if literal == and {
                        let _ = try builder.pop_value(at)
                        builder.work.push(Work.Evaluate(right))
                    }
                } else if and { try builder.select(Work.Evaluate(right), Work.Boolean(false, at), present(DataType.from_scalar(Scalar.Bool)), at) }
                else { try builder.select(Work.Boolean(true, at), Work.Evaluate(right), present(DataType.from_scalar(Scalar.Bool)), at) }
            },
            Work.SelectChain(id, position) => {
                let at = parsed.nodes[id.index as usize].span
                if let present(literal) = frontend.literal_condition(source, parsed.children[(position - 1u32) as usize]) {
                    if literal {
                        let _ = try builder.pop_value(at)
                        builder.work.push(Work.Chain(id, position))
                    }
                } else { try builder.select(Work.Chain(id, position), Work.Boolean(false, at), present(DataType.from_scalar(Scalar.Bool)), at) }
            },
        }
    }
    if !builder.blocks[builder.current].terminator.is_present() {
        if constructed.is_none() {
            let val = try builder.pop_value(span)
            let converted = try coerce_value_to(mut builder, checked, val, signature.result, span)
            builder.values.push(converted)
        }
        // A constructor finishes `self` after its last statement.
        var finish_at = span
        let body_item = parsed.nodes[signature.body.index as usize]
        if constructed.is_present() && body_item.kind.is(NodeKind.Block) && body_item.children.end > body_item.children.begin {
            finish_at = parsed.nodes[parsed.children[(body_item.children.end - 1u32) as usize].index as usize].span
        }
        try builder.finish_result(constructed, finish_at)
        if !builder.values.is_empty() { throw LoweringError.Inconsistent(span) }
    }
    if builder.locals.len() != parameter_locals { throw LoweringError.Inconsistent(span) }
    if let present(block) = builder.failure_cleanup {
        builder.current = block
        try builder.finish(Value(0usize, builder.failure_error, none), true, span)
    }
    if expressions.has_place_takes() || !builder.owned.is_empty() || builder.has_field_events { try verify_initialization(builder.blocks) }
    var blocks = List<Block>()
    for pending in take builder.blocks {
        let present(terminator) = take pending.terminator else { throw LoweringError.Inconsistent(pending.span) }
        blocks.push(Block(take pending.parameters, take pending.instructions, take terminator, pending.span))
    }
    var parameters = with_capacity<DataType>(signature.parameters.len())
    for parameter in signature.parameters.as_slice() { parameters.push(parameter) }
    let item = parsed.nodes[signature.declaration.index as usize]
    var declaration = item.span
    if signature.track_caller {
        for index in item.children.begin as usize..item.children.end as usize {
            let member = parsed.nodes[parsed.children[index].index as usize]
            if !member.kind.is(NodeKind.Name) { continue }
            var token_index = member.tokens.begin as usize
            while token_index > item.tokens.begin as usize {
                token_index -= 1usize
                let token = parsed.tokens[token_index]
                if token.kind.is(Kind.Space) || token.kind.is(Kind.Newline) || token.kind.is(Kind.Comment) { continue }
                declaration = token.span
                break
            }
            break
        }
    }
    var effective_result_source = signature.result_source
    if effective_result_source.is_none(), let present(_) = builder.types.mut_product_place(signature.result), !signature.parameters.is_empty() {
        var has_finish = false
        for blk in blocks.as_slice() {
            for inst in blk.instructions.as_slice() {
                if let Operation.FinishResult = inst.operation { has_finish = true; break }
            }
            if has_finish { break }
        }
        if !has_finish { effective_result_source = present(0usize) }
    }
    let symbol = if let present(name) = signature.c_symbol.as_view() { present(name.duplicate()) } else { none }
    let error = private_error(signature.error)
    Function(take parameters, signature.result, take blocks, declaration, signature.inline_hint, signature.track_caller, signature.unsafe_call, take symbol,
        error, effective_result_source, take builder.owned)
}

fn private_error(error: DataType?): DataType? {
    // The unreachable failure arm still needs a representable private payload.
    if let present(value) = error, value.is_scalar(Scalar.Never) { present(DataType.from_scalar(Scalar.Unit)) } else { error }
}

fn static_array_ids(read checked: List<CheckedModule>): Map<usize, usize> {
    var ids = Map<usize, usize>()
    if !checked.is_empty() {
        let arrays = read checked[0usize].constant_arrays
        for index in 0usize..arrays.len() {
            let _ = ids.insert(arrays[index].declaration, index)
        }
    }
    take ids
}

pub type BorrowSummaryCache {
    pub fn_effects: Map<(usize, usize), FunctionEffects>
    pub spec_effects: Map<(usize, bool, usize, List<(usize, usize, usize)>), FunctionEffects>
    pub store: nylon_types.TypeStore
}

extend BorrowSummaryCache {
    pub static fn new(): BorrowSummaryCache {
        BorrowSummaryCache(
            Map<(usize, usize), FunctionEffects>(),
            Map<(usize, bool, usize, List<(usize, usize, usize)>), FunctionEffects>(),
            nylon_types.TypeStore.new()
        )
    }
}

pub fn check_initialization(read sources: List<SourceModule>, mut checked: List<CheckedModule>): Unit throws LoweringError {
    let empty_reused = Set<(usize, usize)>()
    let empty_specs = Map<(usize, usize), (usize, bool, usize, List<(usize, usize, usize)>)>()
    let empty_cache = BorrowSummaryCache.new()
    let _ = try check_initialization_with_queries(sources, mut checked, empty_reused, empty_specs, empty_cache, false)
}

pub fn check_initialization_with_queries(read sources: List<SourceModule>, mut checked: List<CheckedModule>,
    read reused_fns: Set<(usize, usize)>,
    read spec_keys_by_fn: Map<(usize, usize), (usize, bool, usize, List<(usize, usize, usize)>)>,
    read prev_summaries: BorrowSummaryCache, record_summaries: bool = true): BorrowSummaryCache throws LoweringError {
    let arrays = static_array_ids(checked)
    var store = if checked.is_empty() { nylon_types.TypeStore.new() }
        else { core.mem.replace(mut checked[0usize].types, nylon_types.TypeStore.new()) }
    var first_error: LoweringError? = none
    // With NYLON_LOWERING_NOTES set, keep going after a failed function so one run lists every one.
    let keep_going = std.env.var_os(std.ffi.os_str_from_text("NYLON_LOWERING_NOTES")).is_present()
    for index in 0usize..checked.len() {
        let facts = read checked[index]
        for function in 0usize..facts.bodies.len() {
            let body = read facts.bodies[function]
            if body.expression_count() == 0usize { continue }
            let signature = read facts.functions[function]
            let closure_env = if let present(eid) = facts.closure_envs.get(function) { present(*eid) } else { none }
            if signature.result_source.is_none(), let present(id) = store.mut_product_place(signature.result) {
                match take capture lower_function(sources, index, body, signature, checked, mut store, arrays, none, closure_env) {
                    success(lowered) => {
                        if let failure(error) = capture nylon_ir.verify_result_initialization(lowered, checked[id.module_index].products[id.index].fields.len()) {
                            report_lowering_error(sources, LoweringError.Invalid(error))
                            if first_error.is_none() { first_error = present(LoweringError.Invalid(error)) }
                            if !keep_going { break }
                        }
                    },
                    failure(error) => {
                        report_lowering_error(sources, error)
                        if first_error.is_none() { first_error = present(error) }
                        if !keep_going { break }
                    }
                }
            } else if body.has_place_takes() {
                if let failure(error) = take capture lower_function(sources, index, body, signature, checked, mut store, arrays, none, closure_env) {
                    report_lowering_error(sources, error)
                    if first_error.is_none() { first_error = present(error) }
                    if !keep_going { break }
                }
            }
        }
        if first_error.is_present() && !keep_going { break }
    }
    if !checked.is_empty() { checked[0usize].types = take store }
    if let present(error) = first_error {
        // Keep going into the borrow pass too, so its rejections show in the same run.
        if keep_going {
            if let failure(borrow) = take capture report_borrows_with_queries(sources, mut checked, reused_fns, spec_keys_by_fn, prev_summaries, false) {
                report_lowering_error(sources, borrow)
            }
        }
        throw error
    }
    try report_borrows_with_queries(sources, mut checked, reused_fns, spec_keys_by_fn, prev_summaries, record_summaries)
}

// Runs the borrow IR checker. Both `check` and `lower` invoke this so semantic
// acceptance and rejection are identical between checking and compilation.
fn report_borrows(read sources: List<SourceModule>, mut checked: List<CheckedModule>): Unit throws LoweringError {
    let empty_reused = Set<(usize, usize)>()
    let empty_specs = Map<(usize, usize), (usize, bool, usize, List<(usize, usize, usize)>)>()
    let empty_cache = BorrowSummaryCache.new()
    let _ = try report_borrows_with_queries(sources, mut checked, empty_reused, empty_specs, empty_cache, false)
}

fn report_borrows_with_queries(read sources: List<SourceModule>, mut checked: List<CheckedModule>,
    read reused_fns: Set<(usize, usize)>,
    read spec_keys_by_fn: Map<(usize, usize), (usize, bool, usize, List<(usize, usize, usize)>)>,
    read prev_summaries: BorrowSummaryCache, record_summaries: bool): BorrowSummaryCache throws LoweringError {
    if checked.is_empty() { return BorrowSummaryCache.new() }
    var store = core.mem.replace(mut checked[0usize].types, nylon_types.TypeStore.new())
    let coro_saved = enrich_async_coro_fields(sources, checked, mut store)
    var gaps = List<Span>()
    var offsets = List<usize>()
    var program = lower_borrow_program_with_reused(sources, checked, mut store, mut gaps, reused_fns, mut offsets)
    var cached_summaries = List<FunctionEffects?>()
    var remap_failed = false
    if !reused_fns.is_empty() {
        for _ in 0usize..program.functions.len() { cached_summaries.push(none) }
        for m in 0usize..checked.len() {
            for f in 0usize..checked[m].functions.len() {
                if !reused_fns.contains((m + 0usize, f + 0usize)) { continue }
                let idx = offsets[m] + f
                if idx >= cached_summaries.len() { continue }
                var remapped: FunctionEffects? = none
                if let present(sk) = spec_keys_by_fn.get((m + 0usize, f + 0usize)) {
                    if let present(eff) = prev_summaries.spec_effects.get(sk) {
                        remapped = eff.remap_types(prev_summaries.store, mut store)
                    }
                } else if let present(eff) = prev_summaries.fn_effects.get((m + 0usize, f + 0usize)) {
                    remapped = eff.remap_types(prev_summaries.store, mut store)
                }
                match take remapped {
                    present(eff) => {
                        cached_summaries[idx] = present(take eff)
                    },
                    none => {
                        remap_failed = true
                    }
                }
            }
        }
    }
    if remap_failed {
        restore_async_coro_fields(take coro_saved, mut store)
        checked[0usize].types = take store
        throw LoweringError.BorrowGap(Span(0, 0, 0))
    }
    var out_summaries = List<FunctionEffects>()
    let errors = check_program_with_summaries(mut program, store, cached_summaries, mut out_summaries)
    for index in 0usize..gaps.len() {
        report_lowering_issue(sources, "borrow checker cannot translate this yet", 0u32, gaps[index])
    }
    if !errors.is_empty() {
        restore_async_coro_fields(take coro_saved, mut store)
        checked[0usize].types = take store
        // With NYLON_LOWERING_NOTES set, list every rejection, not only the first, so one run
        // shows all of them; the first is still the error thrown.
        if std.env.var_os(std.ffi.os_str_from_text("NYLON_LOWERING_NOTES")).is_present() {
            for index in 1usize..errors.len() {
                report_lowering_error(sources, LoweringError.Borrow(errors[index].span, errors[index].violation))
            }
        }
        throw LoweringError.Borrow(errors[0usize].span, errors[0usize].violation)
    }
    if !gaps.is_empty() {
        restore_async_coro_fields(take coro_saved, mut store)
        checked[0usize].types = take store
        throw LoweringError.BorrowGap(gaps[0usize])
    }
    var next_cache = BorrowSummaryCache.new()
    if record_summaries {
        next_cache.store = take store
        for m in 0usize..checked.len() {
            for f in 0usize..checked[m].functions.len() {
                let idx = offsets[m] + f
                if idx >= out_summaries.len() { continue }
                if let present(sk) = spec_keys_by_fn.get((m + 0usize, f + 0usize)) {
                    let sk_copy = (sk.0, sk.1, sk.2, sk.3.as_slice().to_vec())
                    let _ = next_cache.spec_effects.insert(take sk_copy, out_summaries[idx].duplicate())
                } else {
                    let _ = next_cache.fn_effects.insert((m + 0usize, f + 0usize), out_summaries[idx].duplicate())
                }
            }
        }
    } else {
        restore_async_coro_fields(take coro_saved, mut store)
        checked[0usize].types = take store
    }
    take next_cache
}

// Prints one lowering failure with its line and source text, so a run can list them all.
fn report_lowering_issue(read sources: List<SourceModule>, read kind: Text, code: u32, span: Span): Unit {
    // Opt-in, so ordinary diagnostics stay unchanged: set NYLON_LOWERING_NOTES.
    if std.env.var_os(std.ffi.os_str_from_text("NYLON_LOWERING_NOTES")).is_none() { return }
    print_issue(sources, kind, code, span)
}

fn print_issue(read sources: List<SourceModule>, read kind: Text, code: u32, span: Span): Unit {
    let index = span.source as usize
    if index >= sources.len() || sources[index].content.is_none() {
        std.io.eprint(f"nylon: note: {kind} ({code}) at source {span.source}:{span.begin}\n")
        return
    }
    let bytes = source_file(sources, index).bytes.as_slice()
    let begin = (span.begin as usize).min(bytes.len())
    var end = (span.end as usize).min(bytes.len())
    if end > begin + 100usize { end = begin + 100usize }
    var line = 1usize
    for position in 0usize..begin { if bytes[position] == b'\n' { line += 1usize } }
    let text = match core.text.from_utf8(bytes.split_at(end).0.split_at(begin).1) {
        success(valid) => valid,
        failure(_) => ""
    }
    std.io.eprint(f"nylon: note: {kind} ({code}) at source {span.source} line {line}: {text}\n")
}

fn report_lowering_error(read sources: List<SourceModule>, error: LoweringError): Unit {
    match error {
        LoweringError.Inconsistent(span) => report_lowering_issue(sources, "inconsistent lowering facts", 0u32, span),
        LoweringError.Unsupported(span) => report_lowering_issue(sources, "unsupported construct", 0u32, span),
        LoweringError.Invalid(issue) => report_lowering_issue(sources, "invalid IR", issue.violation as u32, issue.span),
        LoweringError.Borrow(span, violation) => report_lowering_issue(sources, borrow_message(violation), 0u32, span),
        LoweringError.BorrowGap(span) => report_lowering_issue(sources, "borrow checker gap", 0u32, span),
        LoweringError.DelayedBinding(span, _) => report_lowering_issue(sources, "invalid delayed initialization", 0u32, span),
        LoweringError.Uninitialized(span) => report_lowering_issue(sources, "uninitialized value", 0u32, span)
    }
}

pub fn lower(read sources: List<SourceModule>, mut checked: List<CheckedModule>): VerifiedProgram throws LoweringError {
    if sources.len() != checked.len() { throw LoweringError.Inconsistent(Span(0, 0, 0)) }
    try report_borrows(sources, mut checked)
    var modules = List<Module>()
    var optional_products = List<(usize, usize)>()
    var entry: FunctionId? = none
    let arrays = static_array_ids(checked)
    var store = if checked.is_empty() { nylon_types.TypeStore.new() }
        else { core.mem.replace(mut checked[0usize].types, nylon_types.TypeStore.new()) }
    var first_error: LoweringError? = none
    for index in 0usize..sources.len() {
        let source = source_file(sources, index)
        let facts = read checked[index]
        if facts.bodies.len() != facts.functions.len() {
            throw LoweringError.Inconsistent(Span(0, 0, 0))
        }

        if let present(selected) = facts.entry {
            if entry.is_present() { throw LoweringError.Inconsistent(Span(0, 0, 0)) }
            entry = present(FunctionId(index, selected))
        }
        var coro_plans = Map<usize, CoroutinePlan>()
        var coro_fields = Map<usize, List<DataType>>()
        for function in 0usize..facts.functions.len() {
            if facts.bodies[function].expression_count() == 0usize { continue }
            if let present(kind) = facts.async_functions.get(function) {
                match kind {
                    AsyncKind.Poll(coro_id, _, _, body_params, _) => {
                        let plan = try plan_coroutine_product(source.syntax, facts.bodies[function], checked, mut store, body_params)
                        var copied_fields = with_capacity<DataType>(plan.fields.len())
                        for f in plan.fields.as_slice() { copied_fields.push(f) }
                        let cidx = coro_id.index
                        let _ = coro_fields.insert(cidx, take copied_fields)
                        let _ = coro_plans.insert(coro_id.index, take plan)
                    },
                    _ => {}
                }
            }
        }
        var coro_ctors = Map<usize, Function>()
        for function in 0usize..facts.functions.len() {
            let signature = read facts.functions[function]
            let body_index = signature.body.index as usize
            if body_index >= source.syntax.nodes.len() { continue }
            if let present(kind) = facts.async_functions.get(function) {
                match kind {
                    AsyncKind.Constructor(coro_id, _) => {
                        // No plan means the poll body was never checked, so nothing reaches this constructor.
                        let present(plan) = coro_plans.get(coro_id.index) else { continue }
                        let ctor_fn = try lower_async_constructor(plan, coro_id, signature, checked, mut store,
                            source.syntax.nodes[body_index].span)
                        let _ = coro_ctors.insert(function, take ctor_fn)
                    },
                    _ => {}
                }
            }
        }
        var functions = List<Function>()
        for function in 0usize..facts.functions.len() {
            let signature = read facts.functions[function]
            if signature.is_c_import(), let present(symbol) = signature.c_symbol.as_view() {
                let declaration = signature.declaration.index as usize
                if declaration >= source.syntax.nodes.len() { throw LoweringError.Inconsistent(Span(0, 0, 0)) }
                var parameters = with_capacity<DataType>(signature.parameters.len())
                for parameter in signature.parameters.as_slice() { parameters.push(parameter) }
                functions.push(Function(take parameters, signature.result, List<Block>(),
                    source.syntax.nodes[declaration].span, InlineHint.Default, false, signature.unsafe_call,
                    present(symbol.duplicate()), none, none, List<nylon_ir.OwnedRoot>()))
                continue
            }
            let body_index = signature.body.index as usize
            if body_index >= source.syntax.nodes.len() {
                throw LoweringError.Inconsistent(Span(0, 0, 0))
            }
            if let present(kind) = facts.async_functions.get(function) {
                match kind {
                    AsyncKind.Constructor(_, _) => {
                        match take coro_ctors.remove(function) {
                            present(ctor_fn) => functions.push(take ctor_fn),
                            none => {
                                // Unreached constructor (its poll body was never checked): keep a bodiless declaration.
                                let declaration = signature.declaration.index as usize
                                let decl_span = if declaration < source.syntax.nodes.len() { source.syntax.nodes[declaration].span } else { Span(0, 0, 0) }
                                var parameters = with_capacity<DataType>(signature.parameters.len())
                                for parameter in signature.parameters.as_slice() { parameters.push(parameter) }
                                functions.push(Function(take parameters, signature.result, List<Block>(),
                                    decl_span, signature.inline_hint, signature.track_caller, signature.unsafe_call,
                                    none, private_error(signature.error), signature.result_source, List<nylon_ir.OwnedRoot>()))
                            }
                        }
                    },
                    AsyncKind.Poll(coro_id, poll_enum, body_error, body_params, body_result) => {
                        if facts.bodies[function].expression_count() == 0usize {
                            // Unreached poll (never checked): keep a bodiless declaration, as for any unreached function.
                            let declaration = signature.declaration.index as usize
                            let decl_span = if declaration < source.syntax.nodes.len() { source.syntax.nodes[declaration].span } else { Span(0, 0, 0) }
                            var parameters = with_capacity<DataType>(signature.parameters.len())
                            for parameter in signature.parameters.as_slice() { parameters.push(parameter) }
                            functions.push(Function(take parameters, signature.result, List<Block>(),
                                decl_span, signature.inline_hint, signature.track_caller, signature.unsafe_call,
                                none, private_error(signature.error), signature.result_source, List<nylon_ir.OwnedRoot>()))
                            continue
                        }
                        let present(plan) = take coro_plans.remove(coro_id.index) else {
                            throw LoweringError.Inconsistent(source.syntax.nodes[body_index].span)
                        }
                        var copied_params = with_capacity<DataType>(body_params.len())
                        for p in body_params.as_slice() { copied_params.push(p) }
                        functions.push(try lower_function(sources, index, facts.bodies[function], signature, checked, mut store, arrays,
                            present((take plan, coro_id, poll_enum, body_error, take copied_params, body_result))))
                    }
                }
                continue
            }
            if facts.bodies[function].expression_count() == 0usize {
                let declaration = signature.declaration.index as usize
                let decl_span = if declaration < source.syntax.nodes.len() { source.syntax.nodes[declaration].span } else { Span(0, 0, 0) }
                var parameters = with_capacity<DataType>(signature.parameters.len())
                for parameter in signature.parameters.as_slice() { parameters.push(parameter) }
                functions.push(Function(take parameters, signature.result, List<Block>(),
                    decl_span, signature.inline_hint, signature.track_caller, signature.unsafe_call,
                    none, private_error(signature.error), signature.result_source, List<nylon_ir.OwnedRoot>()))
                continue
            }
            // Keep going after a failed function so one run reports every one.
            let closure_env = if let present(eid) = facts.closure_envs.get(function) { present(*eid) } else { none }
            match take capture lower_function(sources, index, facts.bodies[function], signature, checked, mut store, arrays, none, closure_env) {
                success(lowered) => functions.push(take lowered),
                failure(error) => {
                    report_lowering_error(sources, error)
                    if first_error.is_none() { first_error = present(error) }
                    functions.push(Function(List<DataType>(), signature.result, List<Block>(),
                        Span(0, 0, 0), signature.inline_hint, signature.track_caller, signature.unsafe_call,
                        none, private_error(signature.error), signature.result_source, List<nylon_ir.OwnedRoot>()))
                }
            }
        }
        var products = with_capacity<Product?>(facts.products.len())
        for product_idx in 0usize..facts.products.len() {
            let product = read facts.products[product_idx]
            let span = source.syntax.nodes[product.declaration.index as usize].span
            match take coro_fields.remove(product_idx) {
                present(fields) => {
                    products.push(present(Product(take fields, span, false, none, false, none)))
                    continue
                },
                none => {}
            }
            if product.generic_template {
                products.push(none)
                continue
            }
            if let present(backing) = try union_backing(mut store, checked, ProductId(index, product_idx), span) {
                let fields = if backing.is_scalar(Scalar.Unit) { List<DataType>() } else { alloc.vec.from_array([backing]) }
                products.push(present(Product(take fields, span, false, none, product.copyable, none)))
                continue
            }
            let has_bt = if product.layout.is_none() && product.fields.len() == 1usize {
                var cur_ft = product.fields[0usize].field_type
                var found_bt = false
                var depth = 0usize
                while depth < 8usize {
                    if store.is_byte_tail_field(cur_ft) { found_bt = true; break }
                    let cft = cur_ft.id()
                    if let present(inner) = store.product_of(DataType.Store(cft)) {
                        let ip = read checked[inner.module_index].products[inner.index]
                        if ip.fields.len() == 1usize { cur_ft = ip.fields[0usize].field_type; depth += 1usize }
                        else { break }
                    } else { break }
                }
                found_bt
            } else { false }
            if has_bt {
                products.push(present(Product(List<DataType>(), span, true, none, true, none)))
                continue
            }
            if product.layout.is_none() {
                if product.fields.len() != 1usize { throw LoweringError.Inconsistent(span) }
                if !store.is_byte_tail_field(product.fields[0usize].field_type) { throw LoweringError.Inconsistent(span) }
                products.push(present(Product(List<DataType>(), span, true, none, true, none)))
                continue
            }
            if product.fields.len() == 1usize && store.is_mutable_region_bytes_field(product.fields[0usize].field_type) {
                let mut_bytes_ty = store.mutable_bytes(SliceBacking.Anonymous)
                products.push(present(Product(alloc.vec.from_array([mut_bytes_ty]),
                    span, false, present(0usize), false, none)))
                continue
            }
            if !product.value_eligible && !product.read_eligible && product.region_field.is_none() {
                var opt_fields = with_capacity<DataType>(product.fields.len())
                var opt_ok = true
                for field in product.fields.as_slice() {
                    match capture field_data_type(mut store, field.field_type, span) {
                        success(fdt) => {
                            if fdt.is_scalar(Scalar.Never) || store.is_ordering(fdt) || store.read_atomic_of(fdt).is_present() ||
                                store.is_raw_byte_pointer(fdt) || store.optional_cell_of(fdt).is_present() ||
                                store.exclusive_byte_descriptor_of(fdt).is_present() || store.is_va_list(fdt) ||
                                (product.copyable && owns_value(checked, store, fdt)) {
                                opt_ok = false
                                break
                            }
                            opt_fields.push(fdt)
                        },
                        failure(_) => { opt_ok = false; break }
                    }
                }
                if !opt_ok {
                    products.push(none)
                    continue
                }
                let destructor = if let present(id) = product.destructor, id.module_index < checked.len(),
                    id.index < checked[id.module_index].bodies.len(), checked[id.module_index].bodies[id.index].expression_count() != 0usize {
                    present(FunctionId(id.module_index, id.index))
                } else { none }
                if destructor.is_present() && product.copyable {
                    products.push(none)
                    continue
                }
                let mi = index
                let pi = product_idx
                optional_products.push((mi, pi))
                products.push(present(Product(take opt_fields, span, false, none, product.copyable, destructor)))
                continue
            }
            var fields = with_capacity<DataType>(product.fields.len())
            for field in product.fields.as_slice() {
                fields.push(try field_data_type(mut store, field.field_type, span))
            }
            // A destructor whose body was never checked belongs to a product no reached code uses
            // (reaching a product reaches its destructor), so it has nothing to run.
            let destructor = if let present(id) = product.destructor, id.module_index < checked.len(),
                id.index < checked[id.module_index].bodies.len(), checked[id.module_index].bodies[id.index].expression_count() != 0usize {
                present(FunctionId(id.module_index, id.index))
            } else { none }
            products.push(present(Product(take fields, span, false, product.region_field, product.copyable, destructor)))
        }
        var enumerations = with_capacity<Enumeration?>(facts.enumerations.len())
        for item in facts.enumerations.as_slice() {
            if item.variants.is_empty() {
                let span = source.syntax.nodes[item.declaration.index as usize].span
                enumerations.push(present(Enumeration(item.representation, Set<u128>(), List<VariantFields>(), item.copyable, span)))
                continue
            }
            let present(tag_type) = item.representation.tag() else {
                enumerations.push(none)
                continue
            }
            if tag_type.integer_width() == 0u32 {
                enumerations.push(none)
                continue
            }
            if !item.value_eligible {
                if !item.has_payloads {
                    if !item.copyable {
                        enumerations.push(none)
                        continue
                    }
                } else {
                    let EnumRepresentation.Native = item.representation else {
                        enumerations.push(none)
                        continue
                    }
                    var total_fields = 0usize
                    var all_valid = true
                    for vi in 0usize..item.variants.len() {
                        let variant = read item.variants[vi]
                        if variant.discriminant_bits != vi as u128 { all_valid = false; break }
                        total_fields += variant.types.len()
                        for field in variant.types.as_slice() {
                            if item.copyable && owns_value(checked, store, field) { all_valid = false; break }
                            let ok = if let present(_) = store.pointer_of(field) { true } else if store.byte_slice_pointer_of(field).is_present() { true } else if store.read_atomic_of(field).is_present() || store.is_ordering(field) || store.callable_of(field).is_present() || store.erased_of(field).is_present() || store.optional_cell_of(field).is_present() || store.is_raw_byte_pointer(field) { false } else if let present(t) = store.read_byte_product_of(field) { checked[t.module_index].products[t.index].layout.is_none() || !checked[t.module_index].products[t.index].generic_template } else if let present((t, place_access)) = store.product_place(field), let PointerAccess.Read = place_access { !checked[t.module_index].products[t.index].generic_template && checked[t.module_index].products[t.index].layout.is_present() } else if field.is_scalar(Scalar.Never) { false } else if let present(t) = store.product_of(field) { !checked[t.module_index].products[t.index].generic_template && checked[t.module_index].products[t.index].layout.is_present() } else if let present(t) = store.enumeration_of(field) { !checked[t.module_index].enumerations[t.index].variants.is_empty() } else if store.array_of(field).is_present() { false                             } else if store.optional_payload_of(field).is_present() || store.outcome_of(field).is_present() {
                                true
                            } else if let present(tb) = store.text_backing_of(field) {
                                match tb {
                                    SliceBacking.Static | SliceBacking.Anonymous | SliceBacking.Parameter(_) => true,
                                    _ => false,
                                }
                            } else if store.tracked_slice_of(field).is_present() { true }
                            else if store.mutable_bytes_of(field).is_present() || store.region_product_of(field).is_present() || store.exclusive_byte_descriptor_of(field).is_present() { false }
                            else {
                                let id = field.id()
                                !checked.is_empty() && store.contains(id) && nylon_types.store.layout.object_layout(store, id).is_present()
                            }
                            if !ok { all_valid = false; break }
                        }
                        if !all_valid { break }
                    }
                    if !all_valid || total_fields == 0usize {
                        enumerations.push(none)
                        continue
                    }
                }
            }
            let span = source.syntax.nodes[item.declaration.index as usize].span
            var tags = Set<u128>()
            var variants = List<VariantFields>()
            var first = 1usize
            for variant in item.variants.as_slice() {
                let _ = tags.insert(variant.discriminant_bits)
                if item.has_payloads {
                    var fields = with_capacity<DataType>(variant.types.len())
                    for field in variant.types.as_slice() { fields.push(field) }
                    variants.push(VariantFields(first, take fields))
                    first += variant.types.len()
                }
            }
            enumerations.push(present(Enumeration(item.representation, take tags, take variants, item.copyable, span)))
        }
        modules.push(Module(take functions, take products, take enumerations))
    }
    var pruned = true
    while pruned {
        pruned = false
        for pair in optional_products.as_slice() {
            let mi = pair.0
            let pi = pair.1
            let keep = {
                if let present(prod) = modules[mi].products[pi].as_view() {
                    var ok = true
                    for field in prod.fields.as_slice() {
                        if let present(t) = store.product_of(field) {
                            if let present(inner) = modules[t.module_index].products[t.index].as_view() {
                                if inner.byte_tail || inner.region_field.is_present() || (prod.copyable && !inner.copyable) { ok = false; break }
                            } else { ok = false; break }
                        } else if let present(t) = store.enumeration_of(field) {
                            if modules[t.module_index].enumerations[t.index].is_none() { ok = false; break }
                        } else if let present((t, _)) = store.region_product_of(field) {
                            if modules[t.module_index].products[t.index].is_none() { ok = false; break }
                        } else if let present(t) = store.read_byte_product_of(field) {
                            if let present(inner) = modules[t.module_index].products[t.index].as_view() {
                                if !inner.byte_tail { ok = false; break }
                            } else { ok = false; break }
                        } else if let present((pt, acc)) = store.place_of(field) {
                            match pt {
                                Pointee.Scalar(_) => {},
                                Pointee.Product(t) => { if modules[t.module_index].products[t.index].is_none() { ok = false; break } },
                                Pointee.Enumeration(t) => {
                                    if let PointerAccess.Mut = acc { ok = false; break }
                                    if modules[t.module_index].enumerations[t.index].is_none() { ok = false; break }
                                },
                                _ => { ok = false; break }
                            }
                        } else if let present(payload) = store.optional_payload_of(field) {
                            match payload {
                                CopyPayload.Product(t) => { if modules[t.module_index].products[t.index].is_none() { ok = false; break } },
                                CopyPayload.Enumeration(t) => { if modules[t.module_index].enumerations[t.index].is_none() { ok = false; break } },
                                _ => {}
                            }
                        } else if store.pointer_of(field).is_present() || store.byte_slice_pointer_of(field).is_present() ||
                            store.callable_of(field).is_present() || store.erased_of(field).is_present() ||
                            store.array_of(field).is_present() || store.outcome_of(field).is_present() ||
                            store.text_backing_of(field).is_present() || store.tracked_slice_of(field).is_present() ||
                            store.mutable_bytes_of(field).is_present() || field.scalar().is_present() {
                        } else if let DataType.Store(id) = field {
                            if !store.contains(id) || nylon_types.store.layout.object_layout(store, id).is_none() || (prod.copyable && !store.is_copy(id)) {
                                ok = false; break
                            }
                        } else { ok = false; break }
                    }
                    ok
                } else { true }
            }
            if !keep {
                modules[mi].products[pi] = none
                pruned = true
            }
        }
    }
    var callables = List<nylon_types.CallableSignature>()
    var static_arrays = List<StaticArray>()
    var statics = List<StaticStorage>()
    var erased = List<nylon_types.ErasedShape>()
    if !checked.is_empty() {
        for array in checked[0usize].constant_arrays.as_slice() {
            static_arrays.push(StaticArray(array.element, array.values.as_slice().to_vec(), array.span, array.static_storage))
        }
        for (initializer, span) in checked[0usize].statics.as_slice() {
            statics.push(StaticStorage(initializer, span))
        }
        for shape in checked[0usize].erased_shapes.as_slice() { erased.push(shape.duplicate()) }
        for signature in checked[0usize].callables.as_slice() {
            var parameters = with_capacity<DataType>(signature.parameters.len())
            for parameter in signature.parameters.as_slice() { parameters.push(parameter) }
            callables.push(nylon_types.CallableSignature(take parameters, signature.result, signature.error, signature.outcome, signature.unsafe_call, signature.c_abi, signature.c_unwind))
        }
    }
    if let present(error) = first_error { throw error }
    var issues = List<InvalidIr>()
    match take capture nylon_ir.verify_collecting(Program(take modules, entry, take callables, take static_arrays, take statics, take erased, take store), mut issues) {
        success(verified) => verified,
        failure(error) => {
            for issue in issues.as_slice() {
                let violation = issue.violation as u32
                report_lowering_issue(sources, "invalid IR", violation, issue.span)
            }
            throw LoweringError.Invalid(error)
        }
    }
}

// Owner unsizing (`Heap<T>` to `Heap<any I>`): a bitwise move that rebuilds the owner with its payload
// pointer erased through `table`. The fields are read from a borrow of the source, the target is
// constructed from them, then the source is forgotten (its destructor must not run).
fn unsize_owner<region r>(mut builder: Builder<region r>, read checked: List<CheckedModule>, value: Value, source: ProductId, target: ProductId,
    read table: nylon_types.ErasedTable, at: Span): Unit throws LoweringError {
    let rooted = if value.root.is_present() { value } else {
        let root = builder.new_root(builder.types.product_data(source))
        let present(index) = root.root else { throw LoweringError.Inconsistent(at) }
        builder.blocks[builder.current].instructions.push(Instruction(Operation.InitOwned(index, value.slot), at))
        root
    }
    let present(source_root) = rooted.root else { throw LoweringError.Inconsistent(at) }
    builder.emit_value(Operation.BorrowOwned(source_root, false), builder.types.place(Pointee.Product(source), PointerAccess.Read), at)
    let place = try builder.pop_value(at)
    let fields = read checked[source.module_index].products[source.index].fields
    var operands = with_capacity<usize>(fields.len())
    for index in 0usize..fields.len() {
        let field_type = try field_data_type(mut builder.types, fields[index].field_type, at)
        if index != 0usize && owns_value(checked, builder.types, field_type) { throw LoweringError.Unsupported(at) }
        builder.emit_value(Operation.LoadField(source, index, place.slot), field_type, at)
        let loaded = try builder.pop_value(at)
        if index != 0usize { operands.push(loaded.slot); continue }
        let present(pointer) = builder.types.pointer_of(field_type) else { throw LoweringError.Inconsistent(at) }
        let payload_place = match pointer.pointee {
            Pointee.Product(id) => builder.types.place(Pointee.Product(id), PointerAccess.Mut),
            Pointee.Scalar(scalar) => builder.types.place(Pointee.Scalar(scalar), PointerAccess.Mut),
            Pointee.Enumeration(id) => builder.types.place(Pointee.Enumeration(id), PointerAccess.Read),
            Pointee.Store(_) | Pointee.Optional(CopyPayload.Store(_)) => builder.types.place(Pointee.Scalar(Scalar.U8), PointerAccess.Mut),
            _ => { throw LoweringError.Unsupported(at) }
        }
        builder.emit_value(Operation.Ext(ExtOp.make(3u8, payload_place, loaded.slot)), payload_place, at)
        let payload = try builder.pop_value(at)
        let shape = table.shape
        builder.emit_value(Operation.EraseView(table.duplicate(), payload.slot), builder.types.erased_data(shape), at)
        let erased = try builder.pop_value(at)
        operands.push(erased.slot)
    }
    builder.emit_value(Operation.Construct(target, take operands), builder.types.product_data(target), at)
    let rebuilt = try builder.pop_value(at)
    builder.emit_value(Operation.MoveOwned(source_root), builder.types.product_data(source), at)
    let moved = try builder.pop_value(at)
    builder.emit_value(Operation.Ext(ExtOp.make(24u8, DataType.from_scalar(Scalar.Unit), moved.slot)), DataType.from_scalar(Scalar.Unit), at)
    let _ = try builder.pop_value(at)
    builder.values.push(rebuilt)
    try builder.protect(builder.types.product_data(target), at)
}
