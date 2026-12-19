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
import initialization.verify_initialization;
import coercions.{ callee_param_names, coerce_call_arg, coerce_value_to };
import intrinsics.byte_views.{ lower_bytes_eq }
import intrinsics.{ lower_pointer_method, schedule_ptr_intrinsic }
import intrinsics.pointer_intrinsics.{ lower_ptr_intrinsic }
import expressions.{ evaluate, schedule_erasure }
import control_flow.conditionals.{ lower_if_guard, lower_if_optional }
import control_flow.for_loops.{ lower_for_start, lower_for_array, lower_for_windows }
import control_flow.loops.{ lower_loop_body, lower_while_single, lower_while_clause, lower_while_guard, lower_transfer }
import borrow_lowering.program.{ enrich_async_coro_fields, lower_borrow_program, lower_borrow_program_with_reused, restore_async_coro_fields }
import nylon_ir.borrow_effects.FunctionEffects;
import nylon_ir.borrow_loans.{ check_program, check_program_with_summaries };
import nylon_ir.borrow_check.LoanViolation;
import values.{ lower_aggregate_work, lower_value_work }
import values.assignment.{ lower_assignment }
import values.binary_ops.{ lower_binary }
import values.call_lowering.{ lower_call }
import unions.{ is_union, union_backing };
import places.{ lower_place_work }
import places.{ storage_place }
import coroutine.{ AsyncState, CoroutinePlan, init_async_entry, lower_async_constructor, lower_await, plan_coroutine_product };
import match_arms.{ lower_match, optional_cell_address, optional_cell_pointer };
import patterns.{ dispatch_pattern, field_data_type, lower_nested_pattern, lower_pattern_test, lower_pattern_work, lower_tuple_pattern, nested_miss_edge, pattern_alternative, pattern_count, split_owned_product }

internal module value_helpers;
internal module operand_helpers;
internal module indexing;
internal module local_search;
internal module zero_values;
internal module collections;
internal module function_lowering;
internal module initialization_checks;
internal module program_lowering;
pub import value_helpers.{ borrow_message }
pub import unsupported_reason.{ UnsupportedReason }
import value_helpers.{ address_value, branch_view, child, emit_zero_array_place, owns_value, spill_store_value, store_backing_array, store_builtin_scalar, value_type }
import operand_helpers.{ Operator, binary, operator, optional_operator, parameter_value }
import indexing.{ eval_simple_index, schedule_array_index, schedule_slice_bounds, type_name_bytes }
import local_search.{ emit_literal_view, find_iterator_next, find_local_slot_in_subtree, find_local_type_in_subtree, find_product_by_name }
import zero_values.{ emit_zero_value, is_unborrowable_owner }
import collections.{ emit_collection_index, lower_list_index, lower_to_vec, lower_unwrap_outcome, unwrap_byte_list_chain, usize_index }
import function_lowering.{ lower_function }
pub import initialization_checks.{ check_initialization, check_initialization_reporting, check_initialization_with_queries }
import initialization_checks.{ print_issue, private_error, report_borrows, report_borrows_with_queries, report_lowering_error, report_lowering_issue, static_array_ids }
pub import program_lowering.{ lower }
import program_lowering.{ unsize_owner }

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

module unsupported_reason;

// `Unsupported` keeps the lowering site's numeric identity; a missing checked body has no such code.
pub copy enum BorrowGapKind { MissingBody, Unsupported(u32) }

extend BorrowGapKind {
    pub fn is(other: BorrowGapKind): bool {
        match (self, other) {
            (BorrowGapKind.MissingBody, BorrowGapKind.MissingBody) => true,
            (BorrowGapKind.Unsupported(first), BorrowGapKind.Unsupported(second)) => first == second,
            _ => false
        }
    }
}

// A checked function and its source location, retained even when other functions also have gaps.
pub copy type BorrowGap {
    pub span: Span
    pub kind: BorrowGapKind
    pub module_index: usize
    pub function_index: usize
}

extend BorrowGap {
    pub fn code(): u32 {
        match self.kind {
            BorrowGapKind.MissingBody => 0u32,
            BorrowGapKind.Unsupported(code) => code
        }
    }

    pub fn message(): read [u8] from static {
        match self.kind {
            BorrowGapKind.MissingBody => b"checked function has no borrow lowering body",
            BorrowGapKind.Unsupported(_) => b"borrow lowering does not support this construct"
        }
    }
}

// A remap miss identifies the first affected checked declaration when source is available.
pub copy enum LoweringError { Inconsistent(Span), Unsupported(Span, UnsupportedReason), Invalid(InvalidIr), Uninitialized(Span, Span), DelayedBinding(Span, bool, Span?), Borrow(Span, LoanViolation, Span?), BorrowGap(BorrowGap), SummaryRemapMiss(Span?) }

copy type Value { slot: usize; value_type: DataType; root: usize? }

extend Value {
    fn scalar(span: Span): Scalar throws LoweringError {
        let present(scalar) = self.value_type.scalar() else { throw LoweringError.Inconsistent(span) }
        scalar
    }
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
    Read(usize, Span), Move(usize, Span), Initialize(usize),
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
    GuardBranch(NodeId, usize, usize?, usize, Span, usize, usize?, (nylon_types.EnumId, usize, usize, NodeId, u32)?, usize?),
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
    StageArmPayloads(usize, Span), LoadStagedPayload(usize, Span),
    BindTuplePattern(NodeId), BindOwnedTuplePattern(NodeId, usize),
    BindNestedPattern(NodeId, usize?, usize?, usize, NodeId?),
    ConstructPresent(CopyPayload, Span), BlackBox(NodeId),
    Unit(Span), Boolean(bool, Span), Discard(Span), DropRoot(usize, Span), ForgetRoot(usize, Span), Enter(usize), Jump(usize), MoveLocal(usize, Span)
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
    guard_bindings: List<List<(usize, usize)>>
    guard_restores: Map<usize, (usize, usize?)>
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
    fn current_span(): Span { self.blocks[self.current].span }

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
                self.blocks[self.current].locals.push(LocalEvent.Move(base + member, span))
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
        self.blocks[self.current].locals.push(LocalEvent.Move(id, span))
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
                else if is_unborrowable_owner(mut self.types, value.value_type) {
                    throw LoweringError.Unsupported(span, UnsupportedReason.OwnedPlaceBorrow)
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
            let root = if let present(root) = value.root { root } else {
                let root = self.owned.len()
                self.owned.push(OwnedRoot(self.types.product_data(id), none))
                self.blocks[self.current].instructions.push(Instruction(Operation.InitOwned(root, value.slot), span))
                root
            }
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
