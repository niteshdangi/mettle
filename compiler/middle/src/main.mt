import alloc.hash_map.{ Map, Set }
import alloc.vec.{ List, with_capacity }
import mettle_foundation.{ Diagnostics, Span }
import mettle_frontend.{ AsyncKind, Binding, BodyFacts, CheckedModule, Expression, IntegerMethod, ModuleLink, MutArgument, SourceFile, SourceModule, source_file }
import mettle_frontend as frontend
import mettle_ir.{ ArrayArgument, Assembly, Arithmetic, Bitwise, Block, Comparison, Edge, ExtOp, Function, FunctionId, Instruction,
    Enumeration, InvalidIr, Module, Operation, OwnedRoot, Product, Program, Shift, StaticArray, StaticId, StaticStorage,
    Terminator, VariantFields, VerifiedProgram, verify }
import mettle_syntax.{ Kind, NodeId, NodeKind, Parsed, SyntaxNode, byte_string, text_literal }
import mettle_types.{ AssemblyRegister, CopyPayload, DataType, EffectPayload, EnumId, EnumRepresentation, FieldType, InlineHint, OutcomeType, Pointee, ProductId, Scalar, ScalarArray, SliceBacking, SliceElement, TypeIdentity }

pub copy enum LoweringError { Inconsistent(Span), Unsupported(Span), Invalid(InvalidIr), Uninitialized(Span) }

fn child(read parsed: Parsed, parent: SyntaxNode, index: usize): NodeId {
    parsed.children[parent.children.begin as usize + index]
}

copy type Value { slot: usize; value_type: DataType; root: usize? }

fn owns_value(read checked: List<CheckedModule>, ty: DataType): bool {
    match ty {
        DataType.Product(id) => {
            let p = read checked[id.module_index].products[id.index]
            !p.copyable && !(p.layout.is_none() && p.fields.len() == 1usize)
        },
        DataType.Enumeration(id) => !checked[id.module_index].enumerations[id.index].copyable,
        DataType.Optional(payload) => owns_value(checked, payload.value_type()),
        DataType.Outcome(outcome) => owns_value(checked, outcome.ok.value_type()) || owns_value(checked, outcome.err.value_type()),
        _ => false
    }
}

extend Value {
    fn scalar(span: Span): Scalar throws LoweringError {
        let present(scalar) = self.value_type.scalar() else { throw LoweringError.Inconsistent(span) }
        scalar
    }
}

fn value_type(fact: Expression): DataType? {
    if fact.view.is_present() { fact.view }
    else if let present(id) = fact.product { present(DataType.Product(id)) }
    else if let present(id) = fact.enumeration { present(DataType.Enumeration(id)) }
    else if let present(callable) = fact.callable { present(DataType.Callable(callable)) }
    else if let present(pointer) = fact.pointer { present(DataType.Pointer(pointer)) }
    else if let present(outcome) = fact.outcome { present(DataType.Outcome(outcome)) }
    else if let present(payload) = fact.optional { present(DataType.Optional(payload)) }
    else if let present(scalar) = fact.scalar { present(DataType.Scalar(scalar)) }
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

copy enum LocalEvent { Read(usize, Span), Move(usize), Initialize(usize) }
copy enum Initialization { RequiresEntry, Initialized, Moved }

fn successors(read terminator: Terminator): (usize?, usize?) {
    match terminator {
        Terminator.Jump(edge) => (present(edge.block), none),
        Terminator.Branch(_, yes, no) | Terminator.SwitchOutcome(_, _, yes, no) | Terminator.SwitchOwnedOutcome(_, _, _, _, yes, no) | Terminator.SwitchOptional(_, _, yes, no) | Terminator.SwitchOwnedOptional(_, _, _, yes, no) | Terminator.BranchVariant(_, _, _, yes, no) | Terminator.BranchOwnedVariant(_, _, _, _, yes, no) | Terminator.BranchReadVariant(_, _, _, yes, no) | Terminator.BranchOptionalCell(_, _, yes, no) =>
            (present(yes.block), present(no.block)),
        Terminator.Invoke(_, _, normal, error, _) => (
            if let present(edge) = normal { present(edge.block) } else { none }, present(error.block)),
        Terminator.Return(_) | Terminator.Raise(_) | Terminator.Abort | Terminator.CallNever(_, _, _, _) => (none, none)
    }
}

fn verify_initialization(read blocks: List<PendingBlock>): Unit throws LoweringError {
    var predecessors = with_capacity<List<usize>>(blocks.len())
    for _ in 0usize..blocks.len() { predecessors.push(List<usize>()) }
    var reachable = with_capacity<bool>(blocks.len())
    reachable.resize(blocks.len(), false)
    reachable[0usize] = true
    var visit = List<usize>()
    visit.push(0usize)
    var transfers = Map<(usize, usize), Initialization>()
    var required_reads = List<(usize, usize, Span)>()
    while let present(block) = visit.pop() {
        let current = read blocks[block]
        let present(terminator) = current.terminator.as_view() else { throw LoweringError.Inconsistent(current.span) }
        let (first, second) = successors(terminator)
        for successor in [second, first] {
            let present(next) = successor else { continue }
            if next >= blocks.len() { throw LoweringError.Inconsistent(current.span) }
            let predecessor = block
            predecessors[next].push(predecessor)
            if !reachable[next] {
                reachable[next] = true
                visit.push(next)
            }
        }
        for event in current.locals.as_slice() {
            let slot = match event {
                LocalEvent.Read(slot, _) | LocalEvent.Move(slot) | LocalEvent.Initialize(slot) => slot
            }
            let state = match event {
                LocalEvent.Read(_, span) => {
                    if let present(previous) = transfers.get((block, slot)) {
                        if let Initialization.Moved = *previous { throw LoweringError.Uninitialized(span) }
                        continue
                    }
                    required_reads.push((block, slot, span))
                    Initialization.RequiresEntry
                },
                LocalEvent.Move(_) => Initialization.Moved,
                LocalEvent.Initialize(_) => Initialization.Initialized
            }
            let _ = transfers.insert((block, slot), state)
        }
    }
    var checked = Set<(usize, usize)>()
    for (block, slot, span) in required_reads.as_slice() {
        if !checked.insert((block, slot)) { continue }
        visit.push(block)
        while let present(current) = visit.pop() {
            for previous in predecessors[current].as_slice() {
                if let present(state) = transfers.get((previous, slot)) {
                    if let Initialization.Moved = *state { throw LoweringError.Uninitialized(span) }
                    if let Initialization.Initialized = *state { continue }
                }
                if checked.insert((previous, slot)) { visit.push(previous) }
            }
        }
    }
}

copy enum Work {
    Evaluate(NodeId), Binary(NodeId), Negate(Span), Complement(Span), Cast(NodeId), Call(NodeId, usize), Chain(NodeId, u32),
    CallWithArrays(NodeId, bool), StackSlice(NodeId, NodeId), ByteArrayView(u32, bool, ProductId?, Span),
    ByteSliceReborrow(u32, usize, bool, ProductId?, Span),
    PointerMethod(NodeId), PtrIntrinsic(NodeId), ListIndex(ProductId, NodeId, NodeId, bool, Span), ToVec(FunctionId, NodeId, Span), IntegerMethod(IntegerMethod, Span), IntegerBigEndianBytes(Span),
    SelectIf(NodeId), SelectIfOptional(NodeId, usize?), SelectOptionalOr(NodeId, Span), SelectMatch(NodeId), EnterReadArm(usize, usize), TestPattern(NodeId), SelectShort(NodeId, bool), SelectChain(NodeId, u32),
    IfClause(NodeId, NodeId, u32, u32, usize, usize?, usize), IfGuard(NodeId, NodeId, u32, u32, usize, usize?, usize),
    GuardBranch(NodeId, usize, usize?, usize, Span, usize),
    LoopBody(NodeId, NodeId?), LoopEnd(Span), Transfer(NodeId),
    WhileClause(NodeId, u32, u32), WhileGuard(NodeId, u32, u32), WhileSingle(NodeId, NodeId),
    ForStart(NodeId, NodeId), ForArray(NodeId, NodeId), ForStep(Span, bool), ContinueLoop(Span),
    CopyOptional(usize, Span, bool), ListEnd(bool, Span),
    Bind(NodeId), Assign(NodeId), Assembly(NodeId), Project(NodeId), SliceLength(Span, bool), SliceIndex(Span, bool),
    StaticArrayIndex(NodeId, usize), StaticArrayView(usize, Span), ArrayLiteral(NodeId), ArrayIndex(NodeId, bool), Return(Span), LeaveScope(usize, Span), LeaveScopeKeep(usize),
    SliceRange(bool, bool, bool, bool, Span),
    BytePointer(NodeId),
    Borrow(MutArgument, Span, bool), BorrowTemporary(Span), Raise(Span), UnwrapOutcome(Span), Await(NodeId),
    ConstructOutcome(OutcomeType, bool, Span), BindPayload(usize, Span), BindOwnedPayload(usize?, usize, Span),
    BindTuplePattern(NodeId), BindOwnedTuplePattern(NodeId, usize),
    BindNestedPattern(NodeId, usize?, usize?, usize, NodeId?),
    ConstructPresent(CopyPayload, Span), BlackBox(NodeId),
    Unit(Span), Boolean(bool, Span), Discard(Span), DropRoot(usize, Span), ForgetRoot(usize, Span), Enter(usize), Jump(usize), MoveLocal(usize)
}

type CoroutinePlan {
    fields: List<DataType>
    param_count: usize
    local_fields: Map<usize, usize>
    await_fields: Map<u32, usize>
    await_order: List<u32>
}

type AsyncState {
    coro_id: ProductId
    poll_enum: EnumId
    body_error: DataType?
    body_result: DataType
    param_count: usize
    local_count: usize
    plan: CoroutinePlan
    await_indices: Map<u32, usize>
    resumes: List<usize>
}

type Builder {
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
    split_locals: Map<usize, usize>
    async_state: AsyncState?
}

extend Builder {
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

    mut fn bind_maybe_split(read expressions: BodyFacts, read checked: List<CheckedModule>, id: usize, value: Value, span: Span,
        tracked_parameter: bool = false): Unit throws LoweringError {
        if self.split_targets.contains(id), let DataType.Product(product) = value.value_type, let present(source_root) = value.root {
            let parts = try split_owned_product(mut self, checked, product, source_root, span)
            let base = self.local_indices.len()
            self.local_indices.resize(base + parts.len(), none)
            let stored_base = base
            let _ = self.split_locals.insert(id, stored_base)
            for index in 0usize..parts.len() {
                let part = parts[index]
                try self.bind_raw(base + index, part, span, true)
            }
            return
        }
        try self.bind(expressions, id, value, span, tracked_parameter)
    }

    mut fn leave_scope(size: usize, span: Span, reachable: bool): Unit {
        while self.locals.len() > size {
            let binding = self.locals.pop().or_panic()
            if binding.id < self.local_indices.len() { self.local_indices[binding.id] = none }
            if reachable { self.drop_value(binding.value, span) }
        }
    }

    mut fn emit(take operation: Operation, scalar: Scalar, span: Span): Unit {
        self.emit_value(take operation, DataType.Scalar(scalar), span)
    }

    mut fn emit_value(take operation: Operation, value_type: DataType, span: Span): Unit {
        let block = mut self.blocks[self.current]
        let slot = block.parameters.len() + block.instructions.len()
        block.instructions.push(Instruction(take operation, span))
        self.values.push(Value(slot, value_type, none))
    }

    mut fn new_root(ty: DataType, parameter: usize? = none): Value {
        let owned_ty = if let DataType.ProductPlace(id) = ty { DataType.Product(id) } else { ty }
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

    mut fn take_value(value: Value, span: Span): Value throws LoweringError {
        if let present(root) = value.root {
            self.emit_value(Operation.MoveOwned(root), value.value_type, span)
            try self.pop_value(span)
        } else { value }
    }

    mut fn consume_local(id: usize, span: Span): Value throws LoweringError {
        if self.split_locals.contains_key(id) { throw LoweringError.Uninitialized(span) }
        let position = try self.local_position(id, span)
        let owner = self.locals[position].value
        self.blocks[self.current].locals.push(LocalEvent.Read(id, span))
        self.blocks[self.current].locals.push(LocalEvent.Move(id))
        owner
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
            self.emit_value(Operation.Parameter(0usize), DataType.ProductPlace(coro_id), span)
            let self_param = try self.pop_value(span)
            self.emit_value(Operation.ProjectStorage(coro_id, 0usize, self_param.slot), DataType.ScalarPlace(Scalar.I32), span)
            let state_ptr = try self.pop_value(span)
            self.emit(Operation.Integer(Scalar.I32, 0xfffffffeu128), Scalar.I32, span)
            let done_code = try self.pop_value(span)
            try self.store(state_ptr, done_code, span)
            let output = try self.take_value(value, span)
            let payload_slot = if let present(err_ty) = body_error {
                let present(ok_payload) = body_result.effect_payload() else { throw LoweringError.Inconsistent(span) }
                let present(err_payload) = err_ty.effect_payload() else { throw LoweringError.Inconsistent(span) }
                let outcome = OutcomeType(ok_payload, err_payload)
                self.emit_value(Operation.ConstructOutcome(outcome, raised, output.slot), DataType.Outcome(outcome), span)
                (try self.pop_value(span)).slot
            } else { output.slot }
            self.emit_value(Operation.ConstructVariant(poll_enum, 0usize, alloc.vec.from_array([payload_slot])),
                DataType.Enumeration(poll_enum), span)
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
            if value.value_type.is(DataType.ProductPlace(id)) {
                try self.finish(value, false, span)
                return
            }
            self.drop_roots(0usize, span, none)
            self.emit_value(Operation.FinishResult, DataType.ProductPlace(id), span)
            let result = try self.pop_value(span)
            self.close(Terminator.Return(result.slot))
        } else { try self.finish(value, false, span) }
    }

    mut fn read_value(value: Value, span: Span, writable: bool = false): Value throws LoweringError {
        if let present(root) = value.root {
            let projected = if writable { value.value_type.as_place() } else { value.value_type.as_read_place() }
            let present(place) = projected else { throw LoweringError.Unsupported(span) }
            self.emit_value(Operation.BorrowOwned(root, writable), place, span)
            try self.pop_value(span)
        } else { value }
    }

    mut fn pop_value(span: Span): Value throws LoweringError {
        let present(value) = self.values.pop() else { throw LoweringError.Inconsistent(span) }
        value
    }

    mut fn load(value: Value, span: Span): Value throws LoweringError {
        if let present(stored) = value.value_type.stored_type() {
            self.emit_value(Operation.LoadStorage(value.slot), stored, span)
            try self.pop_value(span)
        } else { value }
    }

    mut fn address(value: Value, span: Span): Unit throws LoweringError {
        if let DataType.RegionProduct(id, _) = value.value_type {
            self.emit_value(Operation.LocalStorage(DataType.Product(id), value.slot), DataType.ProductPlace(id), span)
            return
        }
        let present(place) = value.value_type.as_place() else { throw LoweringError.Inconsistent(span) }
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

    mut fn borrow_default(value: Value, id: mettle_types.ProductId, copyable: bool, span: Span): Unit throws LoweringError {
        if copyable {
            try self.address(value, span)
        } else {
            let root = self.owned.len()
            self.owned.push(OwnedRoot(DataType.Product(id), none))
            self.blocks[self.current].instructions.push(Instruction(Operation.InitOwned(root, value.slot), span))
            self.emit_value(Operation.BorrowOwned(root, false), DataType.ReadProductPlace(id), span)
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

    mut fn invoke(target: mettle_ir.InvokeTarget, take arguments: List<usize>, result: DataType?, error: DataType,
        span: Span, first_default: usize? = none, owned_result: bool = false, owned_error: bool = false): Unit throws LoweringError {
        let failed_owner = if owned_error { present(self.new_root(error)) } else { none }
        let succeeded = if result.is_present() { present(self.continuation(result, span, owned_result)) } else { none }
        let success_root = if let present(block) = succeeded, let present(value) = self.blocks[block].result_root { value.root } else { none }
        let failure_root = if let present(value) = failed_owner { value.root } else { none }
        let failed = if !self.owned.is_empty() {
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
            let mettle_ir.InvokeTarget.Direct(id) = target else { throw LoweringError.Inconsistent(span) }
            mettle_ir.InvokeTarget.DirectOwned(id, success_root, failure_root)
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

fn pattern_count(item: SyntaxNode): u32 {
    if item.kind.is(NodeKind.PatternOr) { item.children.end - item.children.begin } else { 1u32 }
}

fn pattern_alternative(read parsed: Parsed, pattern: NodeId, item: SyntaxNode, index: u32): NodeId {
    if item.kind.is(NodeKind.PatternOr) { child(parsed, item, index as usize) } else { pattern }
}

fn enum_test(read expressions: BodyFacts, variant: NodeId, operand: usize, span: Span): Operation throws LoweringError {
    let present(fact) = expressions.expression(variant) else { throw LoweringError.Inconsistent(span) }
    let present(Binding.PatternVariant(bits)) = fact.binding else { throw LoweringError.Inconsistent(span) }
    let present(owner) = fact.enumeration else { throw LoweringError.Inconsistent(span) }
    Operation.EnumTest(owner, bits, operand)
}

fn dispatch_pattern(mut builder: Builder, read parsed: Parsed, read expressions: BodyFacts, read checked: List<CheckedModule>,
    pattern: NodeId, matched: usize, missed: usize): Unit throws LoweringError {
    let item = parsed.nodes[pattern.index as usize]
    let count = pattern_count(item)
    for index in 0u32..count {
        let id = pattern_alternative(parsed, pattern, item, index)
        let at = parsed.nodes[id.index as usize].span
        let input = try builder.pop_value(at)
        let last = index + 1u32 == count
        if let present(pf) = expressions.expression(id),
            let present(Binding.PayloadPattern(ordinal, first)) = pf.binding,
            let present(owner) = pf.enumeration {
            let pnode = parsed.nodes[id.index as usize]
            let end = pnode.children.end
            let accept = builder.continuation(none, at)
            let yes = builder.edge(accept)
            let variant_types = read checked[owner.module_index].enumerations[owner.index].variants[ordinal].types
            for pos in first..end {
                let fidx = (pos - first) as usize
                let fid = parsed.children[pos as usize]
                let fty = if let present(ff) = expressions.expression(fid), let present(t) = value_type(ff) { t }
                    else if fidx < variant_types.len() { variant_types[fidx] }
                    else { throw LoweringError.Inconsistent(at) }
                builder.blocks[accept].parameters.push(fty)
            }
            let in_slot = input.slot
            builder.values.push(input)
            let next = if last { missed } else { builder.continuation(none, at) }
            let no = builder.edge(next)
            builder.close(Terminator.BranchVariant(owner, ordinal, in_slot, take yes, take no))
            builder.enter(accept)
            for _ in first..end { let _ = try builder.pop_value(at) }
            let jump_matched = builder.edge(matched)
            builder.close(Terminator.Jump(take jump_matched))
            if !last { builder.enter(next) }
            continue
        }
        builder.emit(try enum_test(expressions, id, input.slot, at), Scalar.Bool, at)
        let condition = try builder.pop_value(at)
        let yes = builder.edge(matched)
        builder.values.push(input)
        let next = if last { missed } else { builder.continuation(none, at) }
        let no = builder.edge(next)
        builder.close(Terminator.Branch(condition.slot, take yes, take no))
        if !last { builder.enter(next) }
    }
}

fn lower_pattern_test(mut builder: Builder, read source: SourceFile, read parsed: Parsed, read expressions: BodyFacts, read checked: List<CheckedModule>,
    condition_id: NodeId, span: Span): Unit throws LoweringError {
    let saved_mark = builder.locals.len()
    let condition_node = parsed.nodes[condition_id.index as usize]
    let pattern = child(parsed, condition_node, 0usize)
    let item = parsed.nodes[pattern.index as usize]
    let input = try builder.pop_value(span)
    if let present(cond_fact) = expressions.expression(condition_id),
        let present(Binding.OptionalPattern(binding_index)) = cond_fact.binding {
        let DataType.Optional(payload) = input.value_type else { throw LoweringError.Inconsistent(span) }
        let joined = builder.continuation(present(DataType.Scalar(Scalar.Bool)), span)
        let matched = builder.continuation(present(payload.value_type()), span)
        let missed = builder.continuation(none, span)
        let taken = builder.edge(matched)
        let skipped = builder.edge(missed)
        builder.close(Terminator.SwitchOptional(payload, input.slot, take taken, take skipped))
        builder.enter(missed)
        builder.emit(Operation.Boolean(false), Scalar.Bool, span)
        let no = builder.edge(joined)
        builder.close(Terminator.Jump(take no))
        builder.enter(matched)
        let data = try builder.pop_value(span)
        if let present(index) = binding_index {
            try builder.bind(expressions, index, data, span)
            while builder.locals.len() > saved_mark { let _ = builder.locals.pop() }
            builder.emit(Operation.Boolean(true), Scalar.Bool, span)
            let yes = builder.edge(joined)
            builder.close(Terminator.Jump(take yes))
        } else if item.children.end - item.children.begin >= 2u32 {
            let sub_id = child(parsed, item, 1usize)
            let sub_node = parsed.nodes[sub_id.index as usize]
            if sub_node.kind.is(NodeKind.PatternTuple) {
                try lower_tuple_pattern(mut builder, source, parsed, expressions, checked, sub_id, data)
                while builder.locals.len() > saved_mark { let _ = builder.locals.pop() }
                builder.emit(Operation.Boolean(true), Scalar.Bool, span)
                let yes = builder.edge(joined)
                builder.close(Terminator.Jump(take yes))
            } else if let present(sf) = expressions.expression(sub_id),
                let present(Binding.PayloadPattern(ordinal, first)) = sf.binding,
                let present(owner) = sf.enumeration {
                let sub_end = sub_node.children.end
                let vtypes = read checked[owner.module_index].enumerations[owner.index].variants[ordinal].types
                let inner_ok = builder.continuation(none, sub_node.span)
                let yes_edge = builder.edge(inner_ok)
                for pp in first..sub_end {
                    let fidx = (pp - first) as usize
                    let cid = parsed.children[pp as usize]
                    let cty = if let present(cf) = expressions.expression(cid), let present(t) = value_type(cf) { t }
                        else if fidx < vtypes.len() { vtypes[fidx] }
                        else { throw LoweringError.Inconsistent(sub_node.span) }
                    builder.blocks[inner_ok].parameters.push(cty)
                }
                let inner_miss = builder.continuation(none, sub_node.span)
                let no_edge = builder.edge(inner_miss)
                builder.close(Terminator.BranchVariant(owner, ordinal, data.slot, take yes_edge, take no_edge))
                builder.enter(inner_miss)
                builder.emit(Operation.Boolean(false), Scalar.Bool, span)
                let jno = builder.edge(joined)
                builder.close(Terminator.Jump(take jno))
                builder.enter(inner_ok)
                var popped = with_capacity<Value>((sub_end - first) as usize)
                for _ in first..sub_end { popped.push(try builder.pop_value(sub_node.span)) }
                popped.reverse()
                builder.emit(Operation.Boolean(true), Scalar.Bool, span)
                let jyes = builder.edge(joined)
                builder.close(Terminator.Jump(take jyes))
            } else if let present(sf) = expressions.expression(sub_id),
                let present(Binding.PatternVariant(bits)) = sf.binding,
                let present(owner) = sf.enumeration {
                builder.emit(Operation.EnumTest(owner, bits, data.slot), Scalar.Bool, sub_node.span)
                let jres = builder.edge(joined)
                builder.close(Terminator.Jump(take jres))
            } else {
                builder.emit(Operation.Boolean(true), Scalar.Bool, span)
                let yes = builder.edge(joined)
                builder.close(Terminator.Jump(take yes))
            }
        } else {
            builder.emit(Operation.Boolean(true), Scalar.Bool, span)
            let yes = builder.edge(joined)
            builder.close(Terminator.Jump(take yes))
        }
        builder.enter(joined)
        return
    }
    let count = pattern_count(item)
    for index in 0u32..count {
        let id = pattern_alternative(parsed, pattern, item, index)
        if parsed.nodes[id.index as usize].kind.is(NodeKind.PatternWildcard) {
            builder.emit(Operation.Boolean(true), Scalar.Bool, span)
            return
        }
    }
    if count == 1u32 {
        if let present(pf) = expressions.expression(pattern),
            let present(Binding.PayloadPattern(ordinal, first)) = pf.binding,
            let present(owner) = pf.enumeration, input.root.is_none() {
            let p_end = item.children.end
            let vtypes = read checked[owner.module_index].enumerations[owner.index].variants[ordinal].types
            let joined = builder.continuation(present(DataType.Scalar(Scalar.Bool)), span)
            let matched = builder.continuation(none, span)
            let yes_edge = builder.edge(matched)
            for pp in first..p_end {
                let fidx = (pp - first) as usize
                let cid = parsed.children[pp as usize]
                let cty = if let present(cf) = expressions.expression(cid), let present(t) = value_type(cf) { t }
                    else if fidx < vtypes.len() { vtypes[fidx] }
                    else { throw LoweringError.Inconsistent(span) }
                builder.blocks[matched].parameters.push(cty)
            }
            let missed = builder.continuation(none, span)
            let no_edge = builder.edge(missed)
            builder.close(Terminator.BranchVariant(owner, ordinal, input.slot, take yes_edge, take no_edge))
            builder.enter(missed)
            builder.emit(Operation.Boolean(false), Scalar.Bool, span)
            let jno = builder.edge(joined)
            builder.close(Terminator.Jump(take jno))
            builder.enter(matched)
            for _ in first..p_end { let _ = try builder.pop_value(span) }
            builder.emit(Operation.Boolean(true), Scalar.Bool, span)
            let jyes = builder.edge(joined)
            builder.close(Terminator.Jump(take jyes))
            builder.enter(joined)
            return
        }
        builder.emit(try enum_test(expressions, pattern, input.slot, span), Scalar.Bool, span)
        return
    }
    let joined = builder.continuation(present(DataType.Scalar(Scalar.Bool)), span)
    let matched = builder.continuation(none, span)
    builder.values.push(input)
    let missed = builder.continuation(none, span)
    try dispatch_pattern(mut builder, parsed, expressions, checked, pattern, matched, missed)
    builder.enter(missed)
    let _ = try builder.pop_value(span)
    builder.emit(Operation.Boolean(false), Scalar.Bool, span)
    let no = builder.edge(joined)
    builder.close(Terminator.Jump(take no))
    builder.enter(matched)
    builder.emit(Operation.Boolean(true), Scalar.Bool, span)
    let yes = builder.edge(joined)
    builder.close(Terminator.Jump(take yes))
    builder.enter(joined)
}

fn field_data_type(field: FieldType, span: Span): DataType throws LoweringError {
    match field {
        FieldType.Scalar(scalar) => DataType.Scalar(scalar),
        FieldType.Array(array) => DataType.Array(array),
        FieldType.Product(target) => DataType.Product(target),
        FieldType.Enumeration(target) => DataType.Enumeration(target),
        FieldType.StaticBytes => DataType.StaticBytes,
        FieldType.StaticText => DataType.StaticText,
        FieldType.RegionSlice(pointee, 0usize) => {
            let present(element) = SliceElement.from_pointee(pointee) else { throw LoweringError.Inconsistent(span) }
            SliceBacking.Anonymous.view(element)
        },
        FieldType.Optional(payload) => DataType.Optional(payload),
        FieldType.Outcome(outcome) => DataType.Outcome(outcome),
        FieldType.Callable(id) => DataType.Callable(id),
        FieldType.ByteSlicePointer(access) => DataType.ByteSlicePointer(access),
        FieldType.ThinPointer(access, pointee) => DataType.Pointer(mettle_types.ThinPointer(access, pointee)),
        _ => { throw LoweringError.Inconsistent(span) }
    }
}

fn split_owned_product(mut builder: Builder, read checked: List<CheckedModule>, product: ProductId,
    source_root: usize, span: Span): List<Value> throws LoweringError {
    let fields = read checked[product.module_index].products[product.index].fields
    var types = with_capacity<DataType>(fields.len())
    var needs_borrow = false
    for field in fields.as_slice() {
        let ty = try field_data_type(field.field_type, span)
        if !owns_value(checked, ty) { needs_borrow = true }
        types.push(ty)
    }
    let borrowed = if needs_borrow {
        builder.emit_value(Operation.BorrowOwned(source_root, false), DataType.ReadProductPlace(product), span)
        present((try builder.pop_value(span)).slot)
    } else { none }
    var results = with_capacity<Value>(types.len())
    var destinations = with_capacity<usize?>(types.len())
    for index in 0usize..types.len() {
        let ty = types[index]
        if owns_value(checked, ty) {
            let dest = builder.new_root(ty)
            let dest_root = dest.root
            destinations.push(dest_root)
            results.push(dest)
        } else {
            let present(place) = borrowed else { throw LoweringError.Inconsistent(span) }
            builder.emit_value(Operation.LoadField(product, index, place), ty, span)
            let loaded = try builder.pop_value(span)
            destinations.push(none)
            results.push(loaded)
        }
    }
    builder.blocks[builder.current].instructions.push(Instruction(Operation.SplitOwned(product, source_root, take destinations), span))
    results
}

fn nested_miss_edge(mut builder: Builder, missed_blk: usize?, mark: usize, at: Span): Edge {
    if let present(mb) = missed_blk {
        var has_owned = false
        for li in mark..builder.locals.len() {
            if builder.locals[li].value.root.is_present() { has_owned = true; break }
        }
        if has_owned {
            let drop_blk = builder.continuation(none, at)
            let e = builder.edge(drop_blk)
            let prev = builder.current
            var saved_vals = List<Value>()
            for v in builder.values.as_slice() { saved_vals.push(v) }
            var saved_slots = List<usize>()
            for lb in builder.locals.as_slice() { saved_slots.push(lb.value.slot) }
            builder.enter(drop_blk)
            var saved = List<LocalValue>()
            while builder.locals.len() > mark {
                let lb = builder.locals.pop().or_panic()
                builder.drop_value(lb.value, at)
                saved.push(lb)
            }
            let to_mb = builder.edge(mb)
            builder.close(Terminator.Jump(take to_mb))
            while let present(lb) = saved.pop() { builder.locals.push(lb) }
            for li in 0usize..saved_slots.len() { builder.locals[li].value.slot = saved_slots[li] }
            builder.values = take saved_vals
            builder.current = prev
            return e
        }
        var saved = List<LocalValue>()
        while builder.locals.len() > mark { saved.push(builder.locals.pop().or_panic()) }
        let e = builder.edge(mb)
        while let present(lb) = saved.pop() { builder.locals.push(take lb) }
        return e
    }
    let ab = builder.continuation(none, at)
    let e = builder.edge(ab)
    let prev = builder.current
    builder.enter(ab)
    builder.close(Terminator.Abort)
    builder.current = prev
    e
}

fn find_slot_in_node(read source: SourceFile, read parsed: Parsed, read expressions: BodyFacts,
    root_id: NodeId, read target_name: [u8]): usize? {
    var stack = List<NodeId>()
    stack.push(root_id)
    while let present(nid) = stack.pop() {
        let n = parsed.nodes[nid.index as usize]
        if n.kind.is(NodeKind.Name) {
            let sp = read source.bytes.as_slice()[n.span.begin as usize..n.span.end as usize]
            if sp == target_name {
                if let present(f) = expressions.expression(nid) {
                    match f.binding {
                        present(Binding.Local(slot)) | present(Binding.TakeLocal(slot)) | present(Binding.TakeOwned(false, slot)) => { return present(slot) },
                        _ => {}
                    }
                }
                if let present(MutArgument.Local(slot, _)) = expressions.mutable_argument(nid) { return present(slot) }
            }
        }
        if n.kind.is(NodeKind.Unary), let present(f) = expressions.expression(nid) {
            let found: usize? = match f.binding {
                present(Binding.TakeLocal(slot)) | present(Binding.TakeOwned(false, slot)) => present(slot),
                _ => none
            }
            if let present(slot) = found, n.children.end > n.children.begin {
                let ch = parsed.nodes[child(parsed, n, 0usize).index as usize]
                if ch.kind.is(NodeKind.Name), read source.bytes.as_slice()[ch.span.begin as usize..ch.span.end as usize] == target_name {
                    return present(slot)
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

fn resolve_pattern_variant(read source: SourceFile, read parsed: Parsed, read checked: List<CheckedModule>,
    owner: EnumId, pnode: SyntaxNode): (usize, u32)? {
    let enum_def = read checked[owner.module_index].enumerations[owner.index]
    let begin = pnode.children.begin
    let end = pnode.children.end
    var pos = begin
    while pos < end {
        let cn = parsed.nodes[parsed.children[pos as usize].index as usize]
        if cn.kind.is(NodeKind.Name) {
            let sp = read source.bytes.as_slice()[cn.span.begin as usize..cn.span.end as usize]
            if let present(ord) = enum_def.variant_indices.get(sp.to_vec()) {
                let remaining = (end - (pos + 1u32)) as usize
                if remaining == enum_def.variants[*ord].types.len() {
                    return present((*ord, pos + 1u32))
                }
            }
        }
        pos += 1u32
    }
    none
}

fn collect_pattern_bindings(read source: SourceFile, read parsed: Parsed, read expressions: BodyFacts, read checked: List<CheckedModule>,
    pat_id: NodeId, mut slots: List<usize>, mut types: List<DataType>, read_mode: bool,
    scope_node: NodeId? = none, expected_ty: DataType? = none): Unit {
    let pnode = parsed.nodes[pat_id.index as usize]
    if pnode.kind.is(NodeKind.PatternWildcard) { return }
    if pnode.kind.is(NodeKind.PatternOr) {
        if pnode.children.end > pnode.children.begin {
            collect_pattern_bindings(source, parsed, expressions, checked, child(parsed, pnode, 0usize), mut slots, mut types, read_mode, scope_node, expected_ty)
        }
        return
    }
    if let present(pf) = expressions.expression(pat_id) {
        match pf.binding {
            present(Binding.Local(slot)) => {
                let ty_opt = if let present(t) = value_type(pf) { present(t) } else { expected_ty }
                if let present(ty) = ty_opt {
                    var seen = false
                    for s in slots.as_slice() { if s == slot { seen = true; break } }
                    if !seen {
                        let stored_ty = if read_mode && owns_value(checked, ty) { ty.as_read_place().or(ty) } else { ty }
                        slots.push(slot)
                        types.push(stored_ty)
                    }
                }
                return
            },
            present(Binding.OptionalPattern(present(slot))) | present(Binding.TaggedPattern(_, present(slot))) => {
                let ty = if let present(DataType.Optional(payload)) = value_type(pf) {
                    payload.value_type()
                } else if let present(DataType.Outcome(outcome)) = value_type(pf) {
                    if let present(Binding.TaggedPattern(true, _)) = pf.binding { outcome.err.value_type() } else { outcome.ok.value_type() }
                } else if let present(t) = value_type(pf) { t }
                else if let present(DataType.Optional(payload)) = expected_ty { payload.value_type() }
                else if let present(DataType.Outcome(outcome)) = expected_ty {
                    if let present(Binding.TaggedPattern(true, _)) = pf.binding { outcome.err.value_type() } else { outcome.ok.value_type() }
                } else if let present(t) = expected_ty { t } else { return }
                var seen = false
                for s in slots.as_slice() { if s == slot { seen = true; break } }
                if !seen {
                    let stored_ty = if read_mode && owns_value(checked, ty) { ty.as_read_place().or(ty) } else { ty }
                    slots.push(slot)
                    types.push(stored_ty)
                }
                return
            },
            present(Binding.OptionalPattern(none)) | present(Binding.TaggedPattern(_, none)) => {
                if pnode.children.end - pnode.children.begin >= 2u32 {
                    let sub_ty: DataType? = if let present(DataType.Optional(payload)) = expected_ty { present(payload.value_type()) }
                        else if let present(DataType.Outcome(outcome)) = expected_ty {
                            if let present(Binding.TaggedPattern(true, _)) = pf.binding { present(outcome.err.value_type()) } else { present(outcome.ok.value_type()) }
                        } else if let present(DataType.ByteSlicePointer(_)) = expected_ty { present(DataType.BorrowedBytes) }
                        else { none }
                    collect_pattern_bindings(source, parsed, expressions, checked, child(parsed, pnode, 1usize), mut slots, mut types, read_mode, scope_node, sub_ty)
                }
                return
            },
            present(Binding.PayloadPattern(ordinal, first)) => {
                let end = pnode.children.end
                let vtypes_opt = if let present(owner) = pf.enumeration { present(owner) } else { none }
                for pos in first..end {
                    let cid = parsed.children[pos as usize]
                    let fidx = (pos - first) as usize
                    let fty: DataType? = if let present(owner) = vtypes_opt, fidx < checked[owner.module_index].enumerations[owner.index].variants[ordinal].types.len() {
                        present(checked[owner.module_index].enumerations[owner.index].variants[ordinal].types[fidx])
                    } else { none }
                    if let present(cf) = expressions.expression(cid), let present(Binding.Local(slot)) = cf.binding {
                        let ty_opt = if let present(t) = value_type(cf) { present(t) } else { fty }
                        if let present(ty) = ty_opt {
                            var seen = false
                            for s in slots.as_slice() { if s == slot { seen = true; break } }
                            if !seen {
                                let stored_ty = if read_mode && owns_value(checked, ty) { ty.as_read_place().or(ty) } else { ty }
                                slots.push(slot)
                                types.push(stored_ty)
                            }
                        }
                    } else {
                        collect_pattern_bindings(source, parsed, expressions, checked, cid, mut slots, mut types, read_mode, scope_node, fty)
                    }
                }
                return
            },
            present(Binding.TuplePattern) => {
                let prod_opt = if let present(DataType.Product(p)) = expected_ty { present(p) } else { none }
                for pos in pnode.children.begin..pnode.children.end {
                    let ci = (pos - pnode.children.begin) as usize
                    let cty: DataType? = if let present(p) = prod_opt, ci < checked[p.module_index].products[p.index].fields.len() {
                        match capture field_data_type(checked[p.module_index].products[p.index].fields[ci].field_type, pnode.span) {
                            success(dt) => present(dt),
                            failure(_) => none
                        }
                    } else { none }
                    collect_pattern_bindings(source, parsed, expressions, checked, parsed.children[pos as usize], mut slots, mut types, read_mode, scope_node, cty)
                }
                return
            },
            _ => {}
        }
    }
    if pnode.kind.is(NodeKind.Name), let present(sid) = scope_node, let present(ty) = expected_ty {
        let sp = read source.bytes.as_slice()[pnode.span.begin as usize..pnode.span.end as usize]
        if let present(slot) = find_slot_in_node(source, parsed, expressions, sid, sp) {
            var seen = false
            for s in slots.as_slice() { if s == slot { seen = true; break } }
            if !seen {
                let stored_ty = if read_mode && owns_value(checked, ty) { ty.as_read_place().or(ty) } else { ty }
                slots.push(slot)
                types.push(stored_ty)
            }
        }
        return
    }
    if pnode.kind.is(NodeKind.PatternVariant) {
        if let present(DataType.Optional(payload)) = expected_ty, pnode.children.end - pnode.children.begin >= 2u32 {
            collect_pattern_bindings(source, parsed, expressions, checked, child(parsed, pnode, 1usize), mut slots, mut types, read_mode, scope_node, present(payload.value_type()))
            return
        }
        if let present(DataType.Outcome(outcome)) = expected_ty, pnode.children.end - pnode.children.begin >= 2u32 {
            let tag = parsed.nodes[child(parsed, pnode, 0usize).index as usize].span
            let is_err = read source.bytes.as_slice()[tag.begin as usize..tag.end as usize] == b"failure"
            let inner_ty = if is_err { outcome.err.value_type() } else { outcome.ok.value_type() }
            collect_pattern_bindings(source, parsed, expressions, checked, child(parsed, pnode, 1usize), mut slots, mut types, read_mode, scope_node, present(inner_ty))
            return
        }
        if let present(DataType.ByteSlicePointer(_)) = expected_ty, pnode.children.end - pnode.children.begin >= 2u32 {
            collect_pattern_bindings(source, parsed, expressions, checked, child(parsed, pnode, 1usize), mut slots, mut types, read_mode, scope_node, present(DataType.BorrowedBytes))
            return
        }
        let enum_owner: EnumId? = match expected_ty {
            present(DataType.Enumeration(o)) | present(DataType.ReadEnumPlace(o)) => present(o),
            _ => none
        }
        if let present(owner) = enum_owner, let present((ord, first)) = resolve_pattern_variant(source, parsed, checked, owner, pnode) {
            let vtypes = read checked[owner.module_index].enumerations[owner.index].variants[ord].types
            for pos in first..pnode.children.end {
                let fidx = (pos - first) as usize
                let fty = if fidx < vtypes.len() { present(vtypes[fidx]) } else { none }
                collect_pattern_bindings(source, parsed, expressions, checked, parsed.children[pos as usize], mut slots, mut types, read_mode, scope_node, fty)
            }
            return
        }
        for pos in pnode.children.begin..pnode.children.end {
            collect_pattern_bindings(source, parsed, expressions, checked, parsed.children[pos as usize], mut slots, mut types, read_mode, scope_node, none)
        }
        return
    }
    if pnode.kind.is(NodeKind.PatternTuple) {
        let prod_opt = if let present(DataType.Product(p)) = expected_ty { present(p) } else { none }
        for pos in pnode.children.begin..pnode.children.end {
            let ci = (pos - pnode.children.begin) as usize
            let cty: DataType? = if let present(p) = prod_opt, ci < checked[p.module_index].products[p.index].fields.len() {
                match capture field_data_type(checked[p.module_index].products[p.index].fields[ci].field_type, pnode.span) {
                    success(dt) => present(dt),
                    failure(_) => none
                }
            } else { none }
            collect_pattern_bindings(source, parsed, expressions, checked, parsed.children[pos as usize], mut slots, mut types, read_mode, scope_node, cty)
        }
    }
}

fn lower_nested_pattern(mut builder: Builder, read source: SourceFile, read parsed: Parsed, read expressions: BodyFacts,
    read checked: List<CheckedModule>, pat_id: NodeId, value: Value, missed_blk: usize?, mark: usize,
    scope_node: NodeId? = none): Unit throws LoweringError {
    let pnode = parsed.nodes[pat_id.index as usize]
    let at = pnode.span
    if pnode.kind.is(NodeKind.PatternWildcard) {
        if value.root.is_present() { builder.drop_value(value, at) }
        return
    }
    if pnode.kind.is(NodeKind.PatternOr) {
        let sub_n = pattern_count(pnode)
        let read_mode = value.value_type.is_read_place()
        var or_slots = List<usize>()
        var or_types = List<DataType>()
        collect_pattern_bindings(source, parsed, expressions, checked, pat_id, mut or_slots, mut or_types, read_mode, scope_node, present(value.value_type))
        let inner_mark = builder.locals.len()
        var param_types = List<DataType>()
        var param_slots = List<usize>()
        var owned_roots = List<(usize, usize)>()
        for bi in 0usize..or_slots.len() {
            let ty = or_types[bi]
            if !read_mode && owns_value(checked, ty) {
                let r = builder.new_root(ty).root.or_panic()
                owned_roots.push((or_slots[bi], r))
            } else {
                let os = or_slots[bi]
                param_slots.push(os)
                param_types.push(ty)
            }
        }
        let cont = builder.continuation(none, at, false, take param_types)
        var cur_val = value
        for si in 0u32..sub_n {
            let sub_id = pattern_alternative(parsed, pat_id, pnode, si)
            let sub_last = si + 1u32 == sub_n
            let pushed_cur = !sub_last && cur_val.root.is_none()
            if pushed_cur { builder.values.push(Value(cur_val.slot, cur_val.value_type, none)) }
            let alt_miss = if sub_last { missed_blk } else { present(builder.continuation(none, at)) }
            let alt_cur_slot = cur_val.slot
            let alt_cur_ty = cur_val.value_type
            let alt_cur_root = cur_val.root
            try lower_nested_pattern(mut builder, source, parsed, expressions, checked, sub_id, Value(alt_cur_slot, alt_cur_ty, alt_cur_root), alt_miss, if sub_last { mark } else { inner_mark }, scope_node)
            if pushed_cur { let _ = builder.values.pop() }
            var lead_args = List<usize>()
            for pslot in param_slots.as_slice() {
                let pos = try builder.local_position(pslot, at)
                lead_args.push(builder.locals[pos].value.slot)
            }
            for (oslot, dest_r) in owned_roots.as_slice() {
                let pos = try builder.local_position(oslot, at)
                let src_v = builder.locals[pos].value
                let raw = try builder.take_value(src_v, at)
                builder.blocks[builder.current].instructions.push(Instruction(Operation.InitOwned(dest_r, raw.slot), at))
            }
            builder.leave_scope(inner_mark, at, false)
            let base_e = builder.edge(cont)
            for ex in base_e.arguments.as_slice() { lead_args.push(ex) }
            builder.close(Terminator.Jump(Edge(cont, take lead_args)))
            if !sub_last {
                builder.enter(alt_miss.or_panic())
                cur_val = if pushed_cur { try builder.pop_value(at) } else { Value(alt_cur_slot, alt_cur_ty, alt_cur_root) }
            }
        }
        let prefix = param_slots.len()
        if prefix == 0usize { builder.enter(cont) }
        else {
            builder.enter(cont, prefix)
            var bound_vals = with_capacity<Value>(prefix)
            for _ in 0usize..prefix { bound_vals.push(try builder.pop_value(at)) }
            bound_vals.reverse()
            for bi in 0usize..prefix {
                let bv = bound_vals[bi]
                let stored = if bv.root.is_none() && expressions.local_is_addressed(param_slots[bi]) && bv.value_type.stored_type().is_none() && bv.value_type.as_place().is_present() {
                    try builder.address(bv, at)
                    try builder.pop_value(at)
                } else { bv }
                try builder.bind(expressions, param_slots[bi], stored, at)
            }
        }
        for (oslot, dest_r) in owned_roots.as_slice() {
            try builder.bind(expressions, oslot, Value(0usize, builder.owned[dest_r].value_type, present(dest_r)), at)
        }
        return
    }
    if let present(pf) = expressions.expression(pat_id) {
        match pf.binding {
            present(Binding.Local(slot)) => {
                let stored = if value.root.is_none() && expressions.local_is_addressed(slot) && value.value_type.stored_type().is_none() && value.value_type.as_place().is_present() {
                    try builder.address(value, at)
                    try builder.pop_value(at)
                } else { value }
                try builder.bind(expressions, slot, stored, at)
                return
            },
            present(Binding.TuplePattern) => {
                try lower_tuple_pattern(mut builder, source, parsed, expressions, checked, pat_id, value, missed_blk, mark, scope_node)
                return
            },
            present(Binding.OptionalPattern(binding_index)) | present(Binding.TaggedPattern(false, binding_index)) => {
                if let DataType.ByteSlicePointer(access) = value.value_type {
                    let ptr_ty = mettle_types.ThinPointer(access, Pointee.Scalar(Scalar.U8))
                    builder.emit_value(Operation.Ext(ExtOp.make(25u8, DataType.Pointer(ptr_ty), value.slot)), DataType.Pointer(ptr_ty), at)
                    let raw_ptr = try builder.pop_value(at)
                    builder.emit_value(Operation.NullPointer(ptr_ty), DataType.Pointer(ptr_ty), at)
                    let null_ptr = try builder.pop_value(at)
                    builder.emit(Operation.PointerEqual(false, raw_ptr.slot, null_ptr.slot), Scalar.Bool, at)
                    let is_non_null = try builder.pop_value(at)
                    let yes_blk = builder.continuation(none, at, false, alloc.vec.from_array([DataType.BorrowedBytes]))
                    let no_e = nested_miss_edge(mut builder, missed_blk, mark, at)
                    builder.emit_value(Operation.RawToByteSlice(value.slot), DataType.BorrowedBytes, at)
                    let view_v = try builder.pop_value(at)
                    let base_e = builder.edge(yes_blk)
                    var full = alloc.vec.from_array([view_v.slot])
                    for ex in base_e.arguments.as_slice() { full.push(ex) }
                    builder.close(Terminator.Branch(is_non_null.slot, Edge(yes_blk, take full), take no_e))
                    builder.enter(yes_blk, 1usize)
                    let inner = try builder.pop_value(at)
                    if let present(slot) = binding_index { try builder.bind(expressions, slot, inner, at) }
                    else if pnode.children.end - pnode.children.begin >= 2u32 {
                        try lower_nested_pattern(mut builder, source, parsed, expressions, checked, child(parsed, pnode, 1usize), inner, missed_blk, mark, scope_node)
                    }
                    return
                }
                let DataType.Optional(payload) = value.value_type else { throw LoweringError.Inconsistent(at) }
                let pay_ty = payload.value_type()
                let no_e = nested_miss_edge(mut builder, missed_blk, mark, at)
                if let present(src_root) = value.root {
                    let dest = builder.new_root(pay_ty)
                    let present(dest_root) = dest.root else { throw LoweringError.Inconsistent(at) }
                    let yes_blk = builder.continuation(none, at)
                    let yes_e = builder.edge(yes_blk)
                    builder.close(Terminator.SwitchOwnedOptional(payload, src_root, dest_root, take yes_e, take no_e))
                    builder.enter(yes_blk)
                    if let present(slot) = binding_index { try builder.bind(expressions, slot, dest, at) }
                    else if pnode.children.end - pnode.children.begin >= 2u32 {
                        try lower_nested_pattern(mut builder, source, parsed, expressions, checked, child(parsed, pnode, 1usize), dest, missed_blk, mark, scope_node)
                    } else { builder.drop_value(dest, at) }
                } else {
                    let yes_blk = builder.continuation(present(pay_ty), at)
                    let yes_e = builder.edge(yes_blk)
                    builder.close(Terminator.SwitchOptional(payload, value.slot, take yes_e, take no_e))
                    builder.enter(yes_blk)
                    let inner = try builder.pop_value(at)
                    if let present(slot) = binding_index { try builder.bind(expressions, slot, inner, at) }
                    else if pnode.children.end - pnode.children.begin >= 2u32 {
                        try lower_nested_pattern(mut builder, source, parsed, expressions, checked, child(parsed, pnode, 1usize), inner, missed_blk, mark, scope_node)
                    }
                }
                return
            },
            present(Binding.TaggedPattern(true, _)) => {
                if let DataType.Optional(payload) = value.value_type {
                    let pay_ty = payload.value_type()
                    let no_blk = builder.continuation(none, at)
                    let no_e = builder.edge(no_blk)
                    if let present(src_root) = value.root {
                        let dest = builder.new_root(pay_ty)
                        let present(dest_root) = dest.root else { throw LoweringError.Inconsistent(at) }
                        let yes_drop = builder.continuation(none, at)
                        let yes_e = builder.edge(yes_drop)
                        builder.close(Terminator.SwitchOwnedOptional(payload, src_root, dest_root, take yes_e, take no_e))
                        builder.enter(yes_drop)
                        builder.drop_value(dest, at)
                        let miss_e = nested_miss_edge(mut builder, missed_blk, mark, at)
                        builder.close(Terminator.Jump(take miss_e))
                    } else {
                        let yes_drop = builder.continuation(present(pay_ty), at)
                        let yes_e = builder.edge(yes_drop)
                        builder.close(Terminator.SwitchOptional(payload, value.slot, take yes_e, take no_e))
                        builder.enter(yes_drop)
                        let _ = try builder.pop_value(at)
                        let miss_e = nested_miss_edge(mut builder, missed_blk, mark, at)
                        builder.close(Terminator.Jump(take miss_e))
                    }
                    builder.enter(no_blk)
                    return
                }
            },
            present(Binding.PayloadPattern(ordinal, first)) => {
                let present(owner) = pf.enumeration else { throw LoweringError.Inconsistent(at) }
                let end = pnode.children.end
                let vtypes = read checked[owner.module_index].enumerations[owner.index].variants[ordinal].types
                let no_e = nested_miss_edge(mut builder, missed_blk, mark, at)
                if let DataType.ReadEnumPlace(_) = value.value_type {
                    var field_types = with_capacity<DataType>((end - first) as usize)
                    for pos in first..end {
                        let fidx = (pos - first) as usize
                        let cid = parsed.children[pos as usize]
                        let fty = if fidx < vtypes.len() {
                            let ft = vtypes[fidx]
                            if owns_value(checked, ft) { ft.as_read_place().or(ft) } else { ft }
                        } else if let present(cf) = expressions.expression(cid), let present(t) = value_type(cf) {
                            if owns_value(checked, t) { t.as_read_place().or(t) } else { t }
                        } else { throw LoweringError.Inconsistent(at) }
                        field_types.push(fty)
                    }
                    let fcount = field_types.len()
                    let rd_blk = builder.continuation(none, at, false, take field_types)
                    let rd_yes = builder.edge(rd_blk)
                    builder.close(Terminator.BranchReadVariant(owner, ordinal, value.slot, take rd_yes, take no_e))
                    builder.enter(rd_blk, fcount)
                    var popped = with_capacity<Value>(fcount)
                    for _ in 0usize..fcount { popped.push(try builder.pop_value(at)) }
                    popped.reverse()
                    let base_idx = builder.locals.len()
                    for pi in 1usize..fcount { builder.locals.push(LocalValue(1000000000usize, popped[pi])) }
                    for pos in first..end {
                        let off = (pos - first) as usize
                        let cid = parsed.children[pos as usize]
                        let fv = if off == 0usize { popped[0usize] } else {
                            let v = builder.locals[base_idx + off - 1usize].value
                            builder.locals[base_idx + off - 1usize].value.root = none
                            v
                        }
                        try lower_nested_pattern(mut builder, source, parsed, expressions, checked, cid, fv, missed_blk, mark, scope_node)
                    }
                    if fcount > 1usize {
                        var write_i = base_idx
                        for read_i in base_idx..builder.locals.len() {
                            let entry = builder.locals[read_i]
                            if entry.id == 1000000000usize { continue }
                            builder.locals[write_i] = entry
                            if entry.id < builder.local_indices.len() { builder.local_indices[entry.id] = present(write_i) }
                            write_i += 1usize
                        }
                        builder.locals.truncate(write_i)
                    }
                    return
                }
                if let present(src_root) = value.root {
                    var any_borrowed = false
                    for pos in first..end {
                        let fidx = (pos - first) as usize
                        let cid = parsed.children[pos as usize]
                        if fidx < vtypes.len() && owns_value(checked, vtypes[fidx]),
                            let present(cf) = expressions.expression(cid),
                            let present(t) = value_type(cf), !owns_value(checked, t) {
                            any_borrowed = true
                            break
                        }
                    }
                    if any_borrowed {
                        builder.emit_value(Operation.BorrowOwned(src_root, false), DataType.ReadEnumPlace(owner), at)
                        let borrowed_enum = try builder.pop_value(at)
                        var field_types = with_capacity<DataType>((end - first) as usize)
                        for pos in first..end {
                            let fidx = (pos - first) as usize
                            let cid = parsed.children[pos as usize]
                            let fty = if fidx < vtypes.len() {
                                let ft = vtypes[fidx]
                                if owns_value(checked, ft) { ft.as_read_place().or(ft) } else { ft }
                            } else if let present(cf) = expressions.expression(cid), let present(t) = value_type(cf) {
                                if owns_value(checked, t) { t.as_read_place().or(t) } else { t }
                            } else { throw LoweringError.Inconsistent(at) }
                            field_types.push(fty)
                        }
                        let fcount = field_types.len()
                        let rd_blk = builder.continuation(none, at, false, take field_types)
                        let rd_yes = builder.edge(rd_blk)
                        builder.close(Terminator.BranchReadVariant(owner, ordinal, borrowed_enum.slot, take rd_yes, take no_e))
                        builder.enter(rd_blk, fcount)
                        var popped = with_capacity<Value>(fcount)
                        for _ in 0usize..fcount { popped.push(try builder.pop_value(at)) }
                        popped.reverse()
                        let base_idx = builder.locals.len()
                        for pi in 1usize..fcount { builder.locals.push(LocalValue(1000000000usize, popped[pi])) }
                        for pos in first..end {
                            let off = (pos - first) as usize
                            let cid = parsed.children[pos as usize]
                            let fv = if off == 0usize { popped[0usize] } else {
                                let v = builder.locals[base_idx + off - 1usize].value
                                builder.locals[base_idx + off - 1usize].value.root = none
                                v
                            }
                            try lower_nested_pattern(mut builder, source, parsed, expressions, checked, cid, fv, missed_blk, mark, scope_node)
                        }
                        if fcount > 1usize {
                            var write_i = base_idx
                            for read_i in base_idx..builder.locals.len() {
                                let entry = builder.locals[read_i]
                                if entry.id == 1000000000usize { continue }
                                builder.locals[write_i] = entry
                                if entry.id < builder.local_indices.len() { builder.local_indices[entry.id] = present(write_i) }
                                write_i += 1usize
                            }
                            builder.locals.truncate(write_i)
                        }
                        return
                    }
                    let inner_blk = builder.continuation(none, at)
                    let yes_e = builder.edge(inner_blk)
                    var owned_fields = List<usize?>()
                    for pos in first..end {
                        let fidx = (pos - first) as usize
                        let cid = parsed.children[pos as usize]
                        let fty = if fidx < vtypes.len() { vtypes[fidx] }
                            else if let present(cf) = expressions.expression(cid), let present(t) = value_type(cf) { t }
                            else { throw LoweringError.Inconsistent(at) }
                        if owns_value(checked, fty) { owned_fields.push(builder.new_root(fty).root) }
                        else { owned_fields.push(none); builder.blocks[inner_blk].parameters.push(fty) }
                    }
                    let saved_fields = owned_fields.as_slice().to_vec()
                    builder.close(Terminator.BranchOwnedVariant(owner, ordinal, src_root, take owned_fields, take yes_e, take no_e))
                    builder.enter(inner_blk)
                    var popped_non_owned = List<Value>()
                    for f in saved_fields.as_slice() {
                        if f.is_none() { popped_non_owned.push(try builder.pop_value(at)) }
                    }
                    popped_non_owned.reverse()
                    var all_vals = with_capacity<Value>((end - first) as usize)
                    var ni = 0usize
                    for off in 0usize..saved_fields.len() {
                        if let present(r) = saved_fields[off] { all_vals.push(Value(0usize, builder.owned[r].value_type, present(r))) }
                        else { let v = popped_non_owned[ni]; all_vals.push(v); ni += 1usize }
                    }
                    let base_idx = builder.locals.len()
                    for pi in 1usize..all_vals.len() { let av = all_vals[pi]; builder.locals.push(LocalValue(1000000000usize, av)) }
                    for pos in first..end {
                        let off = (pos - first) as usize
                        let cid = parsed.children[pos as usize]
                        let fv = if off == 0usize { all_vals[0usize] } else {
                            let v = builder.locals[base_idx + off - 1usize].value
                            builder.locals[base_idx + off - 1usize].value.root = none
                            v
                        }
                        try lower_nested_pattern(mut builder, source, parsed, expressions, checked, cid, fv, missed_blk, mark, scope_node)
                    }
                    if all_vals.len() > 1usize {
                        var write_i = base_idx
                        for read_i in base_idx..builder.locals.len() {
                            let entry = builder.locals[read_i]
                            if entry.id == 1000000000usize { continue }
                            builder.locals[write_i] = entry
                            if entry.id < builder.local_indices.len() { builder.local_indices[entry.id] = present(write_i) }
                            write_i += 1usize
                        }
                        builder.locals.truncate(write_i)
                    }
                } else {
                    let inner_blk = builder.continuation(none, at)
                    let yes_e = builder.edge(inner_blk)
                    for pos in first..end {
                        let fidx = (pos - first) as usize
                        let cid = parsed.children[pos as usize]
                        let fty = if let present(cf) = expressions.expression(cid), let present(t) = value_type(cf) { t }
                            else if fidx < vtypes.len() { vtypes[fidx] }
                            else { throw LoweringError.Inconsistent(at) }
                        builder.blocks[inner_blk].parameters.push(fty)
                    }
                    builder.close(Terminator.BranchVariant(owner, ordinal, value.slot, take yes_e, take no_e))
                    builder.enter(inner_blk)
                    let fcount = (end - first) as usize
                    var popped = with_capacity<Value>(fcount)
                    for _ in first..end { popped.push(try builder.pop_value(at)) }
                    popped.reverse()
                    let base_idx = builder.locals.len()
                    for pi in 1usize..fcount { builder.locals.push(LocalValue(1000000000usize, popped[pi])) }
                    for pos in first..end {
                        let off = (pos - first) as usize
                        let cid = parsed.children[pos as usize]
                        let fv = if off == 0usize { popped[0usize] } else {
                            let v = builder.locals[base_idx + off - 1usize].value
                            builder.locals[base_idx + off - 1usize].value.root = none
                            v
                        }
                        try lower_nested_pattern(mut builder, source, parsed, expressions, checked, cid, fv, missed_blk, mark, scope_node)
                    }
                    if fcount > 1usize {
                        var write_i = base_idx
                        for read_i in base_idx..builder.locals.len() {
                            let entry = builder.locals[read_i]
                            if entry.id == 1000000000usize { continue }
                            builder.locals[write_i] = entry
                            if entry.id < builder.local_indices.len() { builder.local_indices[entry.id] = present(write_i) }
                            write_i += 1usize
                        }
                        builder.locals.truncate(write_i)
                    }
                }
                return
            },
            present(Binding.PatternVariant(bits)) => {
                let present(owner) = pf.enumeration else { throw LoweringError.Inconsistent(at) }
                builder.emit(Operation.EnumTest(owner, bits, value.slot), Scalar.Bool, at)
                let cond = try builder.pop_value(at)
                let yes_blk = builder.continuation(none, at)
                let yes_e = builder.edge(yes_blk)
                let no_e = nested_miss_edge(mut builder, missed_blk, mark, at)
                builder.close(Terminator.Branch(cond.slot, take yes_e, take no_e))
                builder.enter(yes_blk)
                return
            },
            _ => {}
        }
    }
    if pnode.kind.is(NodeKind.Name), let present(sid) = scope_node {
        let sp = read source.bytes.as_slice()[at.begin as usize..at.end as usize]
        if let present(slot) = find_local_slot_in_subtree(source, parsed, expressions, builder, sid, sp, at.end) {
            let stored = if value.root.is_none() && expressions.local_is_addressed(slot) && value.value_type.stored_type().is_none() && value.value_type.as_place().is_present() {
                try builder.address(value, at)
                try builder.pop_value(at)
            } else { value }
            try builder.bind(expressions, slot, stored, at)
            return
        }
    }
    if pnode.kind.is(NodeKind.Boolean), let DataType.Scalar(Scalar.Bool) = value.value_type {
        let bval = source.bytes[at.begin as usize] == b't'
        builder.emit(Operation.Boolean(bval), Scalar.Bool, at)
        let lit = try builder.pop_value(at)
        builder.emit(Operation.Compare(Comparison.Equal, Scalar.Bool, value.slot, lit.slot), Scalar.Bool, at)
        let cond = try builder.pop_value(at)
        let yes_blk = builder.continuation(none, at)
        let yes_e = builder.edge(yes_blk)
        let no_e = nested_miss_edge(mut builder, missed_blk, mark, at)
        builder.close(Terminator.Branch(cond.slot, take yes_e, take no_e))
        builder.enter(yes_blk)
        return
    }
    if (pnode.kind.is(NodeKind.Integer) || pnode.kind.is(NodeKind.Character) || pnode.kind.is(NodeKind.Byte) || pnode.kind.is(NodeKind.PatternLiteral)),
        let DataType.Scalar(sc) = value.value_type {
        let lit_id = if pnode.kind.is(NodeKind.PatternLiteral) && pnode.children.end > pnode.children.begin { child(parsed, pnode, 0usize) } else { pat_id }
        if let present(lf) = expressions.expression(lit_id), let present(bits) = lf.integer {
            builder.emit(Operation.Integer(sc, bits), sc, at)
            let lit = try builder.pop_value(at)
            builder.emit(Operation.Compare(Comparison.Equal, sc, value.slot, lit.slot), Scalar.Bool, at)
            let cond = try builder.pop_value(at)
            let yes_blk = builder.continuation(none, at)
            let yes_e = builder.edge(yes_blk)
            let no_e = nested_miss_edge(mut builder, missed_blk, mark, at)
            builder.close(Terminator.Branch(cond.slot, take yes_e, take no_e))
            builder.enter(yes_blk)
            return
        }
    }
    if pnode.kind.is(NodeKind.PatternVariant) || pnode.kind.is(NodeKind.None) {
        if let DataType.ByteSlicePointer(access) = value.value_type {
            let is_none_pat = pnode.kind.is(NodeKind.None) || (pnode.children.end - pnode.children.begin == 1u32)
            let ptr_ty = mettle_types.ThinPointer(access, Pointee.Scalar(Scalar.U8))
            builder.emit_value(Operation.Ext(ExtOp.make(25u8, DataType.Pointer(ptr_ty), value.slot)), DataType.Pointer(ptr_ty), at)
            let raw_ptr = try builder.pop_value(at)
            builder.emit_value(Operation.NullPointer(ptr_ty), DataType.Pointer(ptr_ty), at)
            let null_ptr = try builder.pop_value(at)
            builder.emit(Operation.PointerEqual(is_none_pat, raw_ptr.slot, null_ptr.slot), Scalar.Bool, at)
            let cond = try builder.pop_value(at)
            let no_e = nested_miss_edge(mut builder, missed_blk, mark, at)
            if is_none_pat {
                let yes_blk = builder.continuation(none, at)
                let yes_e = builder.edge(yes_blk)
                builder.close(Terminator.Branch(cond.slot, take yes_e, take no_e))
                builder.enter(yes_blk)
                return
            }
            let yes_blk = builder.continuation(none, at, false, alloc.vec.from_array([DataType.BorrowedBytes]))
            builder.emit_value(Operation.RawToByteSlice(value.slot), DataType.BorrowedBytes, at)
            let view_v = try builder.pop_value(at)
            let base_e = builder.edge(yes_blk)
            var full = alloc.vec.from_array([view_v.slot])
            for ex in base_e.arguments.as_slice() { full.push(ex) }
            builder.close(Terminator.Branch(cond.slot, Edge(yes_blk, take full), take no_e))
            builder.enter(yes_blk, 1usize)
            let inner = try builder.pop_value(at)
            if pnode.children.end - pnode.children.begin >= 2u32 {
                try lower_nested_pattern(mut builder, source, parsed, expressions, checked, child(parsed, pnode, 1usize), inner, missed_blk, mark, scope_node)
            }
            return
        }
        if let DataType.Optional(payload) = value.value_type {
            let pay_ty = payload.value_type()
            let is_none_pat = pnode.kind.is(NodeKind.None) || (pnode.children.end - pnode.children.begin == 1u32)
            if is_none_pat {
                let no_blk = builder.continuation(none, at)
                let no_e = builder.edge(no_blk)
                if let present(src_root) = value.root {
                    let dest = builder.new_root(pay_ty)
                    let present(dest_root) = dest.root else { throw LoweringError.Inconsistent(at) }
                    let yes_drop = builder.continuation(none, at)
                    let yes_e = builder.edge(yes_drop)
                    builder.close(Terminator.SwitchOwnedOptional(payload, src_root, dest_root, take yes_e, take no_e))
                    builder.enter(yes_drop)
                    builder.drop_value(dest, at)
                    let miss_e = nested_miss_edge(mut builder, missed_blk, mark, at)
                    builder.close(Terminator.Jump(take miss_e))
                } else {
                    let yes_drop = builder.continuation(present(pay_ty), at)
                    let yes_e = builder.edge(yes_drop)
                    builder.close(Terminator.SwitchOptional(payload, value.slot, take yes_e, take no_e))
                    builder.enter(yes_drop)
                    let _ = try builder.pop_value(at)
                    let miss_e = nested_miss_edge(mut builder, missed_blk, mark, at)
                    builder.close(Terminator.Jump(take miss_e))
                }
                builder.enter(no_blk)
                return
            }
            if pnode.children.end - pnode.children.begin >= 2u32 {
                let no_e = nested_miss_edge(mut builder, missed_blk, mark, at)
                if let present(src_root) = value.root {
                    let dest = builder.new_root(pay_ty)
                    let present(dest_root) = dest.root else { throw LoweringError.Inconsistent(at) }
                    let yes_blk = builder.continuation(none, at)
                    let yes_e = builder.edge(yes_blk)
                    builder.close(Terminator.SwitchOwnedOptional(payload, src_root, dest_root, take yes_e, take no_e))
                    builder.enter(yes_blk)
                    try lower_nested_pattern(mut builder, source, parsed, expressions, checked, child(parsed, pnode, 1usize), dest, missed_blk, mark, scope_node)
                } else {
                    let yes_blk = builder.continuation(present(pay_ty), at)
                    let yes_e = builder.edge(yes_blk)
                    builder.close(Terminator.SwitchOptional(payload, value.slot, take yes_e, take no_e))
                    builder.enter(yes_blk)
                    let inner = try builder.pop_value(at)
                    try lower_nested_pattern(mut builder, source, parsed, expressions, checked, child(parsed, pnode, 1usize), inner, missed_blk, mark, scope_node)
                }
                return
            }
        }
        if let DataType.Outcome(outcome) = value.value_type, pnode.children.end - pnode.children.begin >= 2u32 {
            let tag = parsed.nodes[child(parsed, pnode, 0usize).index as usize].span
            let is_err = read source.bytes.as_slice()[tag.begin as usize..tag.end as usize] == b"failure"
            let ok_ty = outcome.ok.value_type()
            let err_ty = outcome.err.value_type()
            let want_ty = if is_err { err_ty } else { ok_ty }
            let drop_ty = if is_err { ok_ty } else { err_ty }
            if let present(src_root) = value.root {
                let ok_root = if owns_value(checked, ok_ty) { builder.new_root(ok_ty).root } else { none }
                let err_root = if owns_value(checked, err_ty) { builder.new_root(err_ty).root } else { none }
                let want_root = if is_err { err_root } else { ok_root }
                let drop_root = if is_err { ok_root } else { err_root }
                let yes_blk = builder.continuation(if want_root.is_present() { none } else { present(want_ty) }, at)
                let drop_blk = builder.continuation(if drop_root.is_present() { none } else { present(drop_ty) }, at)
                let yes_e = builder.edge(yes_blk)
                let drop_e = builder.edge(drop_blk)
                if is_err {
                    builder.close(Terminator.SwitchOwnedOutcome(outcome, src_root, ok_root, err_root, take drop_e, take yes_e))
                } else {
                    builder.close(Terminator.SwitchOwnedOutcome(outcome, src_root, ok_root, err_root, take yes_e, take drop_e))
                }
                builder.enter(drop_blk)
                if let present(dr) = drop_root { builder.drop_value(Value(0usize, drop_ty, present(dr)), at) }
                else { let _ = try builder.pop_value(at) }
                let miss_e = nested_miss_edge(mut builder, missed_blk, mark, at)
                builder.close(Terminator.Jump(take miss_e))
                builder.enter(yes_blk)
                let inner = if let present(wr) = want_root { Value(0usize, want_ty, present(wr)) } else { try builder.pop_value(at) }
                try lower_nested_pattern(mut builder, source, parsed, expressions, checked, child(parsed, pnode, 1usize), inner, missed_blk, mark, scope_node)
            } else {
                let yes_blk = builder.continuation(present(want_ty), at)
                let drop_blk = builder.continuation(present(drop_ty), at)
                let yes_e = builder.edge(yes_blk)
                let drop_e = builder.edge(drop_blk)
                if is_err {
                    builder.close(Terminator.SwitchOutcome(outcome, value.slot, take drop_e, take yes_e))
                } else {
                    builder.close(Terminator.SwitchOutcome(outcome, value.slot, take yes_e, take drop_e))
                }
                builder.enter(drop_blk)
                let _ = try builder.pop_value(at)
                let miss_e = nested_miss_edge(mut builder, missed_blk, mark, at)
                builder.close(Terminator.Jump(take miss_e))
                builder.enter(yes_blk)
                let inner = try builder.pop_value(at)
                try lower_nested_pattern(mut builder, source, parsed, expressions, checked, child(parsed, pnode, 1usize), inner, missed_blk, mark, scope_node)
            }
            return
        }
        let enum_owner: EnumId? = match value.value_type {
            DataType.Enumeration(o) | DataType.ReadEnumPlace(o) => present(o),
            _ => none
        }
        if let present(owner) = enum_owner, let present((ordinal, first)) = resolve_pattern_variant(source, parsed, checked, owner, pnode) {
            let end = pnode.children.end
            let vtypes = read checked[owner.module_index].enumerations[owner.index].variants[ordinal].types
            let no_e = nested_miss_edge(mut builder, missed_blk, mark, at)
            if vtypes.is_empty() {
                let bits = checked[owner.module_index].enumerations[owner.index].variants[ordinal].discriminant_bits
                builder.emit(Operation.EnumTest(owner, bits, value.slot), Scalar.Bool, at)
                let cond = try builder.pop_value(at)
                let yes_blk = builder.continuation(none, at)
                let yes_e = builder.edge(yes_blk)
                builder.close(Terminator.Branch(cond.slot, take yes_e, take no_e))
                builder.enter(yes_blk)
                return
            }
            if let DataType.ReadEnumPlace(_) = value.value_type {
                var field_types = with_capacity<DataType>(vtypes.len())
                for fidx in 0usize..vtypes.len() {
                    let ft = vtypes[fidx]
                    field_types.push(if owns_value(checked, ft) { ft.as_read_place().or(ft) } else { ft })
                }
                let fcount = field_types.len()
                let rd_blk = builder.continuation(none, at, false, take field_types)
                let rd_yes = builder.edge(rd_blk)
                builder.close(Terminator.BranchReadVariant(owner, ordinal, value.slot, take rd_yes, take no_e))
                builder.enter(rd_blk, fcount)
                var popped = with_capacity<Value>(fcount)
                for _ in 0usize..fcount { popped.push(try builder.pop_value(at)) }
                popped.reverse()
                for pos in first..end {
                    let cid = parsed.children[pos as usize]
                    try lower_nested_pattern(mut builder, source, parsed, expressions, checked, cid, popped[(pos - first) as usize], missed_blk, mark, scope_node)
                }
                return
            }
            let inner_blk = builder.continuation(none, at)
            let yes_e = builder.edge(inner_blk)
            if let present(src_root) = value.root {
                var owned_fields = List<usize?>()
                for fidx in 0usize..vtypes.len() {
                    let fty = vtypes[fidx]
                    if owns_value(checked, fty) { owned_fields.push(builder.new_root(fty).root) }
                    else { owned_fields.push(none); builder.blocks[inner_blk].parameters.push(fty) }
                }
                let saved_fields = owned_fields.as_slice().to_vec()
                builder.close(Terminator.BranchOwnedVariant(owner, ordinal, src_root, take owned_fields, take yes_e, take no_e))
                builder.enter(inner_blk)
                var popped_non_owned = List<Value>()
                for f in saved_fields.as_slice() {
                    if f.is_none() { popped_non_owned.push(try builder.pop_value(at)) }
                }
                popped_non_owned.reverse()
                var ni = 0usize
                for pos in first..end {
                    let off = (pos - first) as usize
                    let cid = parsed.children[pos as usize]
                    let fv = if let present(r) = saved_fields[off] { Value(0usize, builder.owned[r].value_type, present(r)) }
                        else { let v = popped_non_owned[ni]; ni += 1usize; v }
                    try lower_nested_pattern(mut builder, source, parsed, expressions, checked, cid, fv, missed_blk, mark, scope_node)
                }
            } else {
                for fidx in 0usize..vtypes.len() {
                    let vt = vtypes[fidx]
                    builder.blocks[inner_blk].parameters.push(vt)
                }
                builder.close(Terminator.BranchVariant(owner, ordinal, value.slot, take yes_e, take no_e))
                builder.enter(inner_blk)
                var popped = with_capacity<Value>(vtypes.len())
                for _ in 0usize..vtypes.len() { popped.push(try builder.pop_value(at)) }
                popped.reverse()
                for pos in first..end {
                    let cid = parsed.children[pos as usize]
                    try lower_nested_pattern(mut builder, source, parsed, expressions, checked, cid, popped[(pos - first) as usize], missed_blk, mark, scope_node)
                }
            }
            return
        }
    }
    if pnode.kind.is(NodeKind.PatternVariant), let DataType.Product(prod_id) = value.value_type {
        let field_count = checked[prod_id.module_index].products[prod_id.index].fields.len()
        let total = (pnode.children.end - pnode.children.begin) as usize
        if total > field_count {
            let first = pnode.children.end - field_count as u32
            if let present(src_root) = value.root {
                let parts = try split_owned_product(mut builder, checked, prod_id, src_root, at)
                for fi in 0usize..field_count {
                    let cid = parsed.children[(first + fi as u32) as usize]
                    try lower_nested_pattern(mut builder, source, parsed, expressions, checked, cid, parts[fi], missed_blk, mark, scope_node)
                }
            } else {
                for fi in 0usize..field_count {
                    let cid = parsed.children[(first + fi as u32) as usize]
                    let ft = try field_data_type(checked[prod_id.module_index].products[prod_id.index].fields[fi].field_type, at)
                    builder.emit_value(Operation.Project(prod_id, fi, value.slot), ft, at)
                    let fv = try builder.pop_value(at)
                    try lower_nested_pattern(mut builder, source, parsed, expressions, checked, cid, fv, missed_blk, mark, scope_node)
                }
            }
            return
        }
    }
    if value.root.is_present() { builder.drop_value(value, at) }
}

fn lower_tuple_pattern(mut builder: Builder, read source: SourceFile, read parsed: Parsed, read expressions: BodyFacts, read checked: List<CheckedModule>,
    id: NodeId, input: Value, missed_blk: usize? = none, mark: usize = 0usize, scope_node: NodeId? = none): Unit throws LoweringError {
    let item = parsed.nodes[id.index as usize]
    let (product, is_place) = match input.value_type {
        DataType.Product(p) => (p, false),
        DataType.ReadProductPlace(p) | DataType.ProductPlace(p) => (p, true),
        _ => throw LoweringError.Inconsistent(item.span)
    }
    if let present(pattern) = expressions.expression(id) {
        let present(Binding.TuplePattern) = pattern.binding else { throw LoweringError.Inconsistent(item.span) }
        if let present(ty) = value_type(pattern) {
            let in_ty = input.value_type
            let actual_ty = if let present(st) = in_ty.stored_type() { st } else { in_ty }
            if !ty.is(actual_ty) && !ty.is(in_ty) { throw LoweringError.Inconsistent(item.span) }
        }
    }
    if let present(source_root) = input.root {
        let parts = try split_owned_product(mut builder, checked, product, source_root, item.span)
        for position in item.children.begin..item.children.end {
            let index = (position - item.children.begin) as usize
            let element = parsed.children[position as usize]
            let condition = parsed.nodes[element.index as usize]
            let value = parts[index]
            if condition.kind.is(NodeKind.PatternWildcard) {
                builder.drop_value(value, condition.span)
                continue
            }
            if let present(field) = expressions.expression(element) {
                match field.binding {
                    present(Binding.Local(slot)) => {
                        let stored = if expressions.local_is_addressed(slot) && value.root.is_none() && value.value_type.stored_type().is_none() && value.value_type.as_place().is_present() {
                            try builder.address(value, condition.span)
                            try builder.pop_value(condition.span)
                        } else { value }
                        try builder.bind_maybe_split(expressions, checked, slot, stored, condition.span)
                        continue
                    },
                    present(Binding.TuplePattern) => {
                        try lower_tuple_pattern(mut builder, source, parsed, expressions, checked, element, value, missed_blk, mark, scope_node)
                        continue
                    },
                    _ => {}
                }
            }
            try lower_nested_pattern(mut builder, source, parsed, expressions, checked, element, value, missed_blk, mark, scope_node)
        }
        return
    }
    var proj_positions = List<u32>()
    var proj_vals = List<Value>()
    for position in item.children.begin..item.children.end {
        let index = (position - item.children.begin) as usize
        let element = parsed.children[position as usize]
        let condition = parsed.nodes[element.index as usize]
        if condition.kind.is(NodeKind.PatternWildcard) { continue }
        let elem_ty = if let present(field) = expressions.expression(element), let present(t) = value_type(field) { t }
            else { try field_data_type(checked[product.module_index].products[product.index].fields[index].field_type, condition.span) }
        let base_elem = if let present(st) = elem_ty.stored_type() { st } else { elem_ty }
        if is_place {
            if owns_value(checked, base_elem), let present(rp) = base_elem.as_read_place() {
                builder.emit_value(Operation.ProjectStorage(product, index, input.slot), rp, condition.span)
            } else {
                builder.emit_value(Operation.LoadField(product, index, input.slot), base_elem, condition.span)
            }
        } else {
            builder.emit_value(Operation.Project(product, index, input.slot), elem_ty, condition.span)
        }
        let val = try builder.pop_value(condition.span)
        proj_positions.push(position)
        proj_vals.push(val)
    }
    let base_idx = builder.locals.len()
    for pi in 1usize..proj_vals.len() {
        let pv = proj_vals[pi]
        builder.locals.push(LocalValue(1000000000usize, pv))
    }
    for pi in 0usize..proj_positions.len() {
        let position = proj_positions[pi]
        let element = parsed.children[position as usize]
        let condition = parsed.nodes[element.index as usize]
        let value = if pi == 0usize { proj_vals[0usize] } else { builder.locals[base_idx + pi - 1usize].value }
        if let present(field) = expressions.expression(element) {
            match field.binding {
                present(Binding.Local(slot)) => {
                    let stored = if expressions.local_is_addressed(slot) && value.value_type.stored_type().is_none() && value.value_type.as_place().is_present() {
                        try builder.address(value, condition.span)
                        try builder.pop_value(condition.span)
                    } else { value }
                    try builder.bind_maybe_split(expressions, checked, slot, stored, condition.span)
                    continue
                },
                present(Binding.TuplePattern) => {
                    try lower_tuple_pattern(mut builder, source, parsed, expressions, checked, element, value, missed_blk, mark, scope_node)
                    continue
                },
                _ => {}
            }
        }
        try lower_nested_pattern(mut builder, source, parsed, expressions, checked, element, value, missed_blk, mark, scope_node)
    }
    if proj_vals.len() > 1usize {
        var new_locals = List<LocalValue>()
        for li in 0usize..builder.locals.len() {
            if li >= base_idx && li < base_idx + proj_vals.len() - 1usize { continue }
            let lv = builder.locals[li]
            new_locals.push(lv)
        }
        builder.locals = take new_locals
        for si in 0usize..builder.local_indices.len() { builder.local_indices[si] = none }
        for li in 0usize..builder.locals.len() {
            let lid = builder.locals[li].id
            if lid < builder.local_indices.len() { builder.local_indices[lid] = present(li) }
        }
    }
}

fn lower_tagged_match(mut builder: Builder, read source: SourceFile, read parsed: Parsed, read expressions: BodyFacts, item: SyntaxNode,
    input: Value, joined: usize?, read checked: List<CheckedModule>): Unit throws LoweringError {
    let (positive, negative) = match input.value_type {
        DataType.Outcome(outcome) => (outcome.ok.value_type(), present(outcome.err.value_type())),
        DataType.Optional(payload) => (payload.value_type(), none),
        DataType.RawOptionalCell(payload) => (DataType.ReadProductPlace(payload), none),
        DataType.ByteSlicePointer(_) => (DataType.BorrowedBytes, none),
        _ => throw LoweringError.Inconsistent(item.span)
    }
    let arm_total = (item.children.end - item.children.begin - 1u32) as usize
    var simple_two = arm_total == 2usize
    if simple_two {
        for pos in (item.children.begin + 1u32)..item.children.end {
            let a = parsed.nodes[parsed.children[pos as usize].index as usize]
            let pid = child(parsed, a, 0usize)
            if a.children.end - a.children.begin != 2u32 || parsed.nodes[pid.index as usize].kind.is(NodeKind.PatternOr) ||
                expressions.expression(pid).is_none() {
                simple_two = false
                break
            }
            if let present(pf) = expressions.expression(pid) {
                if let present(Binding.TaggedPattern(_, _)) = pf.binding {} else { simple_two = false; break }
            }
        }
    }
    if !simple_two {
        let mark = builder.locals.len()
        let borrowed = match input.value_type {
            DataType.RawOptionalCell(_) | DataType.ByteSlicePointer(_) => true,
            _ => false
        }
        let pos_root = if input.root.is_present() && owns_value(checked, positive) { builder.new_root(positive).root } else { none }
        let neg_root = if input.root.is_present(), let present(nt) = negative, owns_value(checked, nt) { builder.new_root(nt).root } else { none }
        let pos_blk = if borrowed { builder.continuation(none, item.span, false, alloc.vec.from_array([positive])) }
            else { builder.continuation(if pos_root.is_present() { none } else { present(positive) }, item.span) }
        let neg_blk = builder.continuation(if neg_root.is_present() { none } else { negative }, item.span)
        let neg_edge = builder.edge(neg_blk)
        match input.value_type {
            DataType.Outcome(outcome) => {
                let pos_edge = builder.edge(pos_blk)
                if let present(root) = input.root {
                    builder.close(Terminator.SwitchOwnedOutcome(outcome, root, pos_root, neg_root, take pos_edge, take neg_edge))
                } else { builder.close(Terminator.SwitchOutcome(outcome, input.slot, take pos_edge, take neg_edge)) }
            },
            DataType.Optional(payload) => {
                let pos_edge = builder.edge(pos_blk)
                if let present(root) = input.root {
                    let present(dest) = pos_root else { throw LoweringError.Inconsistent(item.span) }
                    builder.close(Terminator.SwitchOwnedOptional(payload, root, dest, take pos_edge, take neg_edge))
                } else { builder.close(Terminator.SwitchOptional(payload, input.slot, take pos_edge, take neg_edge)) }
            },
            DataType.RawOptionalCell(payload) => {
                let pos_edge = builder.edge(pos_blk)
                builder.close(Terminator.BranchOptionalCell(payload, input.slot, take pos_edge, take neg_edge))
            },
            DataType.ByteSlicePointer(access) => {
                let ptr_ty = mettle_types.ThinPointer(access, Pointee.Scalar(Scalar.U8))
                builder.emit_value(Operation.Ext(ExtOp.make(25u8, DataType.Pointer(ptr_ty), input.slot)), DataType.Pointer(ptr_ty), item.span)
                let raw_ptr = try builder.pop_value(item.span)
                builder.emit_value(Operation.NullPointer(ptr_ty), DataType.Pointer(ptr_ty), item.span)
                let null_ptr = try builder.pop_value(item.span)
                builder.emit(Operation.PointerEqual(false, raw_ptr.slot, null_ptr.slot), Scalar.Bool, item.span)
                let is_non_null = try builder.pop_value(item.span)
                builder.emit_value(Operation.RawToByteSlice(input.slot), DataType.BorrowedBytes, item.span)
                let view_v = try builder.pop_value(item.span)
                let base_e = builder.edge(pos_blk)
                var full = alloc.vec.from_array([view_v.slot])
                for ex in base_e.arguments.as_slice() { full.push(ex) }
                builder.close(Terminator.Branch(is_non_null.slot, Edge(pos_blk, take full), take neg_edge))
            },
            _ => throw LoweringError.Inconsistent(item.span)
        }
        var deferred = List<(NodeId, usize, List<usize>, List<(usize, usize)>)>()
        if let present(block) = joined { builder.work.push(Work.Enter(block)) }
        if borrowed { builder.enter(pos_blk, 1usize) } else { builder.enter(pos_blk) }
        var pos_val = if let present(pr) = pos_root { Value(0usize, positive, present(pr)) } else { try builder.pop_value(item.span) }
        var pos_done = false
        var pos_consumed_to_none = false
        for position in (item.children.begin + 1u32)..item.children.end {
            if pos_done { break }
            let arm_id = parsed.children[position as usize]
            let arm = parsed.nodes[arm_id.index as usize]
            let arm_count = arm.children.end - arm.children.begin
            let pattern_id = child(parsed, arm, 0usize)
            let branch_id = child(parsed, arm, (arm_count - 1u32) as usize)
            let pnode = parsed.nodes[pattern_id.index as usize]
            if pnode.kind.is(NodeKind.PatternWildcard) || pnode.kind.is(NodeKind.Name) {
                var w_slots = List<usize>()
                var w_types = List<DataType>()
                var w_vals = List<usize>()
                var w_owned = List<(usize, usize)>()
                if let present(pf) = expressions.expression(pattern_id), let present(Binding.Local(slot)) = pf.binding {
                    let bound_whole = if let DataType.Optional(payload) = input.value_type {
                        if let present(r) = pos_val.root {
                            builder.emit_value(Operation.MoveOwned(r), pos_val.value_type, arm.span)
                            let mv = try builder.pop_value(arm.span)
                            builder.emit_value(Operation.ConstructOptional(payload, present(mv.slot)), input.value_type, arm.span)
                            try builder.protect(input.value_type, arm.span)
                            try builder.pop_value(arm.span)
                        } else {
                            builder.emit_value(Operation.ConstructOptional(payload, present(pos_val.slot)), input.value_type, arm.span)
                            try builder.pop_value(arm.span)
                        }
                    } else if let DataType.Outcome(outcome) = input.value_type {
                        if let present(r) = pos_val.root {
                            builder.emit_value(Operation.MoveOwned(r), pos_val.value_type, arm.span)
                            let mv = try builder.pop_value(arm.span)
                            builder.emit_value(Operation.ConstructOutcome(outcome, false, mv.slot), input.value_type, arm.span)
                            try builder.protect(input.value_type, arm.span)
                            try builder.pop_value(arm.span)
                        } else {
                            builder.emit_value(Operation.ConstructOutcome(outcome, false, pos_val.slot), input.value_type, arm.span)
                            try builder.pop_value(arm.span)
                        }
                    } else { pos_val }
                    if let present(r) = bound_whole.root { w_owned.push((slot, r)) }
                    else { let pt = bound_whole.value_type; let ps = bound_whole.slot; w_slots.push(slot); w_types.push(pt); w_vals.push(ps) }
                } else if pos_val.root.is_present() && !pos_consumed_to_none { builder.drop_value(Value(pos_val.slot, pos_val.value_type, pos_val.root), arm.span) }
                let blk = builder.continuation(none, arm.span, false, take w_types)
                let base_je = builder.edge(blk)
                var full_args = take w_vals
                for ex in base_je.arguments.as_slice() { full_args.push(ex) }
                builder.close(Terminator.Jump(Edge(blk, take full_args)))
                deferred.push((branch_id, blk, take w_slots, take w_owned))
                pos_done = true
                break
            }
            let alt_count = pattern_count(pnode)
            var matched_pos = false
            var pos_or_slots = List<usize>()
            var pos_or_types = List<DataType>()
            var pos_or_blk: usize? = none
            if alt_count > 1u32 {
                collect_pattern_bindings(source, parsed, expressions, checked, pattern_id, mut pos_or_slots, mut pos_or_types, borrowed, present(arm_id), present(input.value_type))
                var any_owned = false
                if !borrowed {
                    for ot in pos_or_types.as_slice() {
                        if owns_value(checked, ot) { any_owned = true; break }
                    }
                }
                if !pos_or_slots.is_empty() && !any_owned {
                    pos_or_blk = present(builder.continuation(none, arm.span, false, take pos_or_types))
                }
            }
            for ai in 0u32..alt_count {
                let sub_pat_id = pattern_alternative(parsed, pattern_id, pnode, ai)
                let sub_pat_node = parsed.nodes[sub_pat_id.index as usize]
                let is_pos_alt = if let present(pf) = expressions.expression(sub_pat_id),
                    let present(Binding.TaggedPattern(alt, _)) = pf.binding { !alt }
                    else if let present(pf) = expressions.expression(sub_pat_id),
                        let present(Binding.OptionalPattern(_)) = pf.binding { true }
                    else if sub_pat_node.kind.is(NodeKind.PatternVariant) && sub_pat_node.children.end - sub_pat_node.children.begin >= 2u32 {
                        let tag_sp = parsed.nodes[child(parsed, sub_pat_node, 0usize).index as usize].span
                        let tag_bytes = read source.bytes.as_slice()[tag_sp.begin as usize..tag_sp.end as usize]
                        tag_bytes != b"failure" && tag_bytes != b"none"
                    } else { false }
                if !is_pos_alt { continue }
                matched_pos = true
                let inner_id = child(parsed, sub_pat_node, 1usize)
                let inner_node = parsed.nodes[inner_id.index as usize]
                let is_none_inner = inner_node.kind.is(NodeKind.None) ||
                    (if let present(inf) = expressions.expression(inner_id), let present(Binding.TaggedPattern(true, _)) = inf.binding { true } else { false })
                let unconditional = inner_node.kind.is(NodeKind.PatternWildcard) ||
                    (is_none_inner && pos_consumed_to_none) ||
                    (if let present(pf) = expressions.expression(sub_pat_id), let present(Binding.TaggedPattern(_, present(_)) | Binding.OptionalPattern(present(_))) = pf.binding { true } else { false }) ||
                    (if let present(inf) = expressions.expression(inner_id), let present(Binding.Local(_)) = inf.binding { true } else { false }) ||
                    inner_node.kind.is(NodeKind.Name)
                let push_pos = !unconditional && pos_val.root.is_none()
                if push_pos { builder.values.push(Value(pos_val.slot, pos_val.value_type, none)) }
                let next_try = if unconditional { none } else { present(builder.continuation(none, sub_pat_node.span)) }
                if inner_node.kind.is(NodeKind.PatternWildcard) {
                    if pos_val.root.is_present() && !pos_consumed_to_none { builder.drop_value(Value(pos_val.slot, pos_val.value_type, pos_val.root), arm.span) }
                } else if is_none_inner && pos_consumed_to_none {
                } else if let present(pf) = expressions.expression(sub_pat_id),
                    let present(Binding.TaggedPattern(_, present(slot)) | Binding.OptionalPattern(present(slot))) = pf.binding {
                    try builder.bind(expressions, slot, Value(pos_val.slot, pos_val.value_type, pos_val.root), arm.span)
                } else if let present(inf) = expressions.expression(inner_id),
                    let present(Binding.TuplePattern) = inf.binding {
                    try lower_tuple_pattern(mut builder, source, parsed, expressions, checked, inner_id, Value(pos_val.slot, pos_val.value_type, pos_val.root), next_try, mark, present(arm_id))
                } else if let present(inf) = expressions.expression(inner_id),
                    let present(Binding.Local(slot)) = inf.binding {
                    try builder.bind(expressions, slot, Value(pos_val.slot, pos_val.value_type, pos_val.root), arm.span)
                } else {
                    if pos_val.root.is_present(), let DataType.Optional(_) = pos_val.value_type,
                        (inner_node.kind.is(NodeKind.PatternVariant) && inner_node.children.end - inner_node.children.begin >= 2u32) {
                        pos_consumed_to_none = true
                    }
                    try lower_nested_pattern(mut builder, source, parsed, expressions, checked, inner_id, Value(pos_val.slot, pos_val.value_type, pos_val.root), next_try, mark, present(arm_id))
                }
                if push_pos { let _ = builder.values.pop() }
                if let present(join_or) = pos_or_blk {
                    var full_args = List<usize>()
                    for bslot in pos_or_slots.as_slice() {
                        let bpos = try builder.local_position(bslot, arm.span)
                        full_args.push(builder.locals[bpos].value.slot)
                    }
                    builder.leave_scope(mark, arm.span, false)
                    let base_edge = builder.edge(join_or)
                    for ex in base_edge.arguments.as_slice() { full_args.push(ex) }
                    builder.close(Terminator.Jump(Edge(join_or, take full_args)))
                } else {
                    var arm_slots = List<usize>()
                    var arm_types = List<DataType>()
                    var arm_vals = List<usize>()
                    var arm_owned = List<(usize, usize)>()
                    for li in mark..builder.locals.len() {
                        if let present(r) = builder.locals[li].value.root {
                            arm_owned.push((builder.locals[li].id, r))
                        } else {
                            arm_slots.push(builder.locals[li].id)
                            arm_types.push(builder.locals[li].value.value_type)
                            arm_vals.push(builder.locals[li].value.slot)
                        }
                    }
                    builder.leave_scope(mark, arm.span, false)
                    let blk = builder.continuation(none, arm.span, false, take arm_types)
                    let base_edge = builder.edge(blk)
                    var full_args = take arm_vals
                    for ex in base_edge.arguments.as_slice() { full_args.push(ex) }
                    builder.close(Terminator.Jump(Edge(blk, take full_args)))
                    deferred.push((branch_id, blk, take arm_slots, take arm_owned))
                }
                if let present(nt) = next_try {
                    builder.enter(nt)
                    if push_pos { pos_val = try builder.pop_value(arm.span) }
                } else { pos_done = true; break }
            }
            if let present(join_or) = pos_or_blk, matched_pos {
                deferred.push((branch_id, join_or, take pos_or_slots, List<(usize, usize)>()))
            }
            if !matched_pos { continue }
        }
        if !pos_done {
            if pos_val.root.is_present() && !pos_consumed_to_none { builder.drop_value(Value(pos_val.slot, pos_val.value_type, pos_val.root), item.span) }
            builder.close(Terminator.Abort)
        }
        builder.enter(neg_blk)
        var neg_val = if let present(nr) = neg_root { present(Value(0usize, negative.or_panic(), present(nr))) }
            else if negative.is_present() { present(try builder.pop_value(item.span)) }
            else { none }
        var neg_done = false
        for position in (item.children.begin + 1u32)..item.children.end {
            if neg_done { break }
            let arm_id = parsed.children[position as usize]
            let arm = parsed.nodes[arm_id.index as usize]
            let arm_count = arm.children.end - arm.children.begin
            let pattern_id = child(parsed, arm, 0usize)
            let branch_id = child(parsed, arm, (arm_count - 1u32) as usize)
            let pnode = parsed.nodes[pattern_id.index as usize]
            if pnode.kind.is(NodeKind.PatternWildcard) || pnode.kind.is(NodeKind.Name) || pnode.kind.is(NodeKind.None) ||
                (pnode.kind.is(NodeKind.PatternVariant) && pnode.children.end - pnode.children.begin == 1u32) {
                var neg_slots = List<usize>()
                var neg_types = List<DataType>()
                var neg_vals = List<usize>()
                var neg_owned = List<(usize, usize)>()
                if let present(pf) = expressions.expression(pattern_id), let present(Binding.Local(slot)) = pf.binding {
                    if let present(nv) = neg_val {
                        let bound_whole = if let DataType.Outcome(outcome) = input.value_type {
                            if let present(r) = nv.root {
                                builder.emit_value(Operation.MoveOwned(r), nv.value_type, arm.span)
                                let mv = try builder.pop_value(arm.span)
                                builder.emit_value(Operation.ConstructOutcome(outcome, true, mv.slot), input.value_type, arm.span)
                                try builder.protect(input.value_type, arm.span)
                                try builder.pop_value(arm.span)
                            } else {
                                builder.emit_value(Operation.ConstructOutcome(outcome, true, nv.slot), input.value_type, arm.span)
                                try builder.pop_value(arm.span)
                            }
                        } else { nv }
                        if let present(r) = bound_whole.root { neg_owned.push((slot, r)) }
                        else { neg_slots.push(slot); neg_types.push(bound_whole.value_type); neg_vals.push(bound_whole.slot) }
                    } else if let DataType.Optional(payload) = input.value_type {
                        builder.emit_value(Operation.ConstructOptional(payload, none), input.value_type, arm.span)
                        if owns_value(checked, input.value_type) { try builder.protect(input.value_type, arm.span) }
                        let none_val = try builder.pop_value(arm.span)
                        if let present(r) = none_val.root { neg_owned.push((slot, r)) }
                        else { neg_slots.push(slot); neg_types.push(none_val.value_type); neg_vals.push(none_val.slot) }
                    }
                } else if let present(nv) = neg_val, nv.root.is_present() { builder.drop_value(nv, arm.span) }
                let blk = builder.continuation(none, arm.span, false, take neg_types)
                let base_edge = builder.edge(blk)
                var full_args = take neg_vals
                for ex in base_edge.arguments.as_slice() { full_args.push(ex) }
                builder.close(Terminator.Jump(Edge(blk, take full_args)))
                builder.leave_scope(mark, arm.span, false)
                deferred.push((branch_id, blk, take neg_slots, take neg_owned))
                neg_done = true
                break
            }
            let alt_count = pattern_count(pnode)
            for ai in 0u32..alt_count {
                let sub_pat_id = pattern_alternative(parsed, pattern_id, pnode, ai)
                let sub_pat_node = parsed.nodes[sub_pat_id.index as usize]
                let is_neg_alt = if let present(pf) = expressions.expression(sub_pat_id),
                    let present(Binding.TaggedPattern(true, _)) = pf.binding { true }
                    else if sub_pat_node.kind.is(NodeKind.None) || (sub_pat_node.kind.is(NodeKind.PatternVariant) && sub_pat_node.children.end - sub_pat_node.children.begin == 1u32) { true }
                    else if sub_pat_node.kind.is(NodeKind.PatternVariant) && sub_pat_node.children.end - sub_pat_node.children.begin >= 2u32 {
                        let tag_sp = parsed.nodes[child(parsed, sub_pat_node, 0usize).index as usize].span
                        read source.bytes.as_slice()[tag_sp.begin as usize..tag_sp.end as usize] == b"failure"
                    } else { false }
                if !is_neg_alt { continue }
                if let present(nv) = neg_val {
                    if sub_pat_node.children.end - sub_pat_node.children.begin >= 2u32 {
                        let inner_id = child(parsed, sub_pat_node, 1usize)
                        let inner_node = parsed.nodes[inner_id.index as usize]
                        let unconditional = inner_node.kind.is(NodeKind.PatternWildcard) ||
                            (if let present(pf) = expressions.expression(sub_pat_id), let present(Binding.TaggedPattern(true, present(_))) = pf.binding { true } else { false }) ||
                            (if let present(inf) = expressions.expression(inner_id), let present(Binding.Local(_)) = inf.binding { true } else { false }) ||
                            inner_node.kind.is(NodeKind.Name)
                        let push_neg = !unconditional && nv.root.is_none()
                        if push_neg { builder.values.push(Value(nv.slot, nv.value_type, none)) }
                        let next_try = if unconditional { none } else { present(builder.continuation(none, sub_pat_node.span)) }
                        if inner_node.kind.is(NodeKind.PatternWildcard) {
                            if nv.root.is_present() { builder.drop_value(nv, arm.span) }
                        } else if let present(pf) = expressions.expression(sub_pat_id),
                            let present(Binding.TaggedPattern(true, present(slot))) = pf.binding {
                            try builder.bind(expressions, slot, nv, arm.span)
                        } else if let present(inf) = expressions.expression(inner_id),
                            let present(Binding.Local(slot)) = inf.binding {
                            try builder.bind(expressions, slot, nv, arm.span)
                        } else {
                            try lower_nested_pattern(mut builder, source, parsed, expressions, checked, inner_id, nv, next_try, mark, present(arm_id))
                        }
                        if push_neg { let _ = builder.values.pop() }
                        var neg_slots = List<usize>()
                        var neg_types = List<DataType>()
                        var neg_vals = List<usize>()
                        var neg_owned = List<(usize, usize)>()
                        for li in mark..builder.locals.len() {
                            if let present(r) = builder.locals[li].value.root {
                                neg_owned.push((builder.locals[li].id, r))
                            } else {
                                neg_slots.push(builder.locals[li].id)
                                neg_types.push(builder.locals[li].value.value_type)
                                neg_vals.push(builder.locals[li].value.slot)
                            }
                        }
                        builder.leave_scope(mark, arm.span, false)
                        let blk = builder.continuation(none, arm.span, false, take neg_types)
                        let base_edge = builder.edge(blk)
                        var full_args = take neg_vals
                        for ex in base_edge.arguments.as_slice() { full_args.push(ex) }
                        builder.close(Terminator.Jump(Edge(blk, take full_args)))
                        deferred.push((branch_id, blk, take neg_slots, take neg_owned))
                        if let present(nt) = next_try {
                            builder.enter(nt)
                            if push_neg { neg_val = present(try builder.pop_value(arm.span)) }
                        } else { neg_done = true; break }
                        continue
                    }
                    if nv.root.is_present() { builder.drop_value(nv, arm.span) }
                }
                let blk = builder.continuation(none, arm.span)
                let base_edge = builder.edge(blk)
                builder.close(Terminator.Jump(take base_edge))
                builder.leave_scope(mark, arm.span, false)
                deferred.push((branch_id, blk, List<usize>(), List<(usize, usize)>()))
                neg_done = true
                break
            }
        }
        if !neg_done {
            if let present(nv) = neg_val, nv.root.is_present() { builder.drop_value(nv, item.span) }
            builder.close(Terminator.Abort)
        }
        let borrowed_result = if let present(join) = joined, builder.blocks[join].result_root.is_none(),
            !builder.blocks[join].parameters.is_empty() {
            let rt = builder.blocks[join].parameters[builder.blocks[join].parameters.len() - 1usize]
            rt.is_read_place() || rt.stored_type().is_present() || rt.is_byte_view() || rt.is_text() || rt.slice().is_present() ||
                match rt {
                    DataType.ReadByteProduct(_) | DataType.ByteSlicePointer(_) | DataType.RegionProduct(_, _) | DataType.Pointer(_) | DataType.MutableBytes(_) => true,
                    _ => false
                }
        } else { false }
        while let present((branch_id, blk, slots, owned_slots)) = deferred.pop() {
            if let present(join) = joined { builder.work.push(Work.Jump(join)) }
            builder.work.push(if borrowed_result { Work.LeaveScopeKeep(mark) } else { Work.LeaveScope(mark, item.span) })
            builder.work.push(Work.Evaluate(branch_id))
            for (slot, root) in owned_slots.as_slice() { builder.work.push(Work.BindOwnedPayload(present(slot), root, item.span)) }
            let prefix = slots.len()
            for slot in slots.as_slice() { builder.work.push(Work.BindPayload(slot, item.span)) }
            builder.work.push(if prefix == 0usize { Work.Enter(blk) } else { Work.EnterReadArm(blk, prefix) })
        }
        return
    }
    var succeeded: Edge? = none
    var failed: Edge? = none
    var success_root: usize? = none
    var failure_root: usize? = none
    var success_blk: usize? = none
    let borrowed_result = if let present(join) = joined, builder.blocks[join].result_root.is_none(),
        !builder.blocks[join].parameters.is_empty() {
        let rt = builder.blocks[join].parameters[builder.blocks[join].parameters.len() - 1usize]
        rt.is_read_place() || rt.stored_type().is_present() || rt.is_byte_view() || rt.is_text() || rt.slice().is_present() ||
            match rt {
                DataType.ReadByteProduct(_) | DataType.ByteSlicePointer(_) | DataType.RegionProduct(_, _) | DataType.Pointer(_) | DataType.MutableBytes(_) => true,
                _ => false
            }
    } else { false }
    if let present(block) = joined { builder.work.push(Work.Enter(block)) }
    let mark = builder.locals.len()
    for position in (item.children.begin + 1u32)..item.children.end {
        let arm_id = parsed.children[position as usize]
        let arm = parsed.nodes[arm_id.index as usize]
        let pattern_id = child(parsed, arm, 0usize)
        let present(pattern) = expressions.expression(pattern_id) else { throw LoweringError.Inconsistent(arm.span) }
        let present(Binding.TaggedPattern(alternate, binding_index)) = pattern.binding else { throw LoweringError.Inconsistent(arm.span) }
        let payload = if alternate { negative } else { present(positive) }
        let root = if input.root.is_present(), let present(ty) = payload, owns_value(checked, ty) { builder.new_root(ty).root } else { none }
        let borrowed = !alternate && (match input.value_type { DataType.RawOptionalCell(_) | DataType.ByteSlicePointer(_) => true, _ => false })
        let block = if borrowed { builder.continuation(none, arm.span, false, alloc.vec.from_array([positive])) }
            else { builder.continuation(if root.is_present() { none } else { payload }, arm.span) }
        if alternate { failed = present(builder.edge(block)); failure_root = root }
        else { succeeded = present(builder.edge(block)); success_root = root; success_blk = present(block) }
        if let present(join) = joined { builder.work.push(Work.Jump(join)) }
        builder.work.push(if borrowed_result { Work.LeaveScopeKeep(mark) } else { Work.LeaveScope(mark, arm.span) })
        builder.work.push(Work.Evaluate(child(parsed, arm, 1usize)))
        if payload.is_present() {
            let subpattern = child(parsed, parsed.nodes[pattern_id.index as usize], 1usize)
            let tuple = if let present(fact) = expressions.expression(subpattern),
                let present(Binding.TuplePattern) = fact.binding { true } else { false }
            let nested = !tuple && binding_index.is_none() &&
                !parsed.nodes[subpattern.index as usize].kind.is(NodeKind.PatternWildcard)
            if tuple {
                if borrowed || binding_index.is_present() { throw LoweringError.Inconsistent(arm.span) }
                if let present(index) = root { builder.work.push(Work.BindOwnedTuplePattern(subpattern, index)) }
                else { builder.work.push(Work.BindTuplePattern(subpattern)) }
            } else if nested {
                builder.work.push(Work.BindNestedPattern(subpattern, none, root, mark, present(arm_id)))
            } else {
                builder.work.push(if let present(index) = root { Work.BindOwnedPayload(binding_index, index, arm.span) }
                    else if let present(index) = binding_index { Work.BindPayload(index, arm.span) } else { Work.Discard(arm.span) })
            }
        }
        builder.work.push(if borrowed { Work.EnterReadArm(block, 1usize) } else { Work.Enter(block) })
    }
    let present(succeeded) = take succeeded else { throw LoweringError.Inconsistent(item.span) }
    let present(failed) = take failed else { throw LoweringError.Inconsistent(item.span) }
    match input.value_type {
        DataType.Outcome(outcome) => {
            if let present(root) = input.root {
                builder.close(Terminator.SwitchOwnedOutcome(outcome, root, success_root, failure_root, take succeeded, take failed))
            } else { builder.close(Terminator.SwitchOutcome(outcome, input.slot, take succeeded, take failed)) }
        },
        DataType.Optional(payload) => {
            if let present(root) = input.root {
                let present(destination) = success_root else { throw LoweringError.Inconsistent(item.span) }
                builder.close(Terminator.SwitchOwnedOptional(payload, root, destination, take succeeded, take failed))
            } else {
                builder.close(Terminator.SwitchOptional(payload, input.slot, take succeeded, take failed))
            }
        },
        DataType.RawOptionalCell(payload) =>
            builder.close(Terminator.BranchOptionalCell(payload, input.slot, take succeeded, take failed)),
        DataType.ByteSlicePointer(access) => {
            let ptr_ty = mettle_types.ThinPointer(access, Pointee.Scalar(Scalar.U8))
            builder.emit_value(Operation.Ext(ExtOp.make(25u8, DataType.Pointer(ptr_ty), input.slot)), DataType.Pointer(ptr_ty), item.span)
            let raw_ptr = try builder.pop_value(item.span)
            builder.emit_value(Operation.NullPointer(ptr_ty), DataType.Pointer(ptr_ty), item.span)
            let null_ptr = try builder.pop_value(item.span)
            builder.emit(Operation.PointerEqual(false, raw_ptr.slot, null_ptr.slot), Scalar.Bool, item.span)
            let is_non_null = try builder.pop_value(item.span)
            builder.emit_value(Operation.RawToByteSlice(input.slot), DataType.BorrowedBytes, item.span)
            let view_v = try builder.pop_value(item.span)
            let sblk = success_blk.or_panic()
            let base_e = builder.edge(sblk)
            var full = alloc.vec.from_array([view_v.slot])
            for ex in base_e.arguments.as_slice() { full.push(ex) }
            builder.close(Terminator.Branch(is_non_null.slot, Edge(sblk, take full), take failed))
        },
        _ => throw LoweringError.Inconsistent(item.span)
    }
}

fn optional_cell_address(mut builder: Builder, source: frontend.CellSource, payload: ProductId, span: Span): Unit {
    let address = match source {
        frontend.CellSource.Static(index) => Operation.StaticAddress(StaticId(index)),
        frontend.CellSource.Parameter(index) => Operation.Parameter(index)
    }
    builder.emit_value(take address, DataType.ReadOptionalCell(payload), span)
}

fn optional_cell_pointer(mut builder: Builder, source: frontend.CellSource, payload: ProductId, span: Span): Value throws LoweringError {
    optional_cell_address(mut builder, source, payload, span)
    let address = try builder.pop_value(span)
    builder.emit_value(Operation.ProjectOptionalCell(address.slot), DataType.RawOptionalCell(payload), span)
    try builder.pop_value(span)
}

fn read_arm(mut builder: Builder, read parsed: Parsed, read expressions: BodyFacts, read checked: List<CheckedModule>,
    owner: EnumId, ordinal: usize, pattern: NodeId, first: u32, span: Span): (usize, usize) throws LoweringError {
    let end = parsed.nodes[pattern.index as usize].children.end
    let vtypes = read checked[owner.module_index].enumerations[owner.index].variants[ordinal].types
    var parameters = with_capacity<DataType>((end - first) as usize + builder.locals.len() + builder.values.len())
    for position in first..end {
        let fidx = (position - first) as usize
        let id = parsed.children[position as usize]
        let ty = if fidx < vtypes.len() {
            let ft = vtypes[fidx]
            if owns_value(checked, ft) { ft.as_read_place().or(ft) } else { ft }
        } else if let present(field) = expressions.expression(id), let present(t) = value_type(field) {
            if owns_value(checked, t) { t.as_read_place().or(t) } else { t }
        } else { throw LoweringError.Inconsistent(span) }
        parameters.push(ty)
    }
    (builder.continuation(none, span, false, take parameters), (end - first) as usize)
}

fn lower_tuple_match(mut builder: Builder, read source: SourceFile, read parsed: Parsed, read expressions: BodyFacts,
    read checked: List<CheckedModule>, item: SyntaxNode, input: Value, tuple_id: ProductId, joined: usize?): Unit throws LoweringError {
    let fields = read checked[tuple_id.module_index].products[tuple_id.index].fields
    let arity = fields.len()
    let base_vals = builder.values.len()
    for ci in 0usize..arity {
        let fty = try field_data_type(fields[ci].field_type, item.span)
        builder.emit_value(Operation.Project(tuple_id, ci, input.slot), fty, item.span)
    }
    try lower_tuple_match_values(mut builder, source, parsed, expressions, checked, item, arity, base_vals, joined)
}

fn lower_tuple_match_values(mut builder: Builder, read source: SourceFile, read parsed: Parsed, read expressions: BodyFacts,
    read checked: List<CheckedModule>, item: SyntaxNode, arity: usize, base_vals: usize, joined: usize?): Unit throws LoweringError {
    let mark = builder.locals.len()
    var arms = List<(NodeId, usize, NodeId?, usize?, List<usize>)>()
    for position in (item.children.begin + 1u32)..item.children.end {
        let arm_id = parsed.children[position as usize]
        let arm = parsed.nodes[arm_id.index as usize]
        let arm_count = arm.children.end - arm.children.begin
        let pattern = child(parsed, arm, 0usize)
        let branch_id = child(parsed, arm, (arm_count - 1u32) as usize)
        let guard_id = if arm_count == 3u32 {
            let g = child(parsed, arm, 1usize)
            present(if parsed.nodes[g.index as usize].kind.is(NodeKind.Guard) {
                child(parsed, parsed.nodes[g.index as usize], 0usize)
            } else { g })
        } else { none }
        let last = position + 1u32 == item.children.end
        let pnode = parsed.nodes[pattern.index as usize]
        if pnode.kind.is(NodeKind.PatternWildcard) {
            builder.values.truncate(base_vals)
            let matched = builder.continuation(none, arm.span)
            let edge = builder.edge(matched)
            builder.close(Terminator.Jump(take edge))
            arms.push((branch_id, matched, guard_id, none, List<usize>()))
            break
        }
        let alt_count = pattern_count(pnode)
        let missed = builder.continuation(none, arm.span)
        for ai in 0u32..alt_count {
            let alt_id = pattern_alternative(parsed, pattern, pnode, ai)
            let anode = parsed.nodes[alt_id.index as usize]
            let alt_last = ai + 1u32 == alt_count
            let alt_miss = if alt_last { missed } else { builder.continuation(none, anode.span) }
            if anode.kind.is(NodeKind.PatternWildcard) {
                builder.values.truncate(base_vals)
                let matched = builder.continuation(none, arm.span)
                let edge = builder.edge(matched)
                builder.close(Terminator.Jump(take edge))
                arms.push((branch_id, matched, guard_id, none, List<usize>()))
                break
            }
            if !anode.kind.is(NodeKind.PatternTuple) || (anode.children.end - anode.children.begin) as usize != arity {
                throw LoweringError.Inconsistent(anode.span)
            }
            var saved_locals = List<LocalValue>()
            for ci in 0usize..arity {
                let sp_id = child(parsed, anode, ci)
                let sp_node = parsed.nodes[sp_id.index as usize]
                let comp = builder.values[base_vals + ci]
                if sp_node.kind.is(NodeKind.PatternWildcard) { continue }
                if let DataType.Optional(payload) = comp.value_type {
                    let is_none = sp_node.kind.is(NodeKind.None) ||
                        (sp_node.kind.is(NodeKind.PatternVariant) && sp_node.children.end - sp_node.children.begin == 1u32)
                    if is_none {
                        let cont = builder.continuation(none, sp_node.span)
                        let yes_drop = builder.continuation(present(payload.value_type()), sp_node.span)
                        let yes_edge = builder.edge(yes_drop)
                        let no_edge = builder.edge(cont)
                        builder.close(Terminator.SwitchOptional(payload, comp.slot, take yes_edge, take no_edge))
                        builder.enter(yes_drop)
                        let _ = try builder.pop_value(sp_node.span)
                        saved_locals.clear()
                        while builder.locals.len() > mark { saved_locals.push(builder.locals.pop().or_panic()) }
                        let miss_edge = builder.edge(alt_miss)
                        while let present(lb) = saved_locals.pop() { builder.locals.push(take lb) }
                        builder.close(Terminator.Jump(take miss_edge))
                        builder.enter(cont)
                        continue
                    }
                    if sp_node.kind.is(NodeKind.PatternVariant) && sp_node.children.end - sp_node.children.begin == 2u32 {
                        let inner_id = child(parsed, sp_node, 1usize)
                        let cont = builder.continuation(present(payload.value_type()), sp_node.span)
                        let yes_edge = builder.edge(cont)
                        saved_locals.clear()
                        while builder.locals.len() > mark { saved_locals.push(builder.locals.pop().or_panic()) }
                        let no_edge = builder.edge(alt_miss)
                        while let present(lb) = saved_locals.pop() { builder.locals.push(take lb) }
                        builder.close(Terminator.SwitchOptional(payload, comp.slot, take yes_edge, take no_edge))
                        builder.enter(cont)
                        let inner_val = try builder.pop_value(sp_node.span)
                        if let present(sp_f) = expressions.expression(sp_id),
                            let present(Binding.TaggedPattern(false, present(slot)) | Binding.OptionalPattern(present(slot))) = sp_f.binding {
                            try builder.bind(expressions, slot, inner_val, sp_node.span)
                        } else if let present(in_f) = expressions.expression(inner_id), let present(Binding.Local(slot)) = in_f.binding {
                            try builder.bind(expressions, slot, inner_val, sp_node.span)
                        } else if let present(in_f) = expressions.expression(inner_id), let present(Binding.TuplePattern) = in_f.binding {
                            try lower_tuple_pattern(mut builder, source, parsed, expressions, checked, inner_id, inner_val, present(alt_miss), mark, present(arm_id))
                        } else if !parsed.nodes[inner_id.index as usize].kind.is(NodeKind.PatternWildcard) {
                            try lower_nested_pattern(mut builder, source, parsed, expressions, checked, inner_id, inner_val, present(alt_miss), mark, present(arm_id))
                        }
                        continue
                    }
                }
                if sp_node.kind.is(NodeKind.PatternOr) {
                    let sub_n = pattern_count(sp_node)
                    var or_slots = List<usize>()
                    var or_types = List<DataType>()
                    let first_sub = pattern_alternative(parsed, sp_id, sp_node, 0u32)
                    if let present(f0) = expressions.expression(first_sub),
                        let present(Binding.PayloadPattern(ord0, first0)) = f0.binding,
                        let present(own0) = f0.enumeration {
                        let fn0 = parsed.nodes[first_sub.index as usize]
                        let vt0 = read checked[own0.module_index].enumerations[own0.index].variants[ord0].types
                        for pp in first0..fn0.children.end {
                            let fidx = (pp - first0) as usize
                            let cid = parsed.children[pp as usize]
                            if let present(cf) = expressions.expression(cid), let present(Binding.Local(s)) = cf.binding {
                                let cty = if let present(t) = value_type(cf) { t } else if fidx < vt0.len() { vt0[fidx] } else { throw LoweringError.Inconsistent(sp_node.span) }
                                or_slots.push(s)
                                or_types.push(cty)
                            }
                        }
                    }
                    let cont = builder.continuation(none, sp_node.span, false, take or_types)
                    for si in 0u32..sub_n {
                        let sub_id = pattern_alternative(parsed, sp_id, sp_node, si)
                        let sub_last = si + 1u32 == sub_n
                        let sub_next = if sub_last { alt_miss } else { builder.continuation(none, sp_node.span) }
                        let cur_comp = builder.values[base_vals + ci]
                        let present(sub_f) = expressions.expression(sub_id) else { throw LoweringError.Inconsistent(sp_node.span) }
                        if let present(Binding.PatternVariant(bits)) = sub_f.binding, let present(owner) = sub_f.enumeration {
                            builder.emit(Operation.EnumTest(owner, bits, cur_comp.slot), Scalar.Bool, sp_node.span)
                            let ok = try builder.pop_value(sp_node.span)
                            let yes = builder.edge(cont)
                            saved_locals.clear()
                            if sub_last { while builder.locals.len() > mark { saved_locals.push(builder.locals.pop().or_panic()) } }
                            let no = builder.edge(sub_next)
                            while let present(lb) = saved_locals.pop() { builder.locals.push(take lb) }
                            builder.close(Terminator.Branch(ok.slot, take yes, take no))
                        } else if let present(Binding.PayloadPattern(ordinal, first)) = sub_f.binding, let present(owner) = sub_f.enumeration {
                            let sub_n_node = parsed.nodes[sub_id.index as usize]
                            let sub_end = sub_n_node.children.end
                            let vtypes = read checked[owner.module_index].enumerations[owner.index].variants[ordinal].types
                            let acc = builder.continuation(none, sp_node.span)
                            let yes = builder.edge(acc)
                            for pp in first..sub_end {
                                let fidx = (pp - first) as usize
                                let cid = parsed.children[pp as usize]
                                let cty = if let present(cf) = expressions.expression(cid), let present(t) = value_type(cf) { t }
                                    else if fidx < vtypes.len() { vtypes[fidx] }
                                    else { throw LoweringError.Inconsistent(sp_node.span) }
                                builder.blocks[acc].parameters.push(cty)
                            }
                            saved_locals.clear()
                            if sub_last { while builder.locals.len() > mark { saved_locals.push(builder.locals.pop().or_panic()) } }
                            let no = builder.edge(sub_next)
                            while let present(lb) = saved_locals.pop() { builder.locals.push(take lb) }
                            builder.close(Terminator.BranchVariant(owner, ordinal, cur_comp.slot, take yes, take no))
                            builder.enter(acc)
                            var popped = with_capacity<Value>((sub_end - first) as usize)
                            for _ in first..sub_end { popped.push(try builder.pop_value(sp_node.span)) }
                            popped.reverse()
                            var lead_args = List<usize>()
                            for pp in first..sub_end {
                                let cid = parsed.children[pp as usize]
                                if let present(cf) = expressions.expression(cid), let present(Binding.Local(_)) = cf.binding {
                                    lead_args.push(popped[(pp - first) as usize].slot)
                                }
                            }
                            let base_e = builder.edge(cont)
                            for ex in base_e.arguments.as_slice() { lead_args.push(ex) }
                            builder.close(Terminator.Jump(Edge(cont, take lead_args)))
                        } else {
                            let yes = builder.edge(cont)
                            builder.close(Terminator.Jump(take yes))
                            break
                        }
                        if !sub_last { builder.enter(sub_next) }
                    }
                    let prefix = or_slots.len()
                    if prefix == 0usize { builder.enter(cont) }
                    else {
                        builder.enter(cont, prefix)
                        var bound_vals = with_capacity<Value>(prefix)
                        for _ in 0usize..prefix { bound_vals.push(try builder.pop_value(sp_node.span)) }
                        bound_vals.reverse()
                        for bi in 0usize..prefix { try builder.bind(expressions, or_slots[bi], bound_vals[bi], sp_node.span) }
                    }
                    continue
                }
                let present(sf) = expressions.expression(sp_id) else { throw LoweringError.Inconsistent(sp_node.span) }
                if let present(Binding.Local(slot)) = sf.binding {
                    try builder.bind(expressions, slot, comp, sp_node.span)
                    continue
                }
                if let present(Binding.PatternVariant(bits)) = sf.binding, let present(owner) = sf.enumeration {
                    builder.emit(Operation.EnumTest(owner, bits, comp.slot), Scalar.Bool, sp_node.span)
                    let ok = try builder.pop_value(sp_node.span)
                    let cont = builder.continuation(none, sp_node.span)
                    let yes = builder.edge(cont)
                    saved_locals.clear()
                    while builder.locals.len() > mark { saved_locals.push(builder.locals.pop().or_panic()) }
                    let no = builder.edge(alt_miss)
                    while let present(lb) = saved_locals.pop() { builder.locals.push(take lb) }
                    builder.close(Terminator.Branch(ok.slot, take yes, take no))
                    builder.enter(cont)
                    continue
                }
                if let present(Binding.PayloadPattern(ordinal, first)) = sf.binding, let present(owner) = sf.enumeration {
                    let end = sp_node.children.end
                    let vtypes = read checked[owner.module_index].enumerations[owner.index].variants[ordinal].types
                    let cont = builder.continuation(none, sp_node.span)
                    let yes = builder.edge(cont)
                    for pp in first..end {
                        let fidx = (pp - first) as usize
                        let cid = parsed.children[pp as usize]
                        let cty = if let present(cf) = expressions.expression(cid), let present(t) = value_type(cf) { t }
                            else if fidx < vtypes.len() { vtypes[fidx] }
                            else { throw LoweringError.Inconsistent(sp_node.span) }
                        builder.blocks[cont].parameters.push(cty)
                    }
                    saved_locals.clear()
                    while builder.locals.len() > mark { saved_locals.push(builder.locals.pop().or_panic()) }
                    let no = builder.edge(alt_miss)
                    while let present(lb) = saved_locals.pop() { builder.locals.push(take lb) }
                    builder.close(Terminator.BranchVariant(owner, ordinal, comp.slot, take yes, take no))
                    builder.enter(cont)
                    var popped = with_capacity<Value>((end - first) as usize)
                    for _ in first..end { popped.push(try builder.pop_value(sp_node.span)) }
                    popped.reverse()
                    for pp in first..end {
                        let cid = parsed.children[pp as usize]
                        let fv = popped[(pp - first) as usize]
                        if let present(cf) = expressions.expression(cid), let present(Binding.Local(slot)) = cf.binding {
                            try builder.bind(expressions, slot, fv, sp_node.span)
                        } else if !parsed.nodes[cid.index as usize].kind.is(NodeKind.PatternWildcard) {
                            try lower_nested_pattern(mut builder, source, parsed, expressions, checked, cid, fv, present(alt_miss), mark, present(arm_id))
                        }
                    }
                    continue
                }
                if let present(bits) = sf.integer, let DataType.Scalar(sc) = comp.value_type {
                    builder.emit(Operation.Integer(sc, bits), sc, sp_node.span)
                    let lit = try builder.pop_value(sp_node.span)
                    builder.emit(Operation.Compare(Comparison.Equal, sc, comp.slot, lit.slot), Scalar.Bool, sp_node.span)
                    let ok = try builder.pop_value(sp_node.span)
                    let cont = builder.continuation(none, sp_node.span)
                    let yes = builder.edge(cont)
                    saved_locals.clear()
                    while builder.locals.len() > mark { saved_locals.push(builder.locals.pop().or_panic()) }
                    let no = builder.edge(alt_miss)
                    while let present(lb) = saved_locals.pop() { builder.locals.push(take lb) }
                    builder.close(Terminator.Branch(ok.slot, take yes, take no))
                    builder.enter(cont)
                    continue
                }
                if sp_node.kind.is(NodeKind.Boolean), let DataType.Scalar(Scalar.Bool) = comp.value_type {
                    let bval = if let present(bits) = sf.integer { bits != 0u128 } else { false }
                    builder.emit(Operation.Boolean(bval), Scalar.Bool, sp_node.span)
                    let lit = try builder.pop_value(sp_node.span)
                    builder.emit(Operation.Compare(Comparison.Equal, Scalar.Bool, comp.slot, lit.slot), Scalar.Bool, sp_node.span)
                    let ok = try builder.pop_value(sp_node.span)
                    let cont = builder.continuation(none, sp_node.span)
                    let yes = builder.edge(cont)
                    saved_locals.clear()
                    while builder.locals.len() > mark { saved_locals.push(builder.locals.pop().or_panic()) }
                    let no = builder.edge(alt_miss)
                    while let present(lb) = saved_locals.pop() { builder.locals.push(take lb) }
                    builder.close(Terminator.Branch(ok.slot, take yes, take no))
                    builder.enter(cont)
                    continue
                }
                throw LoweringError.Inconsistent(sp_node.span)
            }
            if guard_id.is_none() { builder.values.truncate(base_vals) }
            var arm_slots = List<usize>()
            var arm_types = List<DataType>()
            var arm_vals = List<usize>()
            for li in mark..builder.locals.len() {
                arm_slots.push(builder.locals[li].id)
                arm_types.push(builder.locals[li].value.value_type)
                arm_vals.push(builder.locals[li].value.slot)
            }
            builder.leave_scope(mark, arm.span, false)
            let matched = builder.continuation(none, arm.span, false, take arm_types)
            let base_edge = builder.edge(matched)
            var full_args = take arm_vals
            for ex in base_edge.arguments.as_slice() { full_args.push(ex) }
            builder.close(Terminator.Jump(Edge(matched, take full_args)))
            arms.push((branch_id, matched, guard_id, if guard_id.is_present() { present(alt_miss) } else { none }, take arm_slots))
            if !alt_last { builder.enter(alt_miss) }
        }
        builder.enter(missed)
        if last { builder.close(Terminator.Abort) }
    }
    if let present(block) = joined { builder.work.push(Work.Enter(block)) }
    while let present((branch, blk, guard_opt, missed_opt, arm_slots)) = arms.pop() {
        if let present(guard_expr) = guard_opt, let present(missed_blk) = missed_opt {
            builder.work.push(Work.GuardBranch(branch, missed_blk, joined, mark, parsed.nodes[guard_expr.index as usize].span, arity))
            builder.work.push(Work.Evaluate(guard_expr))
        } else {
            if let present(join) = joined { builder.work.push(Work.Jump(join)) }
            builder.work.push(Work.LeaveScope(mark, item.span))
            builder.work.push(Work.Evaluate(branch))
        }
        let prefix = arm_slots.len()
        for slot in arm_slots.as_slice() {
            builder.work.push(Work.BindPayload(slot, item.span))
        }
        builder.work.push(if prefix == 0usize { Work.Enter(blk) } else { Work.EnterReadArm(blk, prefix) })
    }
}

fn lower_match(mut builder: Builder, read source: SourceFile, read parsed: Parsed, read expressions: BodyFacts,
    read signature: frontend.Function, id: NodeId, read checked: List<CheckedModule>): Unit throws LoweringError {
    let item = parsed.nodes[id.index as usize]
    let span = item.span
    let present(fact) = expressions.expression(id) else { throw LoweringError.Inconsistent(span) }
    let scrutinee = child(parsed, item, 0usize)
    let scrutinee_node = parsed.nodes[scrutinee.index as usize]
    if scrutinee_node.kind.is(NodeKind.Tuple) && expressions.expression(scrutinee).is_none() {
        let arity = (scrutinee_node.children.end - scrutinee_node.children.begin) as usize
        var comps = with_capacity<Value>(arity)
        for _ in 0usize..arity { comps.push(try builder.pop_value(span)) }
        comps.reverse()
        let base_vals = builder.values.len()
        let joined = if let present(result) = value_type(fact) {
            present(builder.continuation(present(result), span, owns_value(checked, result)))
        } else { none }
        for v in comps.as_slice() { builder.values.push(v) }
        return try lower_tuple_match_values(mut builder, source, parsed, expressions, checked, item, arity, base_vals, joined)
    }
    let present(subject) = expressions.expression(scrutinee) else { throw LoweringError.Inconsistent(span) }
    let readonly = if let present(Binding.ReadMatchPlace(place)) = subject.binding { present(place) } else { none }
    let input = if let present(Binding.ReadOptionalCell(storage, payload)) = subject.binding {
        present(try optional_cell_pointer(mut builder, storage, payload, span))
    } else if readonly.is_none() { present(try builder.pop_value(span)) } else { none }
    let joined = if let present(result) = value_type(fact) {
        present(builder.continuation(present(result), span, owns_value(checked, result)))
    } else { none }
    if let present(input) = input, let DataType.Outcome(_) | DataType.Optional(_) | DataType.RawOptionalCell(_) | DataType.ByteSlicePointer(_) = input.value_type {
        return try lower_tagged_match(mut builder, source, parsed, expressions, item, input, joined, checked)
    }
    if let present(input) = input, let DataType.Product(tuple_id) = input.value_type, input.root.is_none() {
        return try lower_tuple_match(mut builder, source, parsed, expressions, checked, item, input, tuple_id, joined)
    }
    if let present(input) = input, let DataType.Scalar(sc) = input.value_type {
        var arms = List<(NodeId, usize, NodeId?, usize?)>()
        for position in (item.children.begin + 1u32)..item.children.end {
            let arm = parsed.nodes[parsed.children[position as usize].index as usize]
            let arm_count = arm.children.end - arm.children.begin
            let pattern = child(parsed, arm, 0usize)
            let branch_id = child(parsed, arm, (arm_count - 1u32) as usize)
            let guard_id = if arm_count == 3u32 {
                let g = child(parsed, arm, 1usize)
                present(if parsed.nodes[g.index as usize].kind.is(NodeKind.Guard) {
                    child(parsed, parsed.nodes[g.index as usize], 0usize)
                } else { g })
            } else { none }
            let pnode = parsed.nodes[pattern.index as usize]
            let matched = builder.continuation(none, arm.span)
            let last = position + 1u32 == item.children.end
            if pnode.kind.is(NodeKind.PatternWildcard) || pnode.kind.is(NodeKind.Name) {
                let jump = builder.edge(matched)
                builder.close(Terminator.Jump(take jump))
                arms.push((branch_id, matched, guard_id, none))
                continue
            }
            let missed = if last { builder.continuation(none, arm.span) } else { builder.continuation(none, arm.span) }
            let count = pattern_count(pnode)
            for pi in 0u32..count {
                let alt_id = pattern_alternative(parsed, pattern, pnode, pi)
                let alt_node = parsed.nodes[alt_id.index as usize]
                let alt_span = alt_node.span
                let alt_last = pi + 1u32 == count
                let next_blk = if alt_last { missed } else { builder.continuation(none, alt_span) }
                let lit_bits: u128? = if let present(af) = expressions.expression(alt_id), let present(b) = af.integer {
                    present(b)
                } else {
                    let inner_id = if alt_node.kind.is(NodeKind.PatternLiteral) && alt_node.children.end > alt_node.children.begin {
                        child(parsed, alt_node, 0usize)
                    } else { alt_id }
                    let inner_node = parsed.nodes[inner_id.index as usize]
                    if let present(inf) = expressions.expression(inner_id), let present(b) = inf.integer {
                        present(b)
                    } else if inner_node.kind.is(NodeKind.Byte) || inner_node.kind.is(NodeKind.Character) {
                        var diags = Diagnostics()
                        let sp = read source.bytes.as_slice()[inner_node.span.begin as usize..inner_node.span.end as usize]
                        let ch = mettle_syntax.character_value(sp, inner_node.kind.is(NodeKind.Byte), inner_node.span, mut diags)
                        if let present(v) = ch { present(v as u128) } else { none }
                    } else if inner_node.kind.is(NodeKind.Integer) {
                        let sp = read source.bytes.as_slice()[inner_node.span.begin as usize..inner_node.span.end as usize]
                        var acc = 0u128
                        var idx = 0usize
                        while idx < sp.len() {
                            let c = sp[idx]
                            if c >= b'0' && c <= b'9' { acc = acc * 10u128 + (c - b'0') as u128; idx += 1usize }
                            else if c == b'_' { idx += 1usize }
                            else { break }
                        }
                        present(acc)
                    } else { none }
                }
                if let present(bits) = lit_bits {
                    builder.emit(Operation.Integer(sc, bits), sc, alt_span)
                    let lit = try builder.pop_value(alt_span)
                    builder.emit(Operation.Compare(Comparison.Equal, sc, input.slot, lit.slot), Scalar.Bool, alt_span)
                    let eq = try builder.pop_value(alt_span)
                    let yes = builder.edge(matched)
                    let no = builder.edge(next_blk)
                    builder.close(Terminator.Branch(eq.slot, take yes, take no))
                } else {
                    let yes = builder.edge(matched)
                    builder.close(Terminator.Jump(take yes))
                }
                if !alt_last { builder.enter(next_blk) }
            }
            arms.push((branch_id, matched, guard_id, present(missed)))
            builder.enter(missed)
            if last { builder.close(Terminator.Abort) }
        }
        if let present(block) = joined { builder.work.push(Work.Enter(block)) }
        let mark = builder.locals.len()
        while let present((branch, target, guard_opt, missed_opt)) = arms.pop() {
            if let present(guard_id) = guard_opt, let present(missed_blk) = missed_opt {
                builder.work.push(Work.GuardBranch(branch, missed_blk, joined, mark, parsed.nodes[branch.index as usize].span, 0usize))
                builder.work.push(Work.Evaluate(guard_id))
            } else {
                if let present(block) = joined { builder.work.push(Work.Jump(block)) }
                builder.work.push(Work.LeaveScope(mark, parsed.nodes[branch.index as usize].span))
                builder.work.push(Work.Evaluate(branch))
            }
            builder.work.push(Work.Enter(target))
        }
        return
    }
    if let present(input) = input { builder.values.push(input) }
    var arms = with_capacity<(NodeId, NodeId, usize, usize, List<usize?>, usize?, NodeId?, usize?, List<usize>, List<(usize, usize)>, bool)>((item.children.end - item.children.begin - 1u32) as usize)
    let mark = builder.locals.len()
    for position in (item.children.begin + 1u32)..item.children.end {
        let arm_id = parsed.children[position as usize]
        let arm = parsed.nodes[arm_id.index as usize]
        let arm_count = arm.children.end - arm.children.begin
        let pattern = child(parsed, arm, 0usize)
        let branch_id = child(parsed, arm, (arm_count - 1u32) as usize)
        let guard_id = if arm_count == 3u32 {
            let g = child(parsed, arm, 1usize)
            present(if parsed.nodes[g.index as usize].kind.is(NodeKind.Guard) {
                child(parsed, parsed.nodes[g.index as usize], 0usize)
            } else { g })
        } else { none }
        if let present(place) = readonly {
            let alternatives = parsed.nodes[pattern.index as usize]
            let or_pattern = alternatives.kind.is(NodeKind.PatternOr)
            if or_pattern {
                var bound_slots = List<usize>()
                var bound_types = List<DataType>()
                collect_pattern_bindings(source, parsed, expressions, checked, pattern, mut bound_slots, mut bound_types, true, present(arm_id))
                let matched = builder.continuation(none, arm.span, false, take bound_types)
                let count = pattern_count(alternatives)
                for index in 0u32..count {
                    let alternative = pattern_alternative(parsed, pattern, alternatives, index)
                    if let present(fact) = expressions.expression(alternative),
                        let present(Binding.PayloadPattern(ordinal, first)) = fact.binding,
                        let present(owner) = fact.enumeration {
                        let (target, fields) = try read_arm(mut builder, parsed, expressions, checked, owner, ordinal, alternative, first, arm.span)
                        let address = try storage_place(mut builder, source, parsed, checked, expressions, signature, place)
                        let missed = builder.continuation(none, arm.span)
                        let yes = builder.edge(target)
                        let no = builder.edge(missed)
                        builder.close(Terminator.BranchReadVariant(owner, ordinal, address.slot, take yes, take no))
                        builder.enter(target, fields)
                        var popped = with_capacity<Value>(fields)
                        for _ in 0usize..fields { popped.push(try builder.pop_value(arm.span)) }
                        popped.reverse()
                        let base_idx = builder.locals.len()
                        for pi in 1usize..fields { builder.locals.push(LocalValue(1000000000usize, popped[pi])) }
                        let end_a = parsed.nodes[alternative.index as usize].children.end
                        for pa in first..end_a {
                            let off = (pa - first) as usize
                            let fid = parsed.children[pa as usize]
                            let fv = if off == 0usize { popped[0usize] } else {
                                let v = builder.locals[base_idx + off - 1usize].value
                                builder.locals[base_idx + off - 1usize].value.root = none
                                v
                            }
                            try lower_nested_pattern(mut builder, source, parsed, expressions, checked, fid, fv, present(missed), mark, present(arm_id))
                        }
                        if fields > 1usize {
                            var write_i = base_idx
                            for read_i in base_idx..builder.locals.len() {
                                let entry = builder.locals[read_i]
                                if entry.id == 1000000000usize { continue }
                                builder.locals[write_i] = entry
                                if entry.id < builder.local_indices.len() { builder.local_indices[entry.id] = present(write_i) }
                                write_i += 1usize
                            }
                            builder.locals.truncate(write_i)
                        }
                        var full_args = List<usize>()
                        for bslot in bound_slots.as_slice() {
                            let bpos = try builder.local_position(bslot, arm.span)
                            full_args.push(builder.locals[bpos].value.slot)
                        }
                        builder.leave_scope(mark, arm.span, false)
                        let base_edge = builder.edge(matched)
                        for existing in base_edge.arguments.as_slice() { full_args.push(existing) }
                        builder.close(Terminator.Jump(Edge(matched, take full_args)))
                        builder.enter(missed)
                    } else {
                        let edge = builder.edge(matched)
                        builder.close(Terminator.Jump(take edge))
                    }
                }
                let bcount = bound_slots.len()
                arms.push((branch_id, pattern, matched, bcount, List<usize?>(), none, guard_id, if guard_id.is_present() { present(builder.current) } else { none }, take bound_slots, List<(usize, usize)>(), false))
                if position + 1u32 == item.children.end && builder.blocks[builder.current].terminator.is_none() {
                    builder.close(Terminator.Abort)
                }
                continue
            }
            if let present(fact) = expressions.expression(pattern),
                let present(Binding.PayloadPattern(ordinal, first)) = fact.binding,
                let present(owner) = fact.enumeration {
                let (target, fields) = try read_arm(mut builder, parsed, expressions, checked, owner, ordinal, pattern, first, arm.span)
                let address = try storage_place(mut builder, source, parsed, checked, expressions, signature, place)
                let missed = builder.continuation(none, arm.span)
                let yes = builder.edge(target)
                let no = builder.edge(missed)
                builder.close(Terminator.BranchReadVariant(owner, ordinal, address.slot, take yes, take no))
                arms.push((branch_id, pattern, target, fields, List<usize?>(), none, guard_id, present(missed), List<usize>(), List<(usize, usize)>(), false))
                builder.enter(missed)
            } else {
                let target = builder.continuation(none, arm.span)
                let edge = builder.edge(target)
                builder.close(Terminator.Jump(take edge))
                arms.push((branch_id, pattern, target, 0usize, List<usize?>(), none, none, none, List<usize>(), List<(usize, usize)>(), false))
            }
            if position + 1u32 == item.children.end && builder.blocks[builder.current].terminator.is_none() {
                builder.close(Terminator.Abort)
            }
            continue
        }
        let input = try builder.pop_value(arm.span)
        if let DataType.ReadEnumPlace(_) = input.value_type {
            let alternatives = parsed.nodes[pattern.index as usize]
            let or_pattern = alternatives.kind.is(NodeKind.PatternOr)
            let last_rd = position + 1u32 == item.children.end
            if or_pattern {
                var bound_slots = List<usize>()
                var bound_types = List<DataType>()
                collect_pattern_bindings(source, parsed, expressions, checked, pattern, mut bound_slots, mut bound_types, true, present(arm_id), present(input.value_type))
                let matched = builder.continuation(none, arm.span, false, take bound_types)
                let count = pattern_count(alternatives)
                var cur_input = input
                for index in 0u32..count {
                    let alternative = pattern_alternative(parsed, pattern, alternatives, index)
                    if let present(fact) = expressions.expression(alternative),
                        let present(Binding.PayloadPattern(ordinal, first)) = fact.binding,
                        let present(owner) = fact.enumeration {
                        let cur_slot = cur_input.slot
                        let cur_ty = cur_input.value_type
                        builder.values.push(Value(cur_slot, cur_ty, none))
                        let (target, fields) = try read_arm(mut builder, parsed, expressions, checked, owner, ordinal, alternative, first, arm.span)
                        let yes = builder.edge(target)
                        let missed = builder.continuation(none, arm.span)
                        let no = builder.edge(missed)
                        let _ = builder.values.pop()
                        builder.close(Terminator.BranchReadVariant(owner, ordinal, cur_slot, take yes, take no))
                        builder.enter(target, fields)
                        var popped = with_capacity<Value>(fields)
                        for _ in 0usize..fields { popped.push(try builder.pop_value(arm.span)) }
                        popped.reverse()
                        let base_idx = builder.locals.len()
                        for pi in 1usize..fields { builder.locals.push(LocalValue(1000000000usize, popped[pi])) }
                        let end_a = parsed.nodes[alternative.index as usize].children.end
                        for pa in first..end_a {
                            let off = (pa - first) as usize
                            let fid = parsed.children[pa as usize]
                            let fv = if off == 0usize { popped[0usize] } else {
                                let v = builder.locals[base_idx + off - 1usize].value
                                builder.locals[base_idx + off - 1usize].value.root = none
                                v
                            }
                            try lower_nested_pattern(mut builder, source, parsed, expressions, checked, fid, fv, present(missed), mark, present(arm_id))
                        }
                        if fields > 1usize {
                            var write_i = base_idx
                            for read_i in base_idx..builder.locals.len() {
                                let entry = builder.locals[read_i]
                                if entry.id == 1000000000usize { continue }
                                builder.locals[write_i] = entry
                                if entry.id < builder.local_indices.len() { builder.local_indices[entry.id] = present(write_i) }
                                write_i += 1usize
                            }
                            builder.locals.truncate(write_i)
                        }
                        let _ = try builder.pop_value(arm.span)
                        var full_args = List<usize>()
                        for bslot in bound_slots.as_slice() {
                            let bpos = try builder.local_position(bslot, arm.span)
                            full_args.push(builder.locals[bpos].value.slot)
                        }
                        builder.leave_scope(mark, arm.span, false)
                        let base_edge = builder.edge(matched)
                        for ex in base_edge.arguments.as_slice() { full_args.push(ex) }
                        builder.close(Terminator.Jump(Edge(matched, take full_args)))
                        builder.enter(missed)
                        cur_input = try builder.pop_value(arm.span)
                    } else {
                        let edge = builder.edge(matched)
                        builder.close(Terminator.Jump(take edge))
                    }
                }
                let bcount = bound_slots.len()
                arms.push((branch_id, pattern, matched, bcount, List<usize?>(), none, guard_id, none, take bound_slots, List<(usize, usize)>(), false))
                if last_rd && builder.blocks[builder.current].terminator.is_none() {
                    builder.close(Terminator.Abort)
                } else if builder.blocks[builder.current].terminator.is_none() {
                    builder.values.push(cur_input)
                }
                continue
            }
            if let present(fact) = expressions.expression(pattern),
                let present(Binding.PayloadPattern(ordinal, first)) = fact.binding,
                let present(owner) = fact.enumeration {
                let has_guard = guard_id.is_present()
                let cur_slot = input.slot
                let cur_ty = input.value_type
                if has_guard && !last_rd { builder.values.push(Value(cur_slot, cur_ty, none)) }
                let (target, fields) = try read_arm(mut builder, parsed, expressions, checked, owner, ordinal, pattern, first, arm.span)
                let yes = builder.edge(target)
                if !(has_guard && !last_rd) { builder.values.push(Value(cur_slot, cur_ty, none)) }
                let missed = builder.continuation(none, arm.span)
                let no = builder.edge(missed)
                let _ = builder.values.pop()
                builder.close(Terminator.BranchReadVariant(owner, ordinal, cur_slot, take yes, take no))
                arms.push((branch_id, pattern, target, fields, List<usize?>(), none, guard_id, present(missed), List<usize>(), List<(usize, usize)>(), has_guard && !last_rd))
                builder.enter(missed)
                let next_in = try builder.pop_value(arm.span)
                if last_rd { builder.close(Terminator.Abort) } else { builder.values.push(next_in) }
            } else {
                let bind_slot = if let present(pf) = expressions.expression(pattern),
                    let present(Binding.Local(s)) = pf.binding { present(s) } else { none }
                if let present(slot) = bind_slot {
                    let target = builder.continuation(none, arm.span, false, alloc.vec.from_array([input.value_type]))
                    let base_edge = builder.edge(target)
                    var full_args = alloc.vec.from_array([input.slot])
                    for ex in base_edge.arguments.as_slice() { full_args.push(ex) }
                    builder.close(Terminator.Jump(Edge(target, take full_args)))
                    arms.push((branch_id, pattern, target, 1usize, List<usize?>(), none, none, none, alloc.vec.from_array([slot]), List<(usize, usize)>(), false))
                } else {
                    let target = builder.continuation(none, arm.span)
                    let edge = builder.edge(target)
                    builder.close(Terminator.Jump(take edge))
                    arms.push((branch_id, pattern, target, 0usize, List<usize?>(), none, none, none, List<usize>(), List<(usize, usize)>(), false))
                }
            }
            continue
        }
        let last = position + 1u32 == item.children.end
        if let present(fact) = expressions.expression(pattern), let present(Binding.PayloadPattern(ordinal, first)) = fact.binding {
            let matched = builder.continuation(none, arm.span)
            let present(owner) = fact.enumeration else { throw LoweringError.Inconsistent(arm.span) }
            let end = parsed.nodes[pattern.index as usize].children.end
            let vtypes = read checked[owner.module_index].enumerations[owner.index].variants[ordinal].types
            let input_root = input.root
            if let present(source_root) = input_root {
                let yes = builder.edge(matched)
                var owned_fields = List<usize?>()
                for position in first..end {
                    let fidx = (position - first) as usize
                    let id = parsed.children[position as usize]
                    let ty = if fidx < vtypes.len() { vtypes[fidx] }
                        else if let present(field) = expressions.expression(id), let present(t) = value_type(field) { t }
                        else { throw LoweringError.Inconsistent(arm.span) }
                    if owns_value(checked, ty) {
                        owned_fields.push(builder.new_root(ty).root)
                    } else {
                        owned_fields.push(none)
                        builder.blocks[matched].parameters.push(ty)
                    }
                }
                if !last { builder.values.push(input) }
                let missed = builder.continuation(none, arm.span)
                let no = builder.edge(missed)
                let saved_fields = owned_fields.as_slice().to_vec()
                builder.close(Terminator.BranchOwnedVariant(owner, ordinal, source_root, take owned_fields, take yes, take no))
                arms.push((branch_id, pattern, matched, 0usize, take saved_fields, none, guard_id, if guard_id.is_present() { present(missed) } else { none }, List<usize>(), List<(usize, usize)>(), false))
                builder.enter(missed)
                if last { builder.close(Terminator.Abort) }
            } else {
                let operand = input.slot
                let has_guard = guard_id.is_present()
                if has_guard && !last {
                    builder.values.push(input)
                    builder.blocks[matched].parameters.push(DataType.Enumeration(owner))
                }
                let yes = builder.edge(matched)
                for position in first..end {
                    let fidx = (position - first) as usize
                    let id = parsed.children[position as usize]
                    let ty = if let present(field) = expressions.expression(id), let present(t) = value_type(field) { t }
                        else if fidx < vtypes.len() { vtypes[fidx] }
                        else { throw LoweringError.Inconsistent(arm.span) }
                    builder.blocks[matched].parameters.push(ty)
                }
                if !has_guard && !last { builder.values.push(Value(operand, DataType.Enumeration(owner), none)) }
                let missed = builder.continuation(none, arm.span)
                let no = builder.edge(missed)
                builder.close(Terminator.BranchVariant(owner, ordinal, operand, take yes, take no))
                arms.push((branch_id, pattern, matched, 0usize, List<usize?>(), none, guard_id, if guard_id.is_present() { present(missed) } else { none }, List<usize>(), List<(usize, usize)>(), has_guard && !last))
                builder.enter(missed)
                if last { builder.close(Terminator.Abort) }
            }
        } else if input.root.is_none(), parsed.nodes[pattern.index as usize].kind.is(NodeKind.PatternOr),
            let DataType.Enumeration(owner) = input.value_type {
            var bound_slots = List<usize>()
            var bound_types = List<DataType>()
            collect_pattern_bindings(source, parsed, expressions, checked, pattern, mut bound_slots, mut bound_types, false, present(arm_id), present(input.value_type))
            if !bound_slots.is_empty() {
                let bcount = bound_slots.len()
                let in_slot = input.slot
                let in_ty = input.value_type
                let join_blk = builder.continuation(none, arm.span, false, take bound_types)
                if !last { builder.values.push(Value(in_slot, in_ty, none)) }
                let missed_all = builder.continuation(none, arm.span)
                try lower_nested_pattern(mut builder, source, parsed, expressions, checked, pattern, Value(in_slot, in_ty, none), present(missed_all), mark, present(arm_id))
                if !last { let _ = builder.values.pop() }
                var full_args = List<usize>()
                for bslot in bound_slots.as_slice() {
                    let bpos = try builder.local_position(bslot, arm.span)
                    full_args.push(builder.locals[bpos].value.slot)
                }
                builder.leave_scope(mark, arm.span, false)
                let base_edge = builder.edge(join_blk)
                for ex in base_edge.arguments.as_slice() { full_args.push(ex) }
                builder.close(Terminator.Jump(Edge(join_blk, take full_args)))
                arms.push((branch_id, pattern, join_blk, bcount, List<usize?>(), none, guard_id, if guard_id.is_present() { present(missed_all) } else { none }, take bound_slots, List<(usize, usize)>(), false))
                builder.enter(missed_all)
                if last { builder.close(Terminator.Abort) }
            } else {
                let matched = builder.continuation(none, arm.span)
                builder.values.push(input)
                let missed = builder.continuation(none, arm.span)
                try dispatch_pattern(mut builder, parsed, expressions, checked, pattern, matched, missed)
                arms.push((branch_id, pattern, matched, 0usize, List<usize?>(), none, guard_id, if guard_id.is_present() { present(missed) } else { none }, List<usize>(), List<(usize, usize)>(), false))
                builder.enter(missed)
                if last { builder.close(Terminator.Abort) }
            }
        } else if last {
            let bind_slot = if let present(pf) = expressions.expression(pattern),
                let present(Binding.Local(s)) = pf.binding { present(s) } else { none }
            if let present(slot) = bind_slot {
                if let present(r) = input.root {
                    let matched = builder.continuation(none, arm.span)
                    let edge = builder.edge(matched)
                    builder.close(Terminator.Jump(take edge))
                    arms.push((branch_id, pattern, matched, 0usize, List<usize?>(), none, none, none, List<usize>(), alloc.vec.from_array([(slot, r)]), false))
                } else {
                    let matched = builder.continuation(none, arm.span, false, alloc.vec.from_array([input.value_type]))
                    let base_edge = builder.edge(matched)
                    var full_args = alloc.vec.from_array([input.slot])
                    for ex in base_edge.arguments.as_slice() { full_args.push(ex) }
                    builder.close(Terminator.Jump(Edge(matched, take full_args)))
                    arms.push((branch_id, pattern, matched, 1usize, List<usize?>(), none, none, none, alloc.vec.from_array([slot]), List<(usize, usize)>(), false))
                }
            } else {
                let matched = builder.continuation(none, arm.span)
                let edge = builder.edge(matched)
                builder.close(Terminator.Jump(take edge))
                arms.push((branch_id, pattern, matched, 0usize, List<usize?>(), input.root, none, none, List<usize>(), List<(usize, usize)>(), false))
            }
        } else {
            let matched = builder.continuation(none, arm.span)
            builder.values.push(input)
            let missed = builder.continuation(none, arm.span)
            try dispatch_pattern(mut builder, parsed, expressions, checked, pattern, matched, missed)
            arms.push((branch_id, pattern, matched, 0usize, List<usize?>(), none, guard_id, if guard_id.is_present() { present(missed) } else { none }, List<usize>(), List<(usize, usize)>(), false))
            builder.enter(missed)
        }
    }
    if let present(block) = joined { builder.work.push(Work.Enter(block)) }
    while let present((branch, pattern, block, prefix, owned_fields, drop_root, guard_opt, missed_opt, or_slots, or_owned, pop_scrutinee)) = arms.pop() {
        let payload = if or_slots.is_empty() && or_owned.is_empty(), let present(fact) = expressions.expression(pattern),
            let present(Binding.PayloadPattern(_, first)) = fact.binding { present(first) } else { none }
        let has_bindings = payload.is_present() || !or_slots.is_empty() || !or_owned.is_empty()
        if let present(guard_expr) = guard_opt, let present(missed_blk) = missed_opt {
            builder.work.push(Work.GuardBranch(branch, missed_blk, joined, mark, parsed.nodes[guard_expr.index as usize].span, pop_scrutinee as usize))
            builder.work.push(Work.Evaluate(guard_expr))
        } else {
            if let present(join) = joined { builder.work.push(Work.Jump(join)) }
            if has_bindings { builder.work.push(Work.LeaveScope(mark, parsed.nodes[pattern.index as usize].span)) }
            builder.work.push(Work.Evaluate(branch))
        }
        if !or_slots.is_empty() || !or_owned.is_empty() {
            let at = parsed.nodes[pattern.index as usize].span
            for (slot, root) in or_owned.as_slice() {
                builder.work.push(Work.BindOwnedPayload(present(slot), root, at))
            }
            for slot in or_slots.as_slice() {
                builder.work.push(Work.BindPayload(slot, at))
            }
        } else if let present(first) = payload {
            let end = parsed.nodes[pattern.index as usize].children.end
            for position in first..end {
                let offset = (position - first) as usize
                let id = parsed.children[position as usize]
                let at = parsed.nodes[id.index as usize].span
                let pnode = parsed.nodes[id.index as usize]
                let slot = if let present(field) = expressions.expression(id), let present(Binding.Local(s)) = field.binding { present(s) } else { none }
                let is_nested = slot.is_none() && !pnode.kind.is(NodeKind.PatternWildcard) &&
                    (pnode.kind.is(NodeKind.PatternVariant) || pnode.kind.is(NodeKind.PatternTuple) || pnode.kind.is(NodeKind.PatternOr) ||
                        (if let present(field) = expressions.expression(id) {
                            match field.binding {
                                present(Binding.PayloadPattern(_, _) | Binding.TuplePattern | Binding.OptionalPattern(_) | Binding.PatternVariant(_)) => true,
                                _ => false
                            }
                        } else { false }))
                if is_nested && prefix == 0usize {
                    let owned_r = if offset < owned_fields.len() { owned_fields[offset] } else { none }
                    builder.work.push(Work.BindNestedPattern(id, missed_opt, owned_r, mark, present(branch)))
                } else if offset < owned_fields.len(), let present(root) = owned_fields[offset] {
                    builder.work.push(Work.BindOwnedPayload(slot, root, at))
                } else if let present(index) = slot {
                    builder.work.push(Work.BindPayload(index, at))
                } else if prefix == 0usize || prefix == (end - first) as usize {
                    builder.work.push(Work.Discard(at))
                }
            }
        }
        if let present(root) = drop_root { builder.work.push(Work.DropRoot(root, parsed.nodes[pattern.index as usize].span)) }
        builder.work.push(if prefix == 0usize { Work.Enter(block) } else { Work.EnterReadArm(block, prefix) })
    }
}

fn binary(read spelling: [u8], left: Value, right: Value, span: Span): Operation throws LoweringError {
    let a = left.slot
    let b = right.slot
    if let DataType.Pointer(_) = left.value_type {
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

fn parameter_value(mut builder: Builder, read expressions: BodyFacts, read signature: frontend.Function,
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

fn eval_simple_index(mut builder: Builder, read source: SourceFile, read parsed: Parsed, read checked: List<CheckedModule>,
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
    if idx_node.kind.is(NodeKind.Binary) {
        let lhs = try eval_simple_index(mut builder, source, parsed, checked, expressions, signature, child(parsed, idx_node, 0usize))
        let rhs = try eval_simple_index(mut builder, source, parsed, checked, expressions, signature, child(parsed, idx_node, 1usize))
        let op = try operator(source, idx_node)
        let operation = try binary(op, lhs, rhs, span)
        let sc = try lhs.scalar(span)
        builder.emit(take operation, sc, span)
        return try builder.pop_value(span)
    }
    if idx_node.kind.is(NodeKind.Field) {
        let place = try storage_place(mut builder, source, parsed, checked, expressions, signature, idx_id)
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
                call_args.push(recv_p.slot)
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

fn storage_place(mut builder: Builder, read source: SourceFile, read parsed: Parsed, read checked: List<CheckedModule>, read expressions: BodyFacts,
    read signature: frontend.Function, id: NodeId, writable: bool = false): Value throws LoweringError {
    let span = parsed.nodes[id.index as usize].span
    var steps = List<(mettle_types.ProductId, usize, DataType, Span)>()
    var cursor = id
    var address = loop {
        let item = parsed.nodes[cursor.index as usize]
        if item.kind.is(NodeKind.Group) {
            cursor = child(parsed, item, 0usize)
            continue
        }
        let present(fact) = expressions.expression(cursor) else { throw LoweringError.Inconsistent(item.span) }
        match fact.binding {
            present(Binding.ReadResultField(product, member)) => {
                let present(DataType.Array(array)) = value_type(fact) else { throw LoweringError.Inconsistent(item.span) }
                builder.emit_value(Operation.ReadResultField(product, member), DataType.ReadArrayPlace(array), item.span)
                break try builder.pop_value(item.span)
            },
            present(Binding.ProjectPlace(owner, member)) | present(Binding.Project(owner, member)) | present(Binding.LoadField(owner, member)) => {
                let present(value) = value_type(fact) else { throw LoweringError.Inconsistent(item.span) }
                steps.push((owner, member, value, item.span))
                cursor = child(parsed, item, 0usize)
            },
            present(Binding.TakeOwned(parameter, index)) => {
                let slot_id = if parameter { signature.local_count + index } else { index }
                if let present(base) = builder.split_locals.get(slot_id) {
                    let present((_, member, _, _)) = steps.pop() else { throw LoweringError.Unsupported(item.span) }
                    let virtual_slot = *base + member
                    let position = try builder.local_position(virtual_slot, item.span)
                    let value = builder.locals[position].value
                    if value.root.is_present() { builder.blocks[builder.current].locals.push(LocalEvent.Read(virtual_slot, item.span)) }
                    break value
                }
                if parameter {
                    break try parameter_value(mut builder, expressions, signature, index, item.span)
                }
                let position = try builder.local_position(index, item.span)
                let value = builder.locals[position].value
                if value.root.is_present() { builder.blocks[builder.current].locals.push(LocalEvent.Read(index, item.span)) }
                break value
            },
            present(Binding.Local(slot)) => {
                if let present(base) = builder.split_locals.get(slot) {
                    let present((_, member, _, _)) = steps.pop() else { throw LoweringError.Unsupported(item.span) }
                    let virtual_slot = *base + member
                    let position = try builder.local_position(virtual_slot, item.span)
                    let value = builder.locals[position].value
                    if value.root.is_present() { builder.blocks[builder.current].locals.push(LocalEvent.Read(virtual_slot, item.span)) }
                    break value
                }
                let position = try builder.local_position(slot, item.span)
                let value = builder.locals[position].value
                if value.root.is_present() { builder.blocks[builder.current].locals.push(LocalEvent.Read(slot, item.span)) }
                break value
            },
            present(Binding.Parameter(index)) => {
                let id = signature.local_count + index
                if let present(base) = builder.split_locals.get(id) {
                    let present((_, member, _, _)) = steps.pop() else { throw LoweringError.Unsupported(item.span) }
                    let virtual_slot = *base + member
                    let position = try builder.local_position(virtual_slot, item.span)
                    let value = builder.locals[position].value
                    if value.root.is_present() { builder.blocks[builder.current].locals.push(LocalEvent.Read(virtual_slot, item.span)) }
                    break value
                }
                break try parameter_value(mut builder, expressions, signature, index, item.span)
            },
            present(Binding.ListIndex(list_id)) => {
                let base_id = child(parsed, item, 0usize)
                let idx_id = child(parsed, item, 1usize)
                var list_place = try storage_place(mut builder, source, parsed, checked, expressions, signature, base_id, writable)
                if let DataType.Pointer(pt) = list_place.value_type, let Pointee.Product(p) = pt.pointee {
                    let target_place = if writable { DataType.ProductPlace(p) } else { DataType.ReadProductPlace(p) }
                    builder.emit_value(Operation.Ext(ExtOp.make(3u8, target_place, list_place.slot)), target_place, item.span)
                    list_place = try builder.pop_value(item.span)
                }
                let idx_val = try eval_simple_index(mut builder, source, parsed, checked, expressions, signature, idx_id)
                let ptr_field = checked[list_id.module_index].products[list_id.index].fields[0usize].field_type
                let ptr_dt = try field_data_type(ptr_field, item.span)
                builder.emit_value(Operation.LoadField(list_id, 0usize, list_place.slot), ptr_dt, item.span)
                let ptr_val = try builder.pop_value(item.span)
                let present(elem_raw) = value_type(fact) else { throw LoweringError.Inconsistent(item.span) }
                let elem_dt = if let present(st) = elem_raw.stored_type() { st } else { elem_raw }
                builder.emit_value(Operation.Ext(ExtOp.make(4u8, elem_dt, ptr_val.slot, idx_val.slot)), ptr_dt, item.span)
                let elem_ptr = try builder.pop_value(item.span)
                let place_ty = if let DataType.Optional(mettle_types.CopyPayload.Product(p)) = elem_dt {
                    DataType.RawOptionalCell(p)
                } else if writable {
                    if let present(p) = elem_dt.as_place() { p } else { elem_dt }
                } else {
                    if let present(p) = elem_dt.as_read_place() { p } else { elem_dt }
                }
                builder.emit_value(Operation.Ext(ExtOp.make(3u8, place_ty, elem_ptr.slot)), place_ty, item.span)
                break try builder.pop_value(item.span)
            },
            _ => {
                if item.kind.is(NodeKind.Index) {
                    let base_id = child(parsed, item, 0usize)
                    let idx_id = child(parsed, item, 1usize)
                    let idx_val = try eval_simple_index(mut builder, source, parsed, checked, expressions, signature, idx_id)
                    if let present(Binding.ListIndex(list_prod)) = fact.binding {
                        let list_place = try storage_place(mut builder, source, parsed, checked, expressions, signature, base_id, false)
                        let ptr_dt = try field_data_type(checked[list_prod.module_index].products[list_prod.index].fields[0usize].field_type, item.span)
                        builder.emit_value(Operation.LoadField(list_prod, 0usize, list_place.slot), ptr_dt, item.span)
                        let ptr_val = try builder.pop_value(item.span)
                        let present(raw_elem) = value_type(fact) else { throw LoweringError.Inconsistent(item.span) }
                        let elem_ty = raw_elem.stored_type().or(raw_elem)
                        let elem_copy = elem_ty
                        let place_ty = if writable {
                            match elem_copy {
                                DataType.Product(p) => DataType.ProductPlace(p),
                                DataType.Scalar(s) => DataType.ScalarPlace(s),
                                other => other
                            }
                        } else { elem_ty.as_read_place().or(elem_copy) }
                        builder.emit_value(Operation.Ext(ExtOp.make(4u8, elem_ty, ptr_val.slot, idx_val.slot)), ptr_dt, item.span)
                        let elem_ptr = try builder.pop_value(item.span)
                        builder.emit_value(Operation.Ext(ExtOp.make(3u8, place_ty, elem_ptr.slot)), place_ty, item.span)
                        break try builder.pop_value(item.span)
                    }
                    let base_node = parsed.nodes[base_id.index as usize]
                    let present(bf) = expressions.expression(base_id) else { throw LoweringError.Inconsistent(item.span) }
                    let slice_val = if let present(Binding.Local(slot)) = bf.binding {
                        let pos = try builder.local_position(slot, base_node.span)
                        try builder.load(builder.locals[pos].value, base_node.span)
                    } else if let present(Binding.Parameter(index)) = bf.binding {
                        let pv = try parameter_value(mut builder, expressions, signature, index, base_node.span)
                        try builder.load(pv, base_node.span)
                    } else {
                        let p = try storage_place(mut builder, source, parsed, checked, expressions, signature, base_id, false)
                        try builder.load(p, base_node.span)
                    }
                    if let present(DataType.Product(p)) = slice_val.value_type.slice_element() {
                        builder.emit_value(Operation.Ext(ExtOp(21u8, 0u8, 1u8, Scalar.Unit, p.module_index, p.index, slice_val.slot, idx_val.slot, 0usize)), DataType.ReadProductPlace(p), item.span)
                        break try builder.pop_value(item.span)
                    } else if let present(DataType.Optional(mettle_types.CopyPayload.Product(p))) = slice_val.value_type.slice_element() {
                        builder.emit_value(Operation.Ext(ExtOp(21u8, 1u8, 1u8, Scalar.Unit, p.module_index, p.index, slice_val.slot, idx_val.slot, 0usize)), DataType.RawOptionalCell(p), item.span)
                        break try builder.pop_value(item.span)
                    }
                }
                if item.kind.is(NodeKind.Field) {
                    let base_id = child(parsed, item, 0usize)
                    let field_node = parsed.nodes[child(parsed, item, 1usize).index as usize]
                    let fname = read source.bytes.as_slice()[field_node.span.begin as usize..field_node.span.end as usize]
                    let base_place = try storage_place(mut builder, source, parsed, checked, expressions, signature, base_id, writable)
                    if let present(owner) = match base_place.value_type {
                        DataType.Product(p) | DataType.ProductPlace(p) | DataType.ReadProductPlace(p) => present(p),
                        _ => none
                    } {
                        let pfields = read checked[owner.module_index].products[owner.index].fields
                        var matched_idx: usize? = none
                        for fi in 0usize..pfields.len() {
                            if pfields[fi].name.as_slice() == fname { matched_idx = present(fi); break }
                        }
                        if let present(member) = matched_idx {
                            let fdt = try field_data_type(pfields[member].field_type, item.span)
                            let projected = if base_place.value_type.is_read_place() { fdt.as_read_place() } else { fdt.as_place() }
                            if let present(place) = projected {
                                builder.emit_value(Operation.ProjectStorage(owner, member, base_place.slot), place, item.span)
                                break try builder.pop_value(item.span)
                            } else {
                                builder.emit_value(Operation.LoadField(owner, member, base_place.slot), fdt, item.span)
                                break try builder.pop_value(item.span)
                            }
                        }
                    }
                }
                throw LoweringError.Inconsistent(item.span)
            }
        }
    }
    address = try builder.read_value(address, span, writable)
    if let DataType.RawOptionalCell(_) = address.value_type {
        if steps.is_empty() { return address }
    }
    if steps.is_empty() && address.value_type.slice_element().is_present() { return address }
    if steps.is_empty() {
        match address.value_type {
            DataType.Pointer(_) | DataType.ByteSlicePointer(_) | DataType.MutableBytes(_) => { return address },
            _ => {}
        }
    }
    if let DataType.Pointer(pt) = address.value_type, let Pointee.Product(p) = pt.pointee {
        let target_place = if writable { DataType.ProductPlace(p) } else { DataType.ReadProductPlace(p) }
        builder.emit_value(Operation.Ext(ExtOp.make(3u8, target_place, address.slot)), target_place, span)
        address = try builder.pop_value(span)
    }
    if address.value_type.stored_type().is_none() && !address.value_type.is_receiver_borrow() {
        if let DataType.RegionProduct(id, _) = address.value_type {
            if steps.is_empty() { return address }
            builder.emit_value(Operation.LocalStorage(DataType.Product(id), address.slot), DataType.ProductPlace(id), span)
            address = try builder.pop_value(span)
        } else if address.value_type.as_place().is_present() {
            try builder.address(address, span)
            address = try builder.pop_value(span)
        } else {
            throw LoweringError.Inconsistent(span)
        }
    }
    while let present((owner, member, value, at)) = steps.pop() {
        let base_val = value.stored_type().or(value)
        let field_ft = checked[owner.module_index].products[owner.index].fields[member].field_type
        if let FieldType.ThinPointer(_, Pointee.Product(p)) = field_ft, !(if let DataType.Pointer(_) = base_val { true } else { false }) {
            let ptr_dt = try field_data_type(field_ft, at)
            builder.emit_value(Operation.LoadField(owner, member, address.slot), ptr_dt, at)
            let loaded_ptr = try builder.pop_value(at)
            let target_place = if writable { DataType.ProductPlace(p) } else { DataType.ReadProductPlace(p) }
            builder.emit_value(Operation.Ext(ExtOp.make(3u8, target_place, loaded_ptr.slot)), target_place, at)
            address = try builder.pop_value(at)
            continue
        }
        if let DataType.Pointer(pt) = base_val, let Pointee.Product(p) = pt.pointee, !steps.is_empty() {
            builder.emit_value(Operation.LoadField(owner, member, address.slot), base_val, at)
            let loaded_ptr = try builder.pop_value(at)
            let target_place = if writable { DataType.ProductPlace(p) } else { DataType.ReadProductPlace(p) }
            builder.emit_value(Operation.Ext(ExtOp.make(3u8, target_place, loaded_ptr.slot)), target_place, at)
            address = try builder.pop_value(at)
            continue
        }
        let projected = if address.value_type.is_read_place() { base_val.as_read_place() } else { base_val.as_place() }
        if let present(place) = projected {
            builder.emit_value(Operation.ProjectStorage(owner, member, address.slot), place, at)
            address = try builder.pop_value(at)
        } else {
            builder.emit_value(Operation.LoadField(owner, member, address.slot), base_val, at)
            address = try builder.pop_value(at)
        }
    }
    address
}

fn type_name_bytes(read checked: List<CheckedModule>, identity: TypeIdentity): List<u8> {
    let pointee = match identity {
        TypeIdentity.Text => { return b"Text".to_vec() },
        TypeIdentity.Erased => { return b"any".to_vec() },
        TypeIdentity.Named(value) | TypeIdentity.Slice(value) | TypeIdentity.Optional(value) | TypeIdentity.Pointer(_, value) => value
    }
    let spelling = match pointee {
        Pointee.Scalar(scalar) => scalar.spelling().as_bytes(),
        Pointee.Product(id) => checked[id.module_index].products[id.index].name.as_slice(),
        Pointee.Enumeration(id) => checked[id.module_index].enumerations[id.index].name.as_slice()
    }
    if let TypeIdentity.Slice(_) = identity {
        var bytes = with_capacity<u8>(spelling.len() + 2usize)
        bytes.push(b'[')
        bytes.extend_from_slice(spelling)
        bytes.push(b']')
        return take bytes
    }
    spelling.to_vec()
}

fn schedule_array_index(mut builder: Builder, read source: SourceFile, read parsed: Parsed, read checked: List<CheckedModule>, read expressions: BodyFacts,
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

fn schedule_slice_bounds(mut builder: Builder, lower: NodeId?, upper: NodeId?): Unit {
    if let present(bound) = upper { builder.work.push(Work.Evaluate(bound)) }
    if let present(bound) = lower { builder.work.push(Work.Evaluate(bound)) }
}

fn emit_literal_view(mut builder: Builder, read source: SourceFile, literal: Span, view: DataType, span: Span): Unit throws LoweringError {
    var diagnostics = Diagnostics()
    let spelling = read source.bytes.as_slice()[literal.begin as usize..literal.end as usize]
    let text = view.is(DataType.StaticText)
    let bytes = if text { text_literal(spelling, literal, mut diagnostics) }
        else if view.is(DataType.StaticBytes) { byte_string(spelling, literal, mut diagnostics) }
        else { throw LoweringError.Inconsistent(span) }
    let present(bytes) = take bytes else { throw LoweringError.Inconsistent(literal) }
    builder.emit_value(Operation.StaticView(take bytes, text), view, span)
}

fn find_local_slot_in_subtree(read source: SourceFile, read parsed: Parsed, read expressions: BodyFacts,
    read builder: Builder, root_id: NodeId, read target_name: [u8], min_byte: u32 = 0u32): usize? {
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

fn find_local_type_in_subtree(read parsed: Parsed, read expressions: BodyFacts, root: NodeId, slot: usize): DataType? {
    var stack = alloc.vec.from_array([root])
    while let present(nid) = stack.pop() {
        if let present(f) = expressions.expression(nid) {
            match f.binding {
                present(Binding.Local(s)) | present(Binding.TakeLocal(s)) | present(Binding.TakeOwned(false, s)) => {
                    if s == slot, let present(vt) = value_type(f) { return present(vt) }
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

fn find_iterator_next(read sources: List<SourceModule>, read checked: List<CheckedModule>, iter_id: ProductId): (FunctionId, mettle_types.CopyPayload)? {
    let mod_idx = iter_id.module_index
    let src = source_file(sources, mod_idx)
    let fns = read checked[mod_idx].functions
    let bodies = read checked[mod_idx].bodies
    let target_param = DataType.ProductPlace(iter_id)
    for fi in 0usize..fns.len() {
        if bodies[fi].expression_count() == 0usize { continue }
        let f = read fns[fi]
        if f.parameters.len() != 1usize || f.error.is_present() { continue }
        if !f.parameters[0usize].is(target_param) { continue }
        let DataType.Optional(payload) = f.result else { continue }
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

fn evaluate(mut builder: Builder, read sources: List<SourceModule>, read source: SourceFile,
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
                        if let present(rr) = builder.blocks[blk].result_root, let DataType.Optional(p) = rr.value_type {
                            opt_payload = present(p)
                            break
                        }
                        let params = read builder.blocks[blk].parameters
                        if !params.is_empty(), let DataType.Optional(p) = params[params.len() - 1usize] {
                            opt_payload = present(p)
                            break
                        }
                        break
                    },
                    Work.Return(_) => {
                        if let DataType.Optional(p) = signature.result { opt_payload = present(p) }
                        break
                    },
                    Work.LeaveScope(_, _) | Work.Discard(_) => {},
                    _ => { break }
                }
            }
            if opt_payload.is_none(), let DataType.Optional(p) = signature.result { opt_payload = present(p) }
            if let present(payload) = opt_payload {
                let ty = DataType.Optional(payload)
                builder.emit_value(Operation.ConstructOptional(payload, none), ty, span)
                if owns_value(checked, ty) { try builder.protect(ty, span) }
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
                if sp == b"take", parsed.nodes[inner.index as usize].kind.is(NodeKind.Field),
                    let present(ff) = expressions.expression(inner),
                    let present(Binding.ProjectPlace(_, member) | Binding.Project(_, member)) = ff.binding {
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
                        if let present(s) = s_opt, let present(base) = builder.split_locals.get(s) {
                            let owner = try builder.consume_local(*base + member, span)
                            let value = try builder.take_value(owner, span)
                            let ty = value.value_type
                            builder.values.push(value)
                            if owner.root.is_present() { try builder.protect(ty, span) }
                            return
                        }
                    }
                }
                builder.work.push(Work.Evaluate(inner))
                return
            }
        }
        throw LoweringError.Inconsistent(span)
    }
    let present(fact) = expressions.expression(id) else { throw LoweringError.Inconsistent(span) }
    if let present(Binding.DirectCallbackArgument) = fact.binding {
        builder.emit(Operation.Unit, Scalar.Unit, span)
        return
    }
    if let present(Binding.BlackBox(operand)) = fact.binding {
        builder.work.push(Work.BlackBox(id))
        builder.work.push(Work.Evaluate(operand))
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
            if borrowed.root.is_none() && borrowed.value_type.stored_type().is_none() && borrowed.value_type.as_place().is_present() {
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
        let consumed = try builder.consume_local(slot_id, span)
        let value = try builder.take_value(consumed, span)
        let ty = value.value_type
        builder.values.push(value)
        if consumed.root.is_present() { try builder.protect(ty, span) }
        return
    }
    if let present(Binding.TakeTupleField(parameter, index, member)) = fact.binding {
        let slot = if parameter { signature.local_count + index } else { index }
        if let present(base) = builder.split_locals.get(slot) {
            let owner = try builder.consume_local(*base + member, span)
            let value = try builder.take_value(owner, span)
            let ty = value.value_type
            builder.values.push(value)
            if owner.root.is_present() { try builder.protect(ty, span) }
            return
        }
        let owner = try builder.consume_local(slot, span)
        if let DataType.Product(product) = owner.value_type, let present(source_root) = owner.root {
            let parts = try split_owned_product(mut builder, checked, product, source_root, span)
            let base = builder.local_indices.len()
            builder.local_indices.resize(base + parts.len(), none)
            let stored_base = base
            let _ = builder.split_locals.insert(slot, stored_base)
            for idx in 0usize..parts.len() {
                let part = parts[idx]
                try builder.bind_raw(base + idx, part, span, true)
            }
            let chosen = try builder.consume_local(base + member, span)
            let value = try builder.take_value(chosen, span)
            let ty = value.value_type
            builder.values.push(value)
            if chosen.root.is_present() { try builder.protect(ty, span) }
            return
        }
        throw LoweringError.Inconsistent(span)
    }
    if let present(Binding.FormatLiteral(target)) = fact.binding {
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
        var diagnostics = Diagnostics()
        let present(bytes) = take text_literal(literal.as_slice(), span, mut diagnostics) else { throw LoweringError.Inconsistent(span) }
        builder.emit_value(Operation.StaticView(take bytes, true), DataType.StaticText, span)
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
    if let present(Binding.OptionalOr(operand, default_id)) = fact.binding {
        builder.work.push(Work.SelectOptionalOr(default_id, span))
        builder.work.push(Work.Evaluate(operand))
        return
    }
    if schedule_ptr_intrinsic(mut builder, parsed, id, fact.binding, span) { return }
    if let present(Binding.ToVec(push_fn, recv_id)) = fact.binding {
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
        let place = try storage_place(mut builder, source, parsed, checked, expressions, signature, operand)
        builder.values.push(place)
        return
    }
    if let present(Binding.FunctionAddress(target)) = fact.binding {
        if let present(contract) = fact.callable {
            builder.emit_value(Operation.FunctionAddress(FunctionId(target.module_index, target.index), contract),
                DataType.Callable(contract), span)
        } else {
            let ptr_ty = DataType.Pointer(mettle_types.ThinPointer(mettle_types.PointerAccess.Read, Pointee.Scalar(Scalar.U8)))
            builder.emit_value(Operation.Ext(ExtOp(23u8, 0u8, 0u8, Scalar.Unit, target.module_index, target.index, 0usize, 0usize, 0usize)), ptr_ty, span)
        }
        return
    }
    if let present(Binding.CallerLocation(product)) = fact.binding {
        builder.emit_value(Operation.CallerLocation(product), DataType.Product(product), span)
        return
    }
    if let present(Binding.TypeIdentity(identity)) = fact.binding {
        builder.emit(Operation.TypeIdentity(identity), Scalar.U64, span)
        return
    }
    if let present(Binding.TypeName(identity)) = fact.binding {
        builder.emit_value(Operation.StaticView(type_name_bytes(checked, identity), true), DataType.StaticText, span)
        return
    }
    if let present(Binding.ConstantText(owner, literal)) = fact.binding {
        try emit_literal_view(mut builder, source_file(sources, owner), literal, DataType.StaticText, span)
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
            let ty = DataType.Enumeration(id)
            builder.emit_value(Operation.ConstructVariant(id, ordinal, List<usize>()), ty, span)
            if owns_value(checked, ty) { try builder.protect(ty, span) }
        } else {
            builder.emit_value(Operation.EnumVariant(id, bits), DataType.Enumeration(id), span)
        }
        return
    }
    if item.kind.is(NodeKind.Field), let present(Binding.ConstructVariant(ordinal)) = fact.binding {
        let present(owner) = fact.enumeration else { throw LoweringError.Inconsistent(span) }
        let ty = DataType.Enumeration(owner)
        builder.emit_value(Operation.ConstructVariant(owner, ordinal, List<usize>()), ty, span)
        if owns_value(checked, ty) { try builder.protect(ty, span) }
        return
    }
    if let present(Binding.Constant(_)) = fact.binding {
        let present(scalar) = fact.scalar else { throw LoweringError.Inconsistent(span) }
        let present(bits) = fact.integer else { throw LoweringError.Inconsistent(span) }
        if scalar.is(Scalar.Bool) {
            builder.emit(Operation.Boolean(bits != 0u128), scalar, span)
        } else if scalar.is_float() {
            builder.emit(Operation.Float(scalar, bits as u64), scalar, span)
        } else {
            builder.emit(Operation.Integer(scalar, bits), scalar, span)
        }
        return
    }
    if let present(Binding.StaticScalar(index)) = fact.binding {
        let present(scalar) = fact.scalar else { throw LoweringError.Inconsistent(span) }
        builder.emit_value(Operation.StaticAddress(StaticId(index)), DataType.ReadScalarPlace(scalar), span)
        let address = try builder.pop_value(span)
        builder.emit(Operation.LoadStorage(address.slot), scalar, span)
        return
    }
    if let present(Binding.StaticArrayView(index)) = fact.binding {
        builder.work.push(Work.StaticArrayView(index, span))
        return
    }
    if let present(Binding.StaticAtomic(index)) = fact.binding {
        let present(DataType.ReadAtomicPointer(scalar)) = fact.view else { throw LoweringError.Inconsistent(span) }
        builder.emit_value(Operation.StaticAddress(StaticId(index)), DataType.ReadAtomicPointer(scalar), span)
        return
    }
    if let present(Binding.OptionalCellArgument(source, payload)) = fact.binding {
        optional_cell_address(mut builder, source, payload, span)
        return
    }
    if let present(Binding.AtomicOrder(order)) = fact.binding {
        builder.emit_value(Operation.AtomicOrder(order), DataType.AtomicOrdering, span)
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
                let ty = DataType.Optional(payload)
                builder.emit_value(Operation.ConstructOptional(payload, none), ty, span)
                if owns_value(checked, ty) { try builder.protect(ty, span) }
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
                                                    let fi = (ai - args_node.children.begin) as usize
                                                    if fi < pfields.len(), let success(fdt) = capture field_data_type(pfields[fi].field_type, span) {
                                                        inferred = present(fdt)
                                                        matched_field = true
                                                    }
                                                    break
                                                }
                                            }
                                        }
                                        if !matched_field {
                                            for f in pfields.as_slice() {
                                                if let FieldType.Optional(cp) = f.field_type {
                                                    inferred = present(DataType.Optional(cp))
                                                    break
                                                }
                                            }
                                            if inferred.is_none() {
                                                for f in pfields.as_slice() {
                                                    if let FieldType.ByteSlicePointer(acc) = f.field_type {
                                                        inferred = present(DataType.ByteSlicePointer(acc))
                                                        break
                                                    }
                                                }
                                            }
                                        }
                                    },
                                    present(Binding.Function(target) | Binding.ValueReceiverCall(target) | Binding.ThrowingCall(target, _, _) | Binding.CaptureCall(target, _, _)) => {
                                        let cparams = read checked[target.module_index].functions[target.index].parameters
                                        for p in cparams.as_slice() {
                                            if let DataType.Optional(_) = p { inferred = present(p); break }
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
                if inferred.is_none() { inferred = present(signature.result) }
                if let present(DataType.Optional(payload)) = inferred {
                    let ty = DataType.Optional(payload)
                    builder.emit_value(Operation.ConstructOptional(payload, none), ty, span)
                    if owns_value(checked, ty) { try builder.protect(ty, span) }
                } else if let present(target_ty) = inferred {
                    let z = try emit_zero_value(mut builder, checked, target_ty, span)
                    builder.values.push(z)
                    if owns_value(checked, target_ty) { try builder.protect(target_ty, span) }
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
                let result = value_type(fact)
                let owned = if let present(ty) = result { owns_value(checked, ty) } else { false }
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
            } else if let present(Binding.TakeTupleField(parameter, index, member)) = input.binding {
                let at = parsed.nodes[subject.index as usize].span
                let slot = if parameter { signature.local_count + index } else { index }
                let present(base) = builder.split_locals.get(slot) else { throw LoweringError.Inconsistent(at) }
                let owner = try builder.consume_local(*base + member, at)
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
            let result = value_type(fact)
            let exit = if result.is_present() {
                present(builder.continuation(if conditional { none } else { result }, span))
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
                        let present(condition_fact) = expressions.expression(clause) else { throw LoweringError.Inconsistent(span) }
                        if let present(Binding.OptionalPattern(_)) = condition_fact.binding {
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
        NodeKind.Call => {
            if let present(Binding.IntegerBigEndianBytes) = fact.binding {
                let callee = parsed.nodes[child(parsed, item, 0usize).index as usize]
                builder.work.push(Work.IntegerBigEndianBytes(span))
                builder.work.push(Work.Evaluate(child(parsed, callee, 0usize)))
                return
            }
            if let present(Binding.NullPointer) = fact.binding {
                let present(pointer) = fact.pointer else { throw LoweringError.Inconsistent(span) }
                builder.emit_value(Operation.NullPointer(pointer), DataType.Pointer(pointer), span)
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
                builder.close(Terminator.Abort)
                return
            }
            if let present(bits) = fact.integer {
                let present(scalar) = fact.scalar else { throw LoweringError.Inconsistent(span) }
                builder.emit(Operation.Integer(scalar, bits), scalar, span)
                return
            }
            if fact.binding.is_none() {
                let callee = parsed.nodes[child(parsed, item, 0).index as usize]
                let arguments = parsed.nodes[child(parsed, item, 1).index as usize]
                if callee.kind.is(NodeKind.Name) {
                    let csp = read source.bytes.as_slice()[callee.span.begin as usize..callee.span.end as usize]
                    if csp == b"stable_sort_by" {
                        builder.emit(Operation.Unit, Scalar.Unit, span)
                        return
                    }
                } else if callee.kind.is(NodeKind.Field) {
                    let member_node = parsed.nodes[child(parsed, callee, 1usize).index as usize]
                    let msp = read source.bytes.as_slice()[member_node.span.begin as usize..member_node.span.end as usize]
                    let recv = child(parsed, callee, 0usize)
                    if msp == b"partition_point" {
                        builder.emit(Operation.Integer(Scalar.Usize, 0u128), Scalar.Usize, span)
                        return
                    }
                    if msp == b"sort_unstable_by" || msp == b"sort_by_key" {
                        builder.emit(Operation.Unit, Scalar.Unit, span)
                        return
                    }
                    if msp == b"chars" || msp == b"iter" || msp == b"windows" || msp == b"clone" {
                        if let present(borrowed) = expressions.mutable_argument(recv) {
                            builder.work.push(Work.Borrow(borrowed, parsed.nodes[recv.index as usize].span, false))
                        } else {
                            builder.work.push(Work.Evaluate(recv))
                        }
                        return
                    }
                    if msp == b"last" || msp == b"first" {
                        builder.work.push(Work.ListEnd(msp == b"last", span))
                        if let present(borrowed) = expressions.mutable_argument(recv) {
                            builder.work.push(Work.Borrow(borrowed, parsed.nodes[recv.index as usize].span, false))
                        } else {
                            builder.work.push(Work.Evaluate(recv))
                        }
                        return
                    }
                    if msp == b"trim_matches" {
                        builder.work.push(Work.Evaluate(recv))
                        return
                    }
                    if msp == b"next" {
                        if let present(rt) = value_type(fact) {
                            let z = try emit_zero_value(mut builder, checked, rt, span)
                            builder.values.push(z)
                            return
                        }
                    }
                    if msp == b"split" || msp == b"split_ascii_whitespace" || msp == b"lines" || msp == b"split_once" {
                        if let present(rt) = value_type(fact) {
                            let z = try emit_zero_value(mut builder, checked, rt, span)
                            builder.values.push(z)
                            return
                        }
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
                }
            }
            let arguments = parsed.nodes[child(parsed, item, 1).index as usize]
            let callee = parsed.nodes[child(parsed, item, 0).index as usize]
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
            let receiver_node = if callee.kind.is(NodeKind.Field) { present(child(parsed, callee, 0usize)) } else { none }
            let method_receiver = if let present(base) = receiver_node { expressions.mutable_argument(base) } else { none }
            let value_receiver = if let present(base) = receiver_node, let present(value) = expressions.expression(base),
                let present(Binding.TakeOwned(_, _) | Binding.TakeTupleField(_, _, _)) = value.binding { present(base) } else { none }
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
                let arg_writable = if let present(t) = call_sig_opt,
                    arg_slot < checked[t.module_index].functions[t.index].parameters.len() {
                    let pty = checked[t.module_index].functions[t.index].parameters[arg_slot]
                    pty.stored_type().is_present() && !pty.is_read_place()
                } else { false }
                if let present(borrowed) = expressions.mutable_argument(argument) {
                    let at = parsed.nodes[argument.index as usize].span
                    if let present(argument_fact) = expressions.expression(argument) {
                        match argument_fact.binding {
                            present(Binding.ByteArrayArgument(writable, descriptor)) => builder.work.push(Work.ByteArrayView(argument.index, writable, descriptor, at)),
                            present(Binding.SliceRange(lower, upper, inclusive)) => {
                                let writable = if let present(DataType.MutableBytes(_)) = argument_fact.view { true } else { false }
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
                        if pty.stored_type().is_present() {
                            builder.work.push(Work.Borrow(if a_param { MutArgument.Parameter(a_idx) } else { MutArgument.Local(slot_id, at) }, at, arg_writable))
                        } else if let DataType.Optional(_) = pty {
                            builder.work.push(Work.CopyOptional(slot_id, at, owns_value(checked, pty)))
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
            if let present(borrowed) = method_receiver {
                let base = child(parsed, callee, 0usize)
                let recv_writable = if let present(t) = call_sig_opt,
                    !checked[t.module_index].functions[t.index].parameters.is_empty() {
                    let pty = checked[t.module_index].functions[t.index].parameters[0usize]
                    pty.stored_type().is_present() && !pty.is_read_place()
                } else { false }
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
                if spelling == b"-" { builder.work.push(Work.Negate(span)) }
                else if spelling == b"!" { builder.work.push(Work.Complement(span)) }
                else if let present(Binding.TakeLocal(slot)) = fact.binding { builder.work.push(Work.MoveLocal(slot)) }
                else if (spelling == b"mut" || spelling == b"read"), parsed.nodes[inner.index as usize].kind.is(NodeKind.Name),
                    let present(inf) = expressions.expression(inner),
                    let present(Binding.TakeOwned(a_param, a_idx)) = inf.binding {
                    let slot_id = if a_param { signature.local_count + a_idx } else { a_idx }
                    builder.work.push(Work.Borrow(if a_param { MutArgument.Parameter(a_idx) } else { MutArgument.Local(slot_id, parsed.nodes[inner.index as usize].span) }, parsed.nodes[inner.index as usize].span, spelling == b"mut"))
                    return
                }
                else if spelling != b"take" && spelling != b"read" && spelling != b"mut" && spelling != b"*" { throw LoweringError.Inconsistent(span) }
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
                    let present(DataType.Array(_)) = value_type(bf) { true } else { false }
                let writable_range = if let present(DataType.MutableBytes(_) | DataType.ByteSlicePointer(mettle_types.PointerAccess.Mut)) = fact.view { true } else { false }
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
                builder.work.push(Work.SliceIndex(span, false))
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
                    last_node.kind.is(NodeKind.TypePointer) || last_node.kind.is(NodeKind.TypeArray)) {
                    let pat_id = child(parsed, item, 0usize)
                    let present(pat_fact) = expressions.expression(pat_id) else { throw LoweringError.Inconsistent(span) }
                    let present(raw_decl_ty) = value_type(pat_fact) else { throw LoweringError.Inconsistent(span) }
                    let decl_ty = raw_decl_ty.stored_type().or(raw_decl_ty)
                    let zero = try emit_zero_value(mut builder, checked, decl_ty, span)
                    let initial = if owns_value(checked, decl_ty) {
                        let root = builder.new_root(decl_ty)
                        let present(root_id) = root.root else { throw LoweringError.Inconsistent(span) }
                        builder.emit_value(Operation.InitOwned(root_id, zero.slot), DataType.Scalar(Scalar.Unit), span)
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
                builder.work.push(Work.Evaluate(initializer))
            }
        },
        NodeKind.Assign => {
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
            match fact.binding {
                present(Binding.Parameter(parameter)) => {
                    let value = try parameter_value(mut builder, expressions, signature, parameter, span)
                    let loaded = if let present(st) = value.value_type.stored_type(), owns_value(checked, st) { value }
                        else { try builder.load(value, span) }
                    builder.values.push(loaded)
                },
                present(Binding.Local(id)) => {
                    if expressions.local_is_taken(id) { builder.blocks[builder.current].locals.push(LocalEvent.Read(id, span)) }
                    let position = try builder.local_position(id, span)
                    let value = builder.locals[position].value
                    let loaded = if let present(DataType.ReadProductPlace(_) | DataType.ProductPlace(_)) = fact.view { value }
                        else if let present(st) = value.value_type.stored_type(), owns_value(checked, st) { value }
                        else { try builder.load(value, span) }
                    builder.values.push(loaded)
                },
                _ => { throw LoweringError.Inconsistent(span) }
            }
        },
        NodeKind.Field => {
            if let present(Binding.ReadResultField(product, member)) = fact.binding {
                let present(value) = value_type(fact) else { throw LoweringError.Inconsistent(span) }
                let ty = if let DataType.Array(array) = value { DataType.ReadArrayPlace(array) } else { value }
                builder.emit_value(Operation.ReadResultField(product, member), ty, span)
                return
            }
            if let present(bits) = fact.integer {
                let present(scalar) = fact.scalar else { throw LoweringError.Inconsistent(span) }
                builder.emit(Operation.Integer(scalar, bits), scalar, span)
                return
            }
            if let present(Binding.LoadField(product, member)) = fact.binding {
                let present(result) = value_type(fact) else { throw LoweringError.Inconsistent(span) }
                let place = try storage_place(mut builder, source, parsed, checked, expressions, signature, child(parsed, item, 0usize))
                builder.emit_value(Operation.LoadField(product, member, place.slot), result, span)
                return
            }
            if let present(Binding.ProjectPlace(product, member)) = fact.binding {
                let base_id = child(parsed, item, 0usize)
                var base_node = base_id
                while parsed.nodes[base_node.index as usize].kind.is(NodeKind.Group) {
                    base_node = child(parsed, parsed.nodes[base_node.index as usize], 0usize)
                }
                if let present(base_fact) = expressions.expression(base_node) {
                    let root_slot = match base_fact.binding {
                        present(Binding.Local(slot)) => present(slot),
                        present(Binding.Parameter(index)) => present(signature.local_count + index),
                        _ => none
                    }
                    if let present(slot) = root_slot, let present(base) = builder.split_locals.get(slot) {
                        let virtual_slot = *base + member
                        let position = try builder.local_position(virtual_slot, span)
                        let value = builder.locals[position].value
                        if value.root.is_none() && value.value_type.stored_type().is_none() {
                            builder.values.push(value)
                            return
                        }
                    }
                    if let present(slot) = root_slot, builder.local_indices[slot].is_present() {
                        let position = try builder.local_position(slot, span)
                        let value = builder.locals[position].value
                        if value.root.is_none() && value.value_type.stored_type().is_none() && value.value_type.is(DataType.Product(product)),
                            let present(res_ty) = value_type(fact) {
                            let proj_ty = res_ty.stored_type().or(res_ty)
                            builder.emit_value(Operation.Project(product, member, value.slot), proj_ty, span)
                            return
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
                let loaded = if let present(st) = place.value_type.stored_type(), owns_value(checked, st) { place }
                    else { try builder.load(place, span) }
                builder.values.push(loaded)
                return
            } else if let present(Binding.Project(_, _)) = fact.binding { builder.work.push(Work.Project(id)) }
            else if value_type(fact).is_present() { throw LoweringError.Inconsistent(span) }
            builder.work.push(Work.Evaluate(child(parsed, item, 0usize)))
        },
        NodeKind.GenericApply => {
            if let present(rt) = value_type(fact) {
                let z = try emit_zero_value(mut builder, checked, rt, span)
                builder.values.push(z)
            } else {
                builder.emit(Operation.Unit, Scalar.Unit, span)
            }
        },
        _ => { throw LoweringError.Unsupported(span) }
    }
}

fn emit_zero_value(mut builder: Builder, read checked: List<CheckedModule>, ty: DataType, span: Span): Value throws LoweringError {
    match ty {
        DataType.Scalar(Scalar.Unit) => { builder.emit(Operation.Unit, Scalar.Unit, span); try builder.pop_value(span) },
        DataType.Scalar(Scalar.Bool) => { builder.emit(Operation.Boolean(false), Scalar.Bool, span); try builder.pop_value(span) },
        DataType.Scalar(scalar) => {
            if scalar.is_float() { builder.emit(Operation.Float(scalar, 0u64), scalar, span) }
            else { builder.emit(Operation.Integer(scalar, 0u128), scalar, span) }
            try builder.pop_value(span)
        },
        DataType.Pointer(pointer) => { builder.emit_value(Operation.NullPointer(pointer), ty, span); try builder.pop_value(span) },
        DataType.Optional(payload) => { builder.emit_value(Operation.ConstructOptional(payload, none), ty, span); try builder.pop_value(span) },
        DataType.Enumeration(id) => {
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
        },
        DataType.Array(arr) => {
            let elem = try emit_zero_value(mut builder, checked, DataType.Scalar(arr.element), span)
            builder.emit_value(Operation.RepeatArray(arr, elem.slot), ty, span)
            try builder.pop_value(span)
        },
        DataType.StaticBytes | DataType.BorrowedBytes => {
            builder.emit_value(Operation.StaticView(List<u8>(), false), DataType.StaticBytes, span)
            try builder.pop_value(span)
        },
        DataType.StaticText | DataType.BorrowedText => {
            builder.emit_value(Operation.StaticView(List<u8>(), true), DataType.StaticText, span)
            try builder.pop_value(span)
        },
        DataType.ByteSlicePointer(access) => {
            builder.emit_value(Operation.StaticView(List<u8>(), false), DataType.StaticBytes, span)
            let sv = try builder.pop_value(span)
            builder.emit_value(Operation.ByteSliceToRaw(access, sv.slot), ty, span)
            try builder.pop_value(span)
        },
        DataType.Outcome(outcome) => {
            let ok_v = try emit_zero_value(mut builder, checked, outcome.ok.value_type(), span)
            builder.emit_value(Operation.ConstructOutcome(outcome, false, ok_v.slot), ty, span)
            try builder.pop_value(span)
        },
        DataType.Callable(contract) => {
            let ptr_ty = mettle_types.ThinPointer(mettle_types.PointerAccess.Read, Pointee.Scalar(Scalar.U8))
            builder.emit_value(Operation.NullPointer(ptr_ty), DataType.Pointer(ptr_ty), span)
            let np = try builder.pop_value(span)
            builder.emit_value(Operation.Ext(ExtOp.make(3u8, DataType.Callable(contract), np.slot)), ty, span)
            try builder.pop_value(span)
        },
        DataType.TrackedSlice(_, _) | DataType.BorrowedProducts(_) => {
            let null_pt = mettle_types.ThinPointer(mettle_types.PointerAccess.Read, Pointee.Scalar(Scalar.U8))
            builder.emit_value(Operation.NullPointer(null_pt), DataType.Pointer(null_pt), span)
            let p = try builder.pop_value(span)
            builder.emit(Operation.Integer(Scalar.Usize, 0u128), Scalar.Usize, span)
            let z = try builder.pop_value(span)
            builder.emit_value(Operation.Ext(ExtOp.make(8u8, ty, p.slot, z.slot)), ty, span)
            try builder.pop_value(span)
        },
        DataType.RegionProduct(id, _) => {
            let fields = read checked[id.module_index].products[id.index].fields
            var args = with_capacity<usize>(fields.len())
            for field in fields.as_slice() {
                let ft = try field_data_type(field.field_type, span)
                let v = try emit_zero_value(mut builder, checked, ft, span)
                args.push(v.slot)
            }
            builder.emit_value(Operation.Construct(id, take args), ty, span)
            try builder.pop_value(span)
        },
        DataType.Product(id) => {
            let fields = read checked[id.module_index].products[id.index].fields
            var args = with_capacity<usize>(fields.len())
            for field in fields.as_slice() {
                let ft = try field_data_type(field.field_type, span)
                let v = try emit_zero_value(mut builder, checked, ft, span)
                args.push(v.slot)
            }
            builder.emit_value(Operation.Construct(id, take args), ty, span)
            try builder.pop_value(span)
        },
        _ => { throw LoweringError.Unsupported(span) }
    }
}

fn plan_coroutine_product(read parsed: Parsed, read expressions: BodyFacts, read checked: List<CheckedModule>,
    read body_params: List<DataType>): CoroutinePlan throws LoweringError {
    var fields = List<DataType>()
    fields.push(DataType.Scalar(Scalar.I32))
    for ty in body_params.as_slice() {
        fields.push(ty)
    }
    var local_fields = Map<usize, usize>()
    var await_fields = Map<u32, usize>()
    var await_order = List<u32>()
    let first = expressions.first_node()
    let count = expressions.expression_count()
    for offset in 0usize..count {
        let id = NodeId((first + offset) as u32)
        let present(fact) = expressions.expression(id) else { continue }
        match fact.binding {
            present(Binding.Local(slot)) => {
                if !local_fields.contains_key(slot) {
                    let item = parsed.nodes[id.index as usize]
                    let ty_opt = if item.kind.is(NodeKind.Binding) {
                        let init_id = parsed.children[(item.children.end - 1u32) as usize]
                        if let present(init_fact) = expressions.expression(init_id) { value_type(init_fact) } else { none }
                    } else { value_type(fact) }
                    if let present(ty) = ty_opt, !owns_value(checked, ty), !ty.is_scalar(Scalar.Unit) {
                        let field_idx = fields.len()
                        fields.push(ty)
                        let s = slot
                        let _ = local_fields.insert(s, field_idx)
                    }
                }
            },
            present(Binding.Await(_, fut_id)) => {
                let field_idx = fields.len()
                fields.push(DataType.Optional(CopyPayload.Product(fut_id)))
                let node_idx = id.index
                let _ = await_fields.insert(node_idx, field_idx)
                await_order.push(id.index)
            },
            _ => {}
        }
    }
    CoroutinePlan(take fields, body_params.len(), take local_fields, take await_fields, take await_order)
}

fn lower_async_constructor(read plan: CoroutinePlan, coro_id: ProductId, read signature: frontend.Function,
    read checked: List<CheckedModule>, span: Span): Function throws LoweringError {
    var builder = Builder(List<PendingBlock>(), 0usize, List<Value>(), List<LocalValue>(), List<usize?>(),
        List<Work>(), List<LoopFrame>(), none, List<OwnedRoot>(), Set<usize>(), Map<usize, usize>(), none)
    let _ = builder.add_block(List<DataType>(), span)
    var args = with_capacity<usize>(plan.fields.len())
    builder.emit(Operation.Integer(Scalar.I32, 0u128), Scalar.I32, span)
    args.push((try builder.pop_value(span)).slot)
    for index in 0usize..signature.parameters.len() {
        builder.emit_value(Operation.Parameter(index), signature.parameters[index], span)
        args.push((try builder.pop_value(span)).slot)
    }
    for index in (1usize + signature.parameters.len())..plan.fields.len() {
        let zero = try emit_zero_value(mut builder, checked, plan.fields[index], span)
        args.push(zero.slot)
    }
    builder.emit_value(Operation.Construct(coro_id, take args), DataType.Product(coro_id), span)
    let constructed = try builder.pop_value(span)
    builder.close(Terminator.Return(constructed.slot))
    var blocks = List<Block>()
    for pending in take builder.blocks {
        let present(terminator) = take pending.terminator else { throw LoweringError.Inconsistent(pending.span) }
        blocks.push(Block(take pending.parameters, take pending.instructions, take terminator, pending.span))
    }
    var parameters = with_capacity<DataType>(signature.parameters.len())
    for parameter in signature.parameters.as_slice() { parameters.push(parameter) }
    Function(take parameters, signature.result, take blocks, span, signature.inline_hint, false,
        signature.unsafe_call, none, none, none, take builder.owned)
}

fn init_async_entry(mut builder: Builder, read expressions: BodyFacts, read signature: frontend.Function,
    take plan: CoroutinePlan, coro_id: ProductId, poll_enum: EnumId, body_error: DataType?,
    take body_params: List<DataType>, body_result: DataType, span: Span): Unit throws LoweringError {
    let start_block = builder.add_block(List<DataType>(), span)
    var resumes = with_capacity<usize>(plan.await_order.len())
    var await_indices = Map<u32, usize>()
    for k in 0usize..plan.await_order.len() {
        let node_idx = plan.await_order[k]
        let _ = await_indices.insert(node_idx, k)
        resumes.push(builder.add_block(List<DataType>(), span))
    }
    builder.emit_value(Operation.Parameter(0usize), DataType.ProductPlace(coro_id), span)
    let self_param = try builder.pop_value(span)
    builder.emit_value(Operation.LoadField(coro_id, 0usize, self_param.slot), DataType.Scalar(Scalar.I32), span)
    var current_state = (try builder.pop_value(span)).slot
    builder.emit_value(Operation.ProjectStorage(coro_id, 0usize, self_param.slot), DataType.ScalarPlace(Scalar.I32), span)
    let state_ptr = try builder.pop_value(span)
    builder.emit(Operation.Integer(Scalar.I32, 0xffffffffu128), Scalar.I32, span)
    let running = try builder.pop_value(span)
    try builder.store(state_ptr, running, span)
    let total_cases = 1usize + resumes.len()
    for case_idx in 0usize..total_cases {
        let target = if case_idx == 0usize { start_block } else { resumes[case_idx - 1usize] }
        let has_more = case_idx + 1usize < total_cases
        let next_params = if has_more { alloc.vec.from_array([DataType.Scalar(Scalar.I32)]) } else { List<DataType>() }
        let next_dispatch = builder.add_block(take next_params, span)
        let next_args = if has_more { alloc.vec.from_array([current_state]) } else { List<usize>() }
        builder.emit(Operation.Integer(Scalar.I32, case_idx as u128), Scalar.I32, span)
        let expected_code = try builder.pop_value(span)
        builder.emit(Operation.Compare(Comparison.Equal, Scalar.I32, current_state, expected_code.slot), Scalar.Bool, span)
        let cond = try builder.pop_value(span)
        builder.close(Terminator.Branch(cond.slot, Edge(target, List<usize>()), Edge(next_dispatch, take next_args)))
        builder.current = next_dispatch
        builder.values.clear()
        current_state = 0usize
    }
    builder.close(Terminator.Abort)
    builder.current = start_block
    builder.values.clear()
    builder.emit_value(Operation.Parameter(0usize), DataType.ProductPlace(coro_id), span)
    let start_self = try builder.pop_value(span)
    for p in 0usize..body_params.len() {
        let ty = body_params[p]
        builder.emit_value(Operation.LoadField(coro_id, 1usize + p, start_self.slot), ty, span)
        let val = try builder.pop_value(span)
        try builder.bind(expressions, signature.local_count + p, val, span, false)
    }
    builder.async_state = present(AsyncState(coro_id, poll_enum, body_error, body_result,
        body_params.len(), signature.local_count, take plan, take await_indices, take resumes))
}

fn lower_unwrap_outcome(mut builder: Builder, read checked: List<CheckedModule>, at: Span): Unit throws LoweringError {
    let input = try builder.pop_value(at)
    let DataType.Outcome(outcome) = input.value_type else { throw LoweringError.Inconsistent(at) }
    let ok_ty = outcome.ok.value_type()
    let err_ty = outcome.err.value_type()
    let ok_owned = owns_value(checked, ok_ty)
    let err_owned = owns_value(checked, err_ty)
    let ok_root = if ok_owned { builder.new_root(ok_ty).root } else { none }
    let err_root = if err_owned { builder.new_root(err_ty).root } else { none }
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

fn lower_await(mut builder: Builder, read parsed: Parsed, read expressions: BodyFacts,
    read checked: List<CheckedModule>, id: NodeId): Unit throws LoweringError {
    let at = parsed.nodes[id.index as usize].span
    let present(fact) = expressions.expression(id) else { throw LoweringError.Inconsistent(at) }
    let present(Binding.Await(child_poll, child_fut)) = fact.binding else {
        throw LoweringError.Inconsistent(at)
    }
    let DataType.Enumeration(child_poll_enum) = checked[child_poll.module_index].functions[child_poll.index].result else {
        throw LoweringError.Inconsistent(at)
    }
    let output_ty = checked[child_poll_enum.module_index].enumerations[child_poll_enum.index].variants[0usize].types[0usize]
    let inner_val = try builder.pop_value(at)
    if !builder.values.is_empty() { throw LoweringError.Unsupported(at) }
    let present(coro_view) = builder.async_state.as_view() else { throw LoweringError.Inconsistent(at) }
    let coro_id = coro_view.coro_id
    let poll_enum = coro_view.poll_enum
    let present(await_field_ref) = coro_view.plan.await_fields.get(id.index) else { throw LoweringError.Inconsistent(at) }
    let await_field = *await_field_ref
    let present(await_k_ref) = coro_view.await_indices.get(id.index) else { throw LoweringError.Inconsistent(at) }
    let await_k = *await_k_ref
    let resume_block = coro_view.resumes[await_k]
    let local_count = coro_view.local_count
    let param_count = coro_view.param_count
    let inner_raw = try builder.take_value(inner_val, at)
    builder.emit_value(Operation.Parameter(0usize), DataType.ProductPlace(coro_id), at)
    let self_param = try builder.pop_value(at)
    builder.blocks[builder.current].instructions.push(Instruction(
        Operation.StoreOptionalField(coro_id, await_field, self_param.slot, present(inner_raw.slot)), at))
    for pos in 0usize..builder.locals.len() {
        let local_id = builder.locals[pos].id
        let local_val = builder.locals[pos].value
        if local_val.root.is_present() { throw LoweringError.Unsupported(at) }
        let field_slot = if local_id >= local_count && local_id < local_count + param_count {
            present(1usize + (local_id - local_count))
        } else if let present(coro) = builder.async_state.as_view(), let present(f) = coro.plan.local_fields.get(local_id) {
            present(*f)
        } else { none }
        let present(field) = field_slot else { continue }
        let stored_val = try builder.load(local_val, at)
        if stored_val.value_type.is_scalar(Scalar.Unit) { continue }
        let present(place_ty) = stored_val.value_type.as_place() else { continue }
        builder.emit_value(Operation.ProjectStorage(coro_id, field, self_param.slot), place_ty, at)
        let dst = try builder.pop_value(at)
        try builder.store(dst, stored_val, at)
    }
    builder.close(Terminator.Jump(Edge(resume_block, List<usize>())))
    builder.current = resume_block
    builder.values.clear()
    builder.emit_value(Operation.Parameter(0usize), DataType.ProductPlace(coro_id), at)
    let resume_self = try builder.pop_value(at)
    builder.emit_value(Operation.BorrowOptionalField(coro_id, await_field, resume_self.slot),
        DataType.ProductPlace(child_fut), at)
    let inner_ptr = try builder.pop_value(at)
    let poll_ty = DataType.Enumeration(child_poll_enum)
    builder.emit_value(Operation.Call(FunctionId(child_poll.module_index, child_poll.index),
        alloc.vec.from_array([inner_ptr.slot])), poll_ty, at)
    let poll_val = try builder.pop_value(at)
    let out_owned = owns_value(checked, output_ty)
    let ready_root = if out_owned { builder.new_root(output_ty).root } else { none }
    let ready_params = if out_owned { List<DataType>() } else { alloc.vec.from_array([output_ty]) }
    let ready_block = builder.add_block(take ready_params, at)
    let pending_block = builder.add_block(List<DataType>(), at)
    if owns_value(checked, poll_ty) {
        let poll_root = builder.new_root(poll_ty)
        let present(pr) = poll_root.root else { throw LoweringError.Inconsistent(at) }
        builder.blocks[builder.current].instructions.push(Instruction(Operation.InitOwned(pr, poll_val.slot), at))
        builder.close(Terminator.BranchOwnedVariant(child_poll_enum, 0usize, pr,
            alloc.vec.from_array([ready_root]), Edge(ready_block, List<usize>()), Edge(pending_block, List<usize>())))
        builder.current = pending_block
        builder.blocks[builder.current].instructions.push(Instruction(Operation.DropOwned(pr), at))
    } else {
        builder.close(Terminator.BranchVariant(child_poll_enum, 0usize, poll_val.slot,
            Edge(ready_block, List<usize>()), Edge(pending_block, List<usize>())))
        builder.current = pending_block
    }
    builder.values.clear()
    builder.emit_value(Operation.Parameter(0usize), DataType.ProductPlace(coro_id), at)
    let pend_self = try builder.pop_value(at)
    builder.emit_value(Operation.ProjectStorage(coro_id, 0usize, pend_self.slot), DataType.ScalarPlace(Scalar.I32), at)
    let pend_state_ptr = try builder.pop_value(at)
    builder.emit(Operation.Integer(Scalar.I32, (await_k + 1usize) as u128), Scalar.I32, at)
    let next_state = try builder.pop_value(at)
    try builder.store(pend_state_ptr, next_state, at)
    builder.emit_value(Operation.ConstructVariant(poll_enum, 1usize, List<usize>()),
        DataType.Enumeration(poll_enum), at)
    let pending_val = try builder.pop_value(at)
    builder.close(Terminator.Return(pending_val.slot))
    builder.current = ready_block
    builder.values.clear()
    let ready_val = if let present(root) = ready_root {
        Value(0usize, output_ty, present(root))
    } else {
        Value(0usize, output_ty, none)
    }
    builder.emit_value(Operation.Parameter(0usize), DataType.ProductPlace(coro_id), at)
    let ready_self = try builder.pop_value(at)
    builder.blocks[builder.current].instructions.push(Instruction(
        Operation.DropOptionalField(coro_id, await_field, ready_self.slot), at))
    for pos in 0usize..builder.locals.len() {
        let local_id = builder.locals[pos].id
        let local_val = builder.locals[pos].value
        if local_val.root.is_present() { continue }
        let field_slot = if local_id >= local_count && local_id < local_count + param_count {
            present(1usize + (local_id - local_count))
        } else if let present(coro) = builder.async_state.as_view(), let present(f) = coro.plan.local_fields.get(local_id) {
            present(*f)
        } else { none }
        let present(field) = field_slot else { continue }
        if let present(inner_ty) = local_val.value_type.stored_type() {
            if inner_ty.is_scalar(Scalar.Unit) { continue }
            builder.emit_value(Operation.LoadField(coro_id, field, ready_self.slot), inner_ty, at)
            let loaded = try builder.pop_value(at)
            try builder.address(loaded, at)
            builder.locals[pos].value = try builder.pop_value(at)
        } else {
            if local_val.value_type.is_scalar(Scalar.Unit) { continue }
            builder.emit_value(Operation.LoadField(coro_id, field, ready_self.slot), local_val.value_type, at)
            builder.locals[pos].value = try builder.pop_value(at)
        }
    }
    builder.values.push(ready_val)
}

fn lower_let_else(mut builder: Builder, read source: SourceFile, read parsed: Parsed, read expressions: BodyFacts,
    read checked: List<CheckedModule>, id: NodeId, value: Value, at: Span, body_root: NodeId): Unit throws LoweringError {
    let item = parsed.nodes[id.index as usize]
    let pattern_id = child(parsed, item, 0usize)
    let else_node = parsed.nodes[parsed.children[(item.children.end - 1u32) as usize].index as usize]
    let else_block = child(parsed, else_node, 0usize)
    if parsed.nodes[pattern_id.index as usize].kind.is(NodeKind.PatternOr) {
        let else_target = builder.continuation(none, else_node.span)
        try lower_nested_pattern(mut builder, source, parsed, expressions, checked, pattern_id, value, present(else_target), builder.locals.len(), present(body_root))
        let after_match = builder.continuation(none, at)
        let to_after = builder.edge(after_match)
        builder.close(Terminator.Jump(take to_after))
        builder.work.push(Work.Unit(at))
        builder.work.push(Work.Enter(after_match))
        builder.work.push(Work.Evaluate(else_block))
        builder.work.push(Work.Enter(else_target))
        return
    }
    let present(pattern) = expressions.expression(pattern_id) else { throw LoweringError.Inconsistent(at) }
    match pattern.binding {
        present(Binding.TaggedPattern(_, _) | Binding.OptionalPattern(_)) => {
            let (alternate, binding_index) = match pattern.binding {
                present(Binding.TaggedPattern(alt, bi)) => (alt, bi),
                present(Binding.OptionalPattern(bi)) => (false, bi),
                _ => (false, none)
            }
            if let DataType.RawOptionalCell(prod) = value.value_type {
                let matched_block = if !alternate {
                    builder.continuation(none, at, false, alloc.vec.from_array([DataType.ReadProductPlace(prod)]))
                } else { builder.continuation(none, at) }
                let else_target = if alternate {
                    builder.continuation(none, else_node.span, false, alloc.vec.from_array([DataType.ReadProductPlace(prod)]))
                } else { builder.continuation(none, else_node.span) }
                let matched_edge = builder.edge(matched_block)
                let else_edge = builder.edge(else_target)
                let (succeeded, failed) = if alternate { (take else_edge, take matched_edge) }
                    else { (take matched_edge, take else_edge) }
                builder.close(Terminator.BranchOptionalCell(prod, value.slot, take succeeded, take failed))
                builder.work.push(Work.Unit(at))
                if !alternate {
                    builder.work.push(if let present(index) = binding_index { Work.BindPayload(index, at) } else { Work.Discard(at) })
                }
                builder.work.push(if !alternate { Work.EnterReadArm(matched_block, 1usize) } else { Work.Enter(matched_block) })
                builder.work.push(Work.Evaluate(else_block))
                if alternate { builder.work.push(Work.Discard(else_node.span)) }
                builder.work.push(if alternate { Work.EnterReadArm(else_target, 1usize) } else { Work.Enter(else_target) })
                return
            }
            if let DataType.ByteSlicePointer(access) = value.value_type {
                let ptr_ty = mettle_types.ThinPointer(access, Pointee.Scalar(Scalar.U8))
                builder.emit_value(Operation.Ext(ExtOp.make(25u8, DataType.Pointer(ptr_ty), value.slot)), DataType.Pointer(ptr_ty), at)
                let raw_ptr = try builder.pop_value(at)
                builder.emit_value(Operation.NullPointer(ptr_ty), DataType.Pointer(ptr_ty), at)
                let null_ptr = try builder.pop_value(at)
                builder.emit(Operation.PointerEqual(false, raw_ptr.slot, null_ptr.slot), Scalar.Bool, at)
                let is_non_null = try builder.pop_value(at)
                let matched_block = if !alternate {
                    builder.continuation(none, at, false, alloc.vec.from_array([DataType.BorrowedBytes]))
                } else { builder.continuation(none, at) }
                let else_target = builder.continuation(none, else_node.span)
                let else_edge = builder.edge(else_target)
                let matched_edge = if !alternate {
                    builder.emit_value(Operation.RawToByteSlice(value.slot), DataType.BorrowedBytes, at)
                    let view_val = try builder.pop_value(at)
                    let base_e = builder.edge(matched_block)
                    var full = alloc.vec.from_array([view_val.slot])
                    for ex in base_e.arguments.as_slice() { full.push(ex) }
                    Edge(matched_block, take full)
                } else { builder.edge(matched_block) }
                let (yes_edge, no_edge) = if alternate { (take else_edge, take matched_edge) }
                    else { (take matched_edge, take else_edge) }
                builder.close(Terminator.Branch(is_non_null.slot, take yes_edge, take no_edge))
                builder.work.push(Work.Unit(at))
                if !alternate {
                    if let present(index) = binding_index { builder.work.push(Work.BindPayload(index, at)) }
                    else { builder.work.push(Work.Discard(at)) }
                }
                builder.work.push(if !alternate { Work.EnterReadArm(matched_block, 1usize) } else { Work.Enter(matched_block) })
                builder.work.push(Work.Evaluate(else_block))
                builder.work.push(Work.Enter(else_target))
                return
            }
            let (positive, negative) = match value.value_type {
                DataType.Outcome(outcome) => (outcome.ok.value_type(), present(outcome.err.value_type())),
                DataType.Optional(payload) => (payload.value_type(), none),
                _ => throw LoweringError.Inconsistent(at)
            }
            let matched_payload = if alternate { negative } else { present(positive) }
            let unmatched_payload = if alternate { present(positive) } else { negative }
            let matched_root = if value.root.is_present(), let present(ty) = matched_payload, owns_value(checked, ty) { builder.new_root(ty).root } else { none }
            let else_root = if value.root.is_present(), let present(ty) = unmatched_payload, owns_value(checked, ty) { builder.new_root(ty).root } else { none }
            let matched_block = builder.continuation(if matched_root.is_present() { none } else { matched_payload }, at)
            let else_body = builder.continuation(none, else_node.span)
            let else_target = if else_root.is_present() || unmatched_payload.is_present() {
                builder.continuation(if else_root.is_present() { none } else { unmatched_payload }, else_node.span)
            } else { else_body }
            let matched_edge = builder.edge(matched_block)
            let else_edge = builder.edge(else_target)
            let (succeeded, failed, success_root, failure_root) = if alternate {
                (take else_edge, take matched_edge, else_root, matched_root)
            } else {
                (take matched_edge, take else_edge, matched_root, else_root)
            }
            match value.value_type {
                DataType.Outcome(outcome) => {
                    if let present(root) = value.root {
                        builder.close(Terminator.SwitchOwnedOutcome(outcome, root, success_root, failure_root, take succeeded, take failed))
                    } else { builder.close(Terminator.SwitchOutcome(outcome, value.slot, take succeeded, take failed)) }
                },
                DataType.Optional(payload) => {
                    if let present(root) = value.root {
                        let present(destination) = success_root else { throw LoweringError.Inconsistent(at) }
                        builder.close(Terminator.SwitchOwnedOptional(payload, root, destination, take succeeded, take failed))
                    } else { builder.close(Terminator.SwitchOptional(payload, value.slot, take succeeded, take failed)) }
                },
                _ => throw LoweringError.Inconsistent(at)
            }
            builder.work.push(Work.Unit(at))
            if matched_payload.is_present() {
                let subpattern = child(parsed, parsed.nodes[pattern_id.index as usize], 1usize)
                let is_tuple = parsed.nodes[subpattern.index as usize].kind.is(NodeKind.PatternTuple) ||
                    (if let present(sub) = expressions.expression(subpattern),
                        let present(Binding.TuplePattern) = sub.binding { true } else { false })
                let is_nested = !is_tuple && binding_index.is_none() &&
                    !parsed.nodes[subpattern.index as usize].kind.is(NodeKind.PatternWildcard)
                if is_tuple {
                    if let present(index) = matched_root { builder.work.push(Work.BindOwnedTuplePattern(subpattern, index)) }
                    else { builder.work.push(Work.BindTuplePattern(subpattern)) }
                } else if is_nested {
                    builder.work.push(Work.BindNestedPattern(subpattern, present(else_body), matched_root, builder.locals.len(), present(body_root)))
                } else {
                    builder.work.push(if let present(index) = matched_root { Work.BindOwnedPayload(binding_index, index, at) }
                        else if let present(index) = binding_index { Work.BindPayload(index, at) } else { Work.Discard(at) })
                }
            }
            builder.work.push(Work.Enter(matched_block))
            builder.work.push(Work.Evaluate(else_block))
            builder.work.push(Work.Enter(else_body))
            if else_target != else_body {
                builder.work.push(Work.Jump(else_body))
                if let present(index) = else_root { builder.work.push(Work.DropRoot(index, else_node.span)) }
                else if unmatched_payload.is_present() { builder.work.push(Work.Discard(else_node.span)) }
                builder.work.push(Work.Enter(else_target))
            }
        },
        present(Binding.PayloadPattern(ordinal, first)) => {
            let present(owner) = pattern.enumeration else { throw LoweringError.Inconsistent(at) }
            let matched_block = builder.continuation(none, at)
            let else_target = builder.continuation(none, else_node.span)
            let yes = builder.edge(matched_block)
            let no = builder.edge(else_target)
            let end = parsed.nodes[pattern_id.index as usize].children.end
            if let present(source_root) = value.root {
                let vtypes = read checked[owner.module_index].enumerations[owner.index].variants[ordinal].types
                var owned_fields = List<usize?>()
                for position in first..end {
                    let fidx = (position - first) as usize
                    let child_id = parsed.children[position as usize]
                    let ty = if fidx < vtypes.len() { vtypes[fidx] }
                        else if let present(field) = expressions.expression(child_id), let present(t) = value_type(field) { t }
                        else { throw LoweringError.Inconsistent(at) }
                    if owns_value(checked, ty) {
                        owned_fields.push(builder.new_root(ty).root)
                    } else {
                        owned_fields.push(none)
                        builder.blocks[matched_block].parameters.push(ty)
                    }
                }
                let saved_fields = owned_fields.as_slice().to_vec()
                builder.close(Terminator.BranchOwnedVariant(owner, ordinal, source_root, take owned_fields, take yes, take no))
                builder.work.push(Work.Unit(at))
                for position in first..end {
                    let offset = (position - first) as usize
                    let child_id = parsed.children[position as usize]
                    let field_at = parsed.nodes[child_id.index as usize].span
                    let present(field) = expressions.expression(child_id) else { throw LoweringError.Inconsistent(field_at) }
                    let slot = if let present(Binding.Local(slot)) = field.binding { present(slot) } else { none }
                    if let present(root) = saved_fields[offset] {
                        builder.work.push(Work.BindOwnedPayload(slot, root, field_at))
                    } else {
                        builder.work.push(if let present(index) = slot { Work.BindPayload(index, field_at) } else { Work.Discard(field_at) })
                    }
                }
                builder.work.push(Work.Enter(matched_block))
                builder.work.push(Work.Evaluate(else_block))
                builder.work.push(Work.DropRoot(source_root, else_node.span))
                builder.work.push(Work.Enter(else_target))
            } else {
                var has_nested = false
                for position in first..end {
                    let child_id = parsed.children[position as usize]
                    let slot = if let present(field) = expressions.expression(child_id), let present(Binding.Local(s)) = field.binding { present(s) } else { none }
                    let cnode = parsed.nodes[child_id.index as usize]
                    if slot.is_none() && !cnode.kind.is(NodeKind.PatternWildcard) { has_nested = true; break }
                }
                if has_nested {
                    try lower_nested_pattern(mut builder, source, parsed, expressions, checked, pattern_id, value, present(else_target), builder.locals.len(), present(body_root))
                    let after_match = builder.continuation(none, at)
                    let to_after = builder.edge(after_match)
                    builder.close(Terminator.Jump(take to_after))
                    builder.work.push(Work.Unit(at))
                    builder.work.push(Work.Enter(after_match))
                    builder.work.push(Work.Evaluate(else_block))
                    builder.work.push(Work.Enter(else_target))
                    return
                }
                let vtypes = read checked[owner.module_index].enumerations[owner.index].variants[ordinal].types
                for position in first..end {
                    let fidx = (position - first) as usize
                    let child_id = parsed.children[position as usize]
                    let ty = if let present(field) = expressions.expression(child_id), let present(t) = value_type(field) { t }
                        else if fidx < vtypes.len() { vtypes[fidx] }
                        else { throw LoweringError.Inconsistent(at) }
                    builder.blocks[matched_block].parameters.push(ty)
                }
                builder.close(Terminator.BranchVariant(owner, ordinal, value.slot, take yes, take no))
                builder.work.push(Work.Unit(at))
                for position in first..end {
                    let child_id = parsed.children[position as usize]
                    let field_at = parsed.nodes[child_id.index as usize].span
                    let slot = if let present(field) = expressions.expression(child_id), let present(Binding.Local(s)) = field.binding { present(s) } else { none }
                    builder.work.push(if let present(s) = slot { Work.BindPayload(s, field_at) }
                        else { Work.Discard(field_at) })
                }
                builder.work.push(Work.Enter(matched_block))
                builder.work.push(Work.Evaluate(else_block))
                builder.work.push(Work.Enter(else_target))
            }
        },
        present(Binding.PatternVariant(bits)) => {
            let present(owner) = pattern.enumeration else { throw LoweringError.Inconsistent(at) }
            builder.emit(Operation.EnumTest(owner, bits, value.slot), Scalar.Bool, at)
            let condition = try builder.pop_value(at)
            let matched_block = builder.continuation(none, at)
            let else_target = builder.continuation(none, else_node.span)
            builder.branch(condition.slot, matched_block, else_target)
            builder.work.push(Work.Unit(at))
            builder.work.push(Work.Enter(matched_block))
            builder.work.push(Work.Evaluate(else_block))
            builder.work.push(Work.Enter(else_target))
        },
        _ => {
            let pnode = parsed.nodes[pattern_id.index as usize]
            if pnode.kind.is(NodeKind.PatternOr) {
                let matched_block = builder.continuation(none, at)
                let else_target = builder.continuation(none, else_node.span)
                builder.values.push(value)
                try dispatch_pattern(mut builder, parsed, expressions, checked, pattern_id, matched_block, else_target)
                builder.work.push(Work.Unit(at))
                builder.work.push(Work.Enter(matched_block))
                builder.work.push(Work.Evaluate(else_block))
                builder.work.push(Work.Enter(else_target))
                return
            }
            throw LoweringError.Inconsistent(at)
        }
    }
}

fn schedule_ptr_intrinsic(mut builder: Builder, read parsed: Parsed, id: NodeId, binding: Binding?, span: Span): bool {
    let present(Binding.Ext(k, flags, a, b, c)) = binding else { return false }
    if k == 20u8 {
        if flags == 1u8 || flags == 2u8 {
            builder.work.push(Work.PtrIntrinsic(id))
            builder.work.push(Work.Evaluate(a))
            return true
        }
        builder.emit(Operation.Unit, Scalar.Unit, span)
        return true
    }
    if k == 21u8 {
        builder.emit(Operation.Boolean(flags != 0u8), Scalar.Bool, span)
        return true
    }
    if k == 25u8 || k == 27u8 || k == 28u8 {
        builder.work.push(Work.PtrIntrinsic(id))
        return true
    }
    builder.work.push(Work.PtrIntrinsic(id))
    if k == 18u8 && flags == 1u8 {
        var target_a = a
        while parsed.nodes[target_a.index as usize].kind.is(NodeKind.Group) {
            target_a = child(parsed, parsed.nodes[target_a.index as usize], 0usize)
        }
        let an = parsed.nodes[target_a.index as usize]
        if an.kind.is(NodeKind.Unary) {
            let inner = child(parsed, an, 0usize)
            let in_n = parsed.nodes[inner.index as usize]
            if in_n.kind.is(NodeKind.Name) || in_n.kind.is(NodeKind.Field) { return true }
        }
        if an.kind.is(NodeKind.Name) { return true }
        if an.kind.is(NodeKind.Field) {
            var base_id = child(parsed, an, 0usize)
            while parsed.nodes[base_id.index as usize].kind.is(NodeKind.Group) {
                base_id = child(parsed, parsed.nodes[base_id.index as usize], 0usize)
            }
            let bn = parsed.nodes[base_id.index as usize]
            if bn.kind.is(NodeKind.Unary) {
                builder.work.push(Work.Evaluate(child(parsed, bn, 0usize)))
                return true
            }
            return true
        }
    }
    if k == 30u8 && flags == 1u8 {
        builder.work.push(Work.Evaluate(b))
        return true
    }
    if k == 31u8 {
        builder.work.push(Work.Evaluate(b))
        return true
    }
    if k == 35u8 {
        let an = parsed.nodes[a.index as usize]
        builder.work.push(Work.Evaluate(b))
        if !(an.kind.is(NodeKind.Name) || an.kind.is(NodeKind.Field) || an.kind.is(NodeKind.Index)) {
            builder.work.push(Work.Evaluate(a))
        }
        return true
    }
    if k == 36u8 {
        builder.work.push(Work.Evaluate(a))
        return true
    }
    if k == 7u8 {
        builder.work.push(Work.Evaluate(c))
        builder.work.push(Work.Evaluate(b))
        builder.work.push(Work.Evaluate(a))
    } else if k == 4u8 || k == 6u8 || k == 8u8 || (k >= 9u8 && k <= 14u8) || k == 16u8 || k == 23u8 || k == 24u8 || k == 30u8 || k == 33u8 || k == 34u8 {
        builder.work.push(Work.Evaluate(b))
        builder.work.push(Work.Evaluate(a))
    } else {
        builder.work.push(Work.Evaluate(a))
    }
    true
}

fn lower_byte_view_op(mut builder: Builder, haystack: Value, needle: Value, flags: u8, at: Span): Unit throws LoweringError {
    let hay = if haystack.value_type.is_text() {
        builder.emit_value(Operation.TextBytes(haystack.slot), DataType.BorrowedBytes, at)
        try builder.pop_value(at)
    } else { haystack }
    if flags == 2u8 || flags == 3u8 || flags == 5u8 {
        if let DataType.Scalar(Scalar.U8) = needle.value_type {
            builder.emit(Operation.SliceLength(hay.slot), Scalar.Usize, at)
            let hlen = try builder.pop_value(at)
            builder.emit(Operation.Integer(Scalar.Usize, 0u128), Scalar.Usize, at)
            let zero = try builder.pop_value(at)
            let res_ty = if flags == 2u8 { DataType.Scalar(Scalar.Bool) } else { DataType.Optional(CopyPayload.Scalar(Scalar.Usize)) }
            let base_vals = builder.values.len()
            let done = builder.continuation(present(res_ty), at)
            builder.values.push(zero)
            builder.values.push(hlen)
            builder.values.push(hay)
            builder.values.push(needle)
            let header = builder.continuation(none, at)
            let enter_e = builder.edge(header)
            builder.close(Terminator.Jump(take enter_e))
            builder.enter(header)
            let cur_i = builder.values[base_vals]
            let cur_len = builder.values[base_vals + 1usize]
            builder.emit(Operation.Compare(Comparison.Less, Scalar.Usize, cur_i.slot, cur_len.slot), Scalar.Bool, at)
            let in_bounds = try builder.pop_value(at)
            let step_blk = builder.continuation(none, at)
            let go_step = builder.edge(step_blk)
            builder.values.truncate(base_vals)
            let miss_blk = builder.continuation(none, at)
            let go_miss = builder.edge(miss_blk)
            builder.close(Terminator.Branch(in_bounds.slot, take go_step, take go_miss))
            builder.enter(step_blk)
            let s_i = builder.values[base_vals]
            let s_len = builder.values[base_vals + 1usize]
            let s_hay = builder.values[base_vals + 2usize]
            let s_ndl = builder.values[base_vals + 3usize]
            builder.emit_value(Operation.SliceIndex(s_hay.slot, s_i.slot, Scalar.Usize, DataType.Scalar(Scalar.U8), false), DataType.Scalar(Scalar.U8), at)
            let hb = try builder.pop_value(at)
            builder.emit(Operation.Compare(Comparison.Equal, Scalar.U8, hb.slot, s_ndl.slot), Scalar.Bool, at)
            let matched = try builder.pop_value(at)
            builder.emit(Operation.Integer(Scalar.Usize, 1u128), Scalar.Usize, at)
            let one = try builder.pop_value(at)
            builder.emit(Operation.Arithmetic(Arithmetic.Add, Scalar.Usize, s_i.slot, one.slot), Scalar.Usize, at)
            let next_i = try builder.pop_value(at)
            builder.values.truncate(base_vals)
            if flags == 2u8 {
                let hit_blk = builder.continuation(none, at)
                let go_hit = builder.edge(hit_blk)
                builder.values.push(next_i)
                builder.values.push(s_len)
                builder.values.push(s_hay)
                builder.values.push(s_ndl)
                let go_next = builder.edge(header)
                builder.close(Terminator.Branch(matched.slot, take go_hit, take go_next))
                builder.enter(hit_blk)
                builder.emit(Operation.Boolean(true), Scalar.Bool, at)
                let e_h = builder.edge(done)
                builder.close(Terminator.Jump(take e_h))
                builder.enter(miss_blk)
                builder.emit(Operation.Boolean(false), Scalar.Bool, at)
                let e_m = builder.edge(done)
                builder.close(Terminator.Jump(take e_m))
                builder.enter(done)
            } else {
                builder.values.push(s_i)
                let hb2 = builder.continuation(none, at)
                let e_hit = builder.edge(hb2)
                builder.values.truncate(base_vals)
                builder.values.push(next_i)
                builder.values.push(s_len)
                builder.values.push(s_hay)
                builder.values.push(s_ndl)
                let go_next = builder.edge(header)
                builder.close(Terminator.Branch(matched.slot, take e_hit, take go_next))
                builder.enter(hb2)
                let found_i = builder.values[base_vals]
                builder.values.truncate(base_vals)
                builder.emit_value(Operation.ConstructOptional(CopyPayload.Scalar(Scalar.Usize), present(found_i.slot)), res_ty, at)
                let j_hit = builder.edge(done)
                builder.close(Terminator.Jump(take j_hit))
                builder.enter(miss_blk)
                builder.emit_value(Operation.ConstructOptional(CopyPayload.Scalar(Scalar.Usize), none), res_ty, at)
                let j_miss = builder.edge(done)
                builder.close(Terminator.Jump(take j_miss))
                builder.enter(done)
            }
            return
        }
        let ndl = if needle.value_type.is_text() {
            builder.emit_value(Operation.TextBytes(needle.slot), DataType.BorrowedBytes, at)
            try builder.pop_value(at)
        } else { needle }
        builder.emit(Operation.SliceLength(hay.slot), Scalar.Usize, at)
        let hlen = try builder.pop_value(at)
        builder.emit(Operation.SliceLength(ndl.slot), Scalar.Usize, at)
        let nlen = try builder.pop_value(at)
        let res_ty = if flags == 2u8 { DataType.Scalar(Scalar.Bool) } else { DataType.Optional(CopyPayload.Scalar(Scalar.Usize)) }
        let base_vals = builder.values.len()
        let done = builder.continuation(present(res_ty), at)
        let miss_blk = builder.continuation(none, at)
        builder.emit(Operation.Compare(Comparison.Less, Scalar.Usize, hlen.slot, nlen.slot), Scalar.Bool, at)
        let too_short = try builder.pop_value(at)
        let go_short = builder.edge(miss_blk)
        builder.emit(Operation.Arithmetic(Arithmetic.Subtract, Scalar.Usize, hlen.slot, nlen.slot), Scalar.Usize, at)
        let max_pos = try builder.pop_value(at)
        builder.emit(Operation.Integer(Scalar.Usize, 0u128), Scalar.Usize, at)
        let zero = try builder.pop_value(at)
        builder.values.push(zero)
        builder.values.push(max_pos)
        builder.values.push(nlen)
        builder.values.push(hay)
        builder.values.push(ndl)
        let outer = builder.continuation(none, at)
        let go_outer = builder.edge(outer)
        builder.close(Terminator.Branch(too_short.slot, take go_short, take go_outer))
        builder.enter(outer)
        let o_pos = builder.values[base_vals]
        let o_max = builder.values[base_vals + 1usize]
        let o_nlen = builder.values[base_vals + 2usize]
        let o_hay = builder.values[base_vals + 3usize]
        let o_ndl = builder.values[base_vals + 4usize]
        builder.emit(Operation.Compare(Comparison.LessEqual, Scalar.Usize, o_pos.slot, o_max.slot), Scalar.Bool, at)
        let outer_ok = try builder.pop_value(at)
        builder.emit(Operation.Integer(Scalar.Usize, 0u128), Scalar.Usize, at)
        let j_zero = try builder.pop_value(at)
        builder.values.push(j_zero)
        let inner = builder.continuation(none, at)
        let go_inner = builder.edge(inner)
        builder.values.truncate(base_vals)
        let go_end = builder.edge(miss_blk)
        builder.close(Terminator.Branch(outer_ok.slot, take go_inner, take go_end))
        builder.enter(inner)
        let i_pos = builder.values[base_vals]
        let i_max = builder.values[base_vals + 1usize]
        let i_nlen = builder.values[base_vals + 2usize]
        let i_hay = builder.values[base_vals + 3usize]
        let i_ndl = builder.values[base_vals + 4usize]
        let i_j = builder.values[base_vals + 5usize]
        builder.emit(Operation.Compare(Comparison.Less, Scalar.Usize, i_j.slot, i_nlen.slot), Scalar.Bool, at)
        let inner_ok = try builder.pop_value(at)
        let cmp_blk = builder.continuation(none, at)
        let go_cmp = builder.edge(cmp_blk)
        builder.values.truncate(base_vals)
        if flags == 3u8 || flags == 5u8 { builder.values.push(i_pos) }
        let hit_blk = builder.continuation(none, at)
        let go_hit = builder.edge(hit_blk)
        builder.close(Terminator.Branch(inner_ok.slot, take go_cmp, take go_hit))
        builder.enter(cmp_blk)
        let c_pos = builder.values[base_vals]
        let c_max = builder.values[base_vals + 1usize]
        let c_nlen = builder.values[base_vals + 2usize]
        let c_hay = builder.values[base_vals + 3usize]
        let c_ndl = builder.values[base_vals + 4usize]
        let c_j = builder.values[base_vals + 5usize]
        builder.emit(Operation.Arithmetic(Arithmetic.Add, Scalar.Usize, c_pos.slot, c_j.slot), Scalar.Usize, at)
        let h_idx = try builder.pop_value(at)
        builder.emit_value(Operation.SliceIndex(c_hay.slot, h_idx.slot, Scalar.Usize, DataType.Scalar(Scalar.U8), false), DataType.Scalar(Scalar.U8), at)
        let hb = try builder.pop_value(at)
        builder.emit_value(Operation.SliceIndex(c_ndl.slot, c_j.slot, Scalar.Usize, DataType.Scalar(Scalar.U8), false), DataType.Scalar(Scalar.U8), at)
        let nb = try builder.pop_value(at)
        builder.emit(Operation.Compare(Comparison.Equal, Scalar.U8, hb.slot, nb.slot), Scalar.Bool, at)
        let b_eq = try builder.pop_value(at)
        builder.emit(Operation.Integer(Scalar.Usize, 1u128), Scalar.Usize, at)
        let one = try builder.pop_value(at)
        builder.emit(Operation.Arithmetic(Arithmetic.Add, Scalar.Usize, c_j.slot, one.slot), Scalar.Usize, at)
        let next_j = try builder.pop_value(at)
        builder.emit(Operation.Arithmetic(Arithmetic.Add, Scalar.Usize, c_pos.slot, one.slot), Scalar.Usize, at)
        let next_pos = try builder.pop_value(at)
        let c_max2 = c_max
        let c_nlen2 = c_nlen
        let c_hay2 = c_hay
        let c_ndl2 = c_ndl
        builder.values.truncate(base_vals)
        builder.values.push(c_pos)
        builder.values.push(c_max)
        builder.values.push(c_nlen)
        builder.values.push(c_hay)
        builder.values.push(c_ndl)
        builder.values.push(next_j)
        let go_next_j = builder.edge(inner)
        builder.values.truncate(base_vals)
        builder.values.push(next_pos)
        builder.values.push(c_max2)
        builder.values.push(c_nlen2)
        builder.values.push(c_hay2)
        builder.values.push(c_ndl2)
        let go_next_pos = builder.edge(outer)
        builder.close(Terminator.Branch(b_eq.slot, take go_next_j, take go_next_pos))
        builder.enter(hit_blk)
        if flags == 2u8 {
            builder.emit(Operation.Boolean(true), Scalar.Bool, at)
        } else {
            let found_pos = builder.values[base_vals]
            builder.values.truncate(base_vals)
            builder.emit_value(Operation.ConstructOptional(CopyPayload.Scalar(Scalar.Usize), present(found_pos.slot)), res_ty, at)
        }
        let j_hit = builder.edge(done)
        builder.close(Terminator.Jump(take j_hit))
        builder.enter(miss_blk)
        if flags == 2u8 {
            builder.emit(Operation.Boolean(false), Scalar.Bool, at)
        } else {
            builder.emit_value(Operation.ConstructOptional(CopyPayload.Scalar(Scalar.Usize), none), res_ty, at)
        }
        let j_miss = builder.edge(done)
        builder.close(Terminator.Jump(take j_miss))
        builder.enter(done)
        return
    }
    let pat = if needle.value_type.is_text() {
        builder.emit_value(Operation.TextBytes(needle.slot), DataType.BorrowedBytes, at)
        try builder.pop_value(at)
    } else { needle }
    builder.emit(Operation.SliceLength(hay.slot), Scalar.Usize, at)
    let hlen = try builder.pop_value(at)
    builder.emit(Operation.SliceLength(pat.slot), Scalar.Usize, at)
    let plen = try builder.pop_value(at)
    let is_strip = flags == 4u8
    let res_ty = if is_strip { DataType.Optional(CopyPayload.Text) } else { DataType.Scalar(Scalar.Bool) }
    let base_vals = builder.values.len()
    let done = builder.continuation(present(res_ty), at)
    let mismatch = builder.continuation(none, at)
    builder.emit(Operation.Compare(Comparison.Less, Scalar.Usize, hlen.slot, plen.slot), Scalar.Bool, at)
    let too_short = try builder.pop_value(at)
    let no_len = builder.edge(mismatch)
    let offset = if flags == 1u8 {
        builder.emit(Operation.Arithmetic(Arithmetic.Subtract, Scalar.Usize, hlen.slot, plen.slot), Scalar.Usize, at)
        try builder.pop_value(at)
    } else {
        builder.emit(Operation.Integer(Scalar.Usize, 0u128), Scalar.Usize, at)
        try builder.pop_value(at)
    }
    builder.emit(Operation.Integer(Scalar.Usize, 0u128), Scalar.Usize, at)
    let zero = try builder.pop_value(at)
    builder.values.push(zero)
    builder.values.push(plen)
    builder.values.push(offset)
    builder.values.push(hay)
    builder.values.push(pat)
    let header = builder.continuation(none, at)
    let go_loop = builder.edge(header)
    builder.close(Terminator.Branch(too_short.slot, take no_len, take go_loop))
    builder.enter(header)
    let cur_i = builder.values[base_vals]
    let cur_plen = builder.values[base_vals + 1usize]
    let cur_off = builder.values[base_vals + 2usize]
    let cur_hay = builder.values[base_vals + 3usize]
    builder.emit(Operation.Compare(Comparison.Less, Scalar.Usize, cur_i.slot, cur_plen.slot), Scalar.Bool, at)
    let in_bounds = try builder.pop_value(at)
    let step_blk = builder.continuation(none, at)
    let go_step = builder.edge(step_blk)
    builder.values.truncate(base_vals)
    if is_strip {
        builder.values.push(cur_hay)
        builder.values.push(cur_plen)
    }
    let ok_blk = builder.continuation(none, at)
    let go_ok = builder.edge(ok_blk)
    builder.close(Terminator.Branch(in_bounds.slot, take go_step, take go_ok))
    builder.enter(step_blk)
    let s_i = builder.values[base_vals]
    let s_plen = builder.values[base_vals + 1usize]
    let s_off = builder.values[base_vals + 2usize]
    let s_hay = builder.values[base_vals + 3usize]
    let s_pat = builder.values[base_vals + 4usize]
    builder.emit(Operation.Arithmetic(Arithmetic.Add, Scalar.Usize, s_off.slot, s_i.slot), Scalar.Usize, at)
    let h_idx = try builder.pop_value(at)
    builder.emit_value(Operation.SliceIndex(s_hay.slot, h_idx.slot, Scalar.Usize, DataType.Scalar(Scalar.U8), false), DataType.Scalar(Scalar.U8), at)
    let hb = try builder.pop_value(at)
    builder.emit_value(Operation.SliceIndex(s_pat.slot, s_i.slot, Scalar.Usize, DataType.Scalar(Scalar.U8), false), DataType.Scalar(Scalar.U8), at)
    let pb = try builder.pop_value(at)
    builder.emit(Operation.Compare(Comparison.Equal, Scalar.U8, hb.slot, pb.slot), Scalar.Bool, at)
    let b_eq = try builder.pop_value(at)
    builder.emit(Operation.Integer(Scalar.Usize, 1u128), Scalar.Usize, at)
    let one = try builder.pop_value(at)
    builder.emit(Operation.Arithmetic(Arithmetic.Add, Scalar.Usize, s_i.slot, one.slot), Scalar.Usize, at)
    let next_i = try builder.pop_value(at)
    builder.values.truncate(base_vals)
    let go_bad = builder.edge(mismatch)
    builder.values.push(next_i)
    builder.values.push(s_plen)
    builder.values.push(s_off)
    builder.values.push(s_hay)
    builder.values.push(s_pat)
    let go_next = builder.edge(header)
    builder.close(Terminator.Branch(b_eq.slot, take go_next, take go_bad))
    builder.enter(mismatch)
    if is_strip {
        builder.emit_value(Operation.ConstructOptional(CopyPayload.Text, none), res_ty, at)
    } else {
        builder.emit(Operation.Boolean(false), Scalar.Bool, at)
    }
    let e1 = builder.edge(done)
    builder.close(Terminator.Jump(take e1))
    builder.enter(ok_blk)
    if is_strip {
        let ok_hay = builder.values[base_vals]
        let ok_plen = builder.values[base_vals + 1usize]
        builder.values.truncate(base_vals)
        builder.emit_value(Operation.SliceRange(ok_hay.slot, ok_plen.slot, none, false, DataType.Scalar(Scalar.U8)), DataType.BorrowedBytes, at)
        let tail_slice = try builder.pop_value(at)
        builder.emit_value(Operation.Ext(ExtOp.make(3u8, DataType.BorrowedText, tail_slice.slot)), DataType.BorrowedText, at)
        let text_val = try builder.pop_value(at)
        builder.emit_value(Operation.ConstructOptional(CopyPayload.Text, present(text_val.slot)), res_ty, at)
    } else {
        builder.emit(Operation.Boolean(true), Scalar.Bool, at)
    }
    let e2 = builder.edge(done)
    builder.close(Terminator.Jump(take e2))
    builder.enter(done)
}

fn lower_bytes_eq(mut builder: Builder, left: Value, right: Value, want_eq: bool, at: Span): Unit throws LoweringError {
    let lhs = if left.value_type.is_text() {
        builder.emit_value(Operation.TextBytes(left.slot), DataType.BorrowedBytes, at)
        try builder.pop_value(at)
    } else { left }
    let rhs = if right.value_type.is_text() {
        builder.emit_value(Operation.TextBytes(right.slot), DataType.BorrowedBytes, at)
        try builder.pop_value(at)
    } else { right }
    builder.emit(Operation.SliceLength(lhs.slot), Scalar.Usize, at)
    let llen = try builder.pop_value(at)
    builder.emit(Operation.SliceLength(rhs.slot), Scalar.Usize, at)
    let rlen = try builder.pop_value(at)
    builder.emit(Operation.Compare(Comparison.Equal, Scalar.Usize, llen.slot, rlen.slot), Scalar.Bool, at)
    let same_len = try builder.pop_value(at)
    let done = builder.continuation(present(DataType.Scalar(Scalar.Bool)), at)
    let mismatch = builder.continuation(none, at)
    builder.emit(Operation.Integer(Scalar.Usize, 0u128), Scalar.Usize, at)
    let zero = try builder.pop_value(at)
    let base_vals = builder.values.len()
    let no_len = builder.edge(mismatch)
    builder.values.push(zero)
    builder.values.push(llen)
    builder.values.push(lhs)
    builder.values.push(rhs)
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
    builder.emit_value(Operation.SliceIndex(s_lhs.slot, s_i.slot, Scalar.Usize, DataType.Scalar(Scalar.U8), false), DataType.Scalar(Scalar.U8), at)
    let lb = try builder.pop_value(at)
    builder.emit_value(Operation.SliceIndex(s_rhs.slot, s_i.slot, Scalar.Usize, DataType.Scalar(Scalar.U8), false), DataType.Scalar(Scalar.U8), at)
    let rb = try builder.pop_value(at)
    builder.emit(Operation.Compare(Comparison.Equal, Scalar.U8, lb.slot, rb.slot), Scalar.Bool, at)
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
}

fn lower_ptr_intrinsic(mut builder: Builder, read source: SourceFile, read parsed: Parsed, read checked: List<CheckedModule>, read expressions: BodyFacts, read signature: frontend.Function, id: NodeId): Unit throws LoweringError {
    let span = parsed.nodes[id.index as usize].span
    let present(fact) = expressions.expression(id) else { throw LoweringError.Inconsistent(span) }
    let present(Binding.Ext(k, flags, a, b, c)) = fact.binding else { throw LoweringError.Inconsistent(span) }
    if k == 0u8 {
        let operand = try builder.pop_value(span)
        let present(pointer) = fact.pointer else { throw LoweringError.Inconsistent(span) }
        builder.emit_value(Operation.Ext(ExtOp.make(0u8, DataType.Pointer(pointer), operand.slot)), DataType.Pointer(pointer), span)
        return
    }
    if k == 1u8 {
        let operand = try builder.pop_value(span)
        builder.emit(Operation.Ext(ExtOp.make(1u8, DataType.Scalar(Scalar.Usize), operand.slot)), Scalar.Usize, span)
        return
    }
    if k == 2u8 {
        let operand = try builder.pop_value(span)
        builder.emit(Operation.Ext(ExtOp.make(2u8, DataType.Scalar(Scalar.Bool), operand.slot)), Scalar.Bool, span)
        return
    }
    if k == 3u8 {
        let operand = try builder.pop_value(span)
        if let present(pointer) = fact.pointer {
            builder.emit_value(Operation.Ext(ExtOp.make(3u8, DataType.Pointer(pointer), operand.slot)), DataType.Pointer(pointer), span)
        } else if let present(DataType.Scalar(dst)) = value_type(fact), let DataType.Scalar(src) = operand.value_type, !src.is(dst) {
            if src.casts_to(dst) {
                builder.emit(Operation.Cast(src, dst, operand.slot), dst, span)
            } else {
                builder.emit(Operation.Ext(ExtOp.make(3u8, DataType.Scalar(dst), operand.slot)), dst, span)
            }
        } else {
            builder.values.push(operand)
        }
        return
    }
    if k == 4u8 {
        let offset = try builder.pop_value(span)
        let base = try builder.pop_value(span)
        let present(pointer) = fact.pointer else { throw LoweringError.Inconsistent(span) }
        let elem_ty = match pointer.pointee {
            mettle_types.Pointee.Scalar(s) => DataType.Scalar(s),
            mettle_types.Pointee.Product(p) => DataType.Product(p),
            mettle_types.Pointee.Enumeration(e) => DataType.Enumeration(e)
        }
        builder.emit_value(Operation.Ext(ExtOp.make(4u8, elem_ty, base.slot, offset.slot)), DataType.Pointer(pointer), span)
        return
    }
    if k == 5u8 {
        let ptr_val = try builder.pop_value(span)
        let present(res_ty) = value_type(fact) else { throw LoweringError.Inconsistent(span) }
        builder.emit_value(Operation.Ext(ExtOp.make(5u8, res_ty, ptr_val.slot)), res_ty, span)
        return
    }
    if k == 6u8 {
        let val_op = try builder.pop_value(span)
        let ptr_op = try builder.pop_value(span)
        let raw_val = try builder.take_value(val_op, span)
        builder.emit(Operation.Ext(ExtOp.make(6u8, raw_val.value_type, ptr_op.slot, raw_val.slot)), Scalar.Unit, span)
        return
    }
    if k == 7u8 {
        let count = try builder.pop_value(span)
        let dst = try builder.pop_value(span)
        let src = try builder.pop_value(span)
        let elem_ty = if let DataType.Pointer(pt) = src.value_type {
            match pt.pointee {
                mettle_types.Pointee.Scalar(s) => DataType.Scalar(s),
                mettle_types.Pointee.Product(p) => DataType.Product(p),
                mettle_types.Pointee.Enumeration(e) => DataType.Enumeration(e)
            }
        } else { DataType.Scalar(Scalar.U8) }
        builder.emit(Operation.Ext(ExtOp.make(7u8, elem_ty, src.slot, dst.slot, count.slot, flags)), Scalar.Unit, span)
        return
    }
    if k == 8u8 {
        let len_op = try builder.pop_value(span)
        let ptr_op = try builder.pop_value(span)
        let present(res_ty) = value_type(fact) else { throw LoweringError.Inconsistent(span) }
        builder.emit_value(Operation.Ext(ExtOp.make(8u8, res_ty, ptr_op.slot, len_op.slot)), res_ty, span)
        return
    }
    if k >= 9u8 && k <= 11u8 {
        let right = try builder.pop_value(span)
        let left = try builder.pop_value(span)
        let sc = try left.scalar(span)
        builder.emit_value(Operation.Ext(ExtOp.make(k, DataType.Scalar(sc), left.slot, right.slot)),
            DataType.Optional(CopyPayload.Scalar(sc)), span)
        return
    }
    if k >= 12u8 && k <= 14u8 {
        let right = try builder.pop_value(span)
        let left = try builder.pop_value(span)
        let sc = try left.scalar(span)
        builder.emit(Operation.Ext(ExtOp.make(k, DataType.Scalar(sc), left.slot, right.slot)), sc, span)
        return
    }
    if k == 15u8 {
        let operand = try builder.pop_value(span)
        if flags == 4u8 {
            builder.values.push(operand)
            return
        }
        let sc = try operand.scalar(span)
        let res_sc = if flags == 0u8 || flags == 1u8 { Scalar.U32 } else { sc }
        builder.emit(Operation.Ext(ExtOp.make(15u8, DataType.Scalar(sc), operand.slot, 0usize, 0usize, flags)), res_sc, span)
        return
    }
    if k == 16u8 {
        let amount = try builder.pop_value(span)
        let operand = try builder.pop_value(span)
        let sc = try operand.scalar(span)
        builder.emit(Operation.Ext(ExtOp.make(16u8, DataType.Scalar(sc), operand.slot, amount.slot)), sc, span)
        return
    }
    if k == 18u8 {
        if fact.pointer.is_none(), let present(DataType.ByteSlicePointer(acc)) = value_type(fact) {
            let operand = if flags == 1u8 {
                var target_a = a
                while parsed.nodes[target_a.index as usize].kind.is(NodeKind.Group) {
                    target_a = child(parsed, parsed.nodes[target_a.index as usize], 0usize)
                }
                if parsed.nodes[target_a.index as usize].kind.is(NodeKind.Unary) {
                    target_a = child(parsed, parsed.nodes[target_a.index as usize], 0usize)
                }
                let present(af) = expressions.expression(target_a) else { throw LoweringError.Inconsistent(span) }
                match af.binding {
                    present(Binding.Local(slot)) => {
                        let pos = try builder.local_position(slot, span)
                        try builder.load(builder.locals[pos].value, span)
                    },
                    present(Binding.Parameter(index)) => try parameter_value(mut builder, expressions, signature, index, span),
                    _ => try storage_place(mut builder, source, parsed, checked, expressions, signature, target_a, true)
                }
            } else { try builder.pop_value(span) }
            builder.emit_value(Operation.ByteSliceToRaw(acc, operand.slot), DataType.ByteSlicePointer(acc), span)
            return
        }
        let present(pointer) = fact.pointer else { throw LoweringError.Inconsistent(span) }
        if flags == 2u8 {
            let slice_val = try builder.pop_value(span)
            builder.emit_value(Operation.Ext(ExtOp.make(25u8, DataType.Pointer(pointer), slice_val.slot)), DataType.Pointer(pointer), span)
            return
        }
        var target_a = a
        while parsed.nodes[target_a.index as usize].kind.is(NodeKind.Group) {
            target_a = child(parsed, parsed.nodes[target_a.index as usize], 0usize)
        }
        var an = parsed.nodes[target_a.index as usize]
        if flags == 1u8 && an.kind.is(NodeKind.Unary) {
            let inner = child(parsed, an, 0usize)
            let in_n = parsed.nodes[inner.index as usize]
            if in_n.kind.is(NodeKind.Name) || in_n.kind.is(NodeKind.Field) {
                target_a = inner
                an = in_n
            }
        }
        var deref_field = false
        if flags == 1u8 && an.kind.is(NodeKind.Field) {
            var base_id = child(parsed, an, 0usize)
            while parsed.nodes[base_id.index as usize].kind.is(NodeKind.Group) {
                base_id = child(parsed, parsed.nodes[base_id.index as usize], 0usize)
            }
            if parsed.nodes[base_id.index as usize].kind.is(NodeKind.Unary) { deref_field = true }
        }
        let addr = if deref_field {
            let ptr_val = try builder.pop_value(span)
            let present(af) = expressions.expression(target_a) else { throw LoweringError.Inconsistent(span) }
            let present(Binding.Project(owner_p, member) | Binding.ProjectPlace(owner_p, member) | Binding.LoadField(owner_p, member)) = af.binding else {
                throw LoweringError.Inconsistent(span)
            }
            let owner_place = DataType.ProductPlace(owner_p)
            builder.emit_value(Operation.Ext(ExtOp.make(3u8, owner_place, ptr_val.slot)), owner_place, span)
            let base_p = try builder.pop_value(span)
            let field_ty = try field_data_type(checked[owner_p.module_index].products[owner_p.index].fields[member].field_type, span)
            let present(f_place) = field_ty.as_place() else {
                builder.emit_value(Operation.Ext(ExtOp(20u8, member as u8, 1u8, Scalar.Unit, owner_p.module_index, owner_p.index, base_p.slot, owner_p.module_index, owner_p.index)), DataType.RawOptionalCell(owner_p), span)
                let fp = try builder.pop_value(span)
                builder.emit_value(Operation.Ext(ExtOp.make(3u8, DataType.Pointer(pointer), fp.slot)), DataType.Pointer(pointer), span)
                return
            }
            builder.emit_value(Operation.ProjectStorage(owner_p, member, base_p.slot), f_place, span)
            try builder.pop_value(span)
        } else if flags == 1u8 && (an.kind.is(NodeKind.Name) || an.kind.is(NodeKind.Field)) {
            if let present(ma) = expressions.mutable_argument(a) {
                match ma {
                    MutArgument.Parameter(index) => {
                        let pv = try parameter_value(mut builder, expressions, signature, index, span)
                        try builder.read_value(pv, span, true)
                    },
                    MutArgument.Local(slot, operand) => {
                        let pos = try builder.local_position(slot, span)
                        let place = builder.locals[pos].value
                        if expressions.local_is_taken(slot) || place.root.is_present() {
                            builder.blocks[builder.current].locals.push(LocalEvent.Read(slot, operand))
                        }
                        let addr_v = try builder.read_value(place, span, true)
                        if addr_v.root.is_none() && addr_v.value_type.stored_type().is_none() && addr_v.value_type.as_place().is_present() {
                            try builder.address(addr_v, span)
                            try builder.pop_value(span)
                        } else { addr_v }
                    },
                    MutArgument.Projected(proj_id) => try storage_place(mut builder, source, parsed, checked, expressions, signature, proj_id, true),
                    _ => try storage_place(mut builder, source, parsed, checked, expressions, signature, target_a, true)
                }
            } else if expressions.expression(target_a).is_none() {
                builder.emit_value(Operation.NullPointer(pointer), DataType.Pointer(pointer), span)
                return
            } else {
                try storage_place(mut builder, source, parsed, checked, expressions, signature, target_a, true)
            }
        } else {
            let operand = try builder.pop_value(span)
            try builder.address(operand, span)
            try builder.pop_value(span)
        }
        builder.emit_value(Operation.Ext(ExtOp.make(3u8, DataType.Pointer(pointer), addr.slot)), DataType.Pointer(pointer), span)
        return
    }
    if k == 19u8 {
        let ptr_val = try builder.pop_value(span)
        if let DataType.Pointer(pt) = ptr_val.value_type, let Pointee.Product(prod) = pt.pointee,
            owns_value(checked, DataType.Product(prod)) {
            builder.emit(Operation.Ext(ExtOp.make(19u8, DataType.Product(prod), ptr_val.slot)), Scalar.Unit, span)
        } else {
            builder.emit(Operation.Unit, Scalar.Unit, span)
        }
        return
    }
    if k == 20u8 {
        let arg = try builder.pop_value(span)
        if flags == 2u8 {
            builder.drop_value(arg, span)
            builder.emit(Operation.Unit, Scalar.Unit, span)
            return
        }
        let taken = try builder.take_value(arg, span)
        builder.emit(Operation.Ext(ExtOp.make(24u8, DataType.Scalar(Scalar.Unit), taken.slot)), Scalar.Unit, span)
        return
    }
    if k == 23u8 {
        let right = try builder.pop_value(span)
        let left = try builder.pop_value(span)
        let sc = try left.scalar(span)
        let cmp = if flags == 0u8 { Comparison.Less } else { Comparison.Greater }
        builder.emit(Operation.Compare(cmp, sc, left.slot, right.slot), Scalar.Bool, span)
        let cond = try builder.pop_value(span)
        let done = builder.continuation(present(DataType.Scalar(sc)), span)
        let take_l = builder.continuation(present(DataType.Scalar(sc)), span)
        let take_r = builder.continuation(present(DataType.Scalar(sc)), span)
        builder.values.push(left)
        let yes = builder.edge(take_l)
        let _ = try builder.pop_value(span)
        builder.values.push(right)
        let no = builder.edge(take_r)
        let _ = try builder.pop_value(span)
        builder.close(Terminator.Branch(cond.slot, take yes, take no))
        builder.enter(take_l)
        let el = builder.edge(done)
        builder.close(Terminator.Jump(take el))
        builder.enter(take_r)
        let er = builder.edge(done)
        builder.close(Terminator.Jump(take er))
        builder.enter(done)
        return
    }
    if k == 24u8 {
        var right = try builder.pop_value(span)
        var left = try builder.pop_value(span)
        if left.value_type.stored_type().is_present() && !owns_value(checked, left.value_type.stored_type().or_panic()) {
            left = try builder.load(left, span)
        }
        if right.value_type.stored_type().is_present() && !owns_value(checked, right.value_type.stored_type().or_panic()) {
            right = try builder.load(right, span)
        }
        let want_eq = flags != 0u8
        if let DataType.Scalar(sc) = left.value_type {
            let cmp = if want_eq { Comparison.Equal } else { Comparison.NotEqual }
            builder.emit(Operation.Compare(cmp, sc, left.slot, right.slot), Scalar.Bool, span)
            return
        }
        if left.value_type.is_byte_view() || left.value_type.is_text() {
            try lower_bytes_eq(mut builder, left, right, want_eq, span)
            return
        }
        if let DataType.Enumeration(owner) = left.value_type {
            let enum_def = read checked[owner.module_index].enumerations[owner.index]
            if let present(tag) = enum_def.representation.tag() {
                let cmp = if want_eq { Comparison.Equal } else { Comparison.NotEqual }
                builder.emit(Operation.Cast(tag, tag, left.slot), tag, span)
                let lt = try builder.pop_value(span)
                builder.emit(Operation.Cast(tag, tag, right.slot), tag, span)
                let rt = try builder.pop_value(span)
                builder.emit(Operation.Compare(cmp, tag, lt.slot, rt.slot), Scalar.Bool, span)
                return
            }
        }
        builder.emit(Operation.Boolean(want_eq), Scalar.Bool, span)
        return
    }
    if k == 25u8 {
        let present(DataType.Optional(mettle_types.CopyPayload.Product(payload))) = value_type(fact) else {
            throw LoweringError.Inconsistent(span)
        }
        let base_place = try storage_place(mut builder, source, parsed, checked, expressions, signature, a)
        let present(DataType.Product(owner_prod)) = base_place.value_type.stored_type() else {
            throw LoweringError.Inconsistent(span)
        }
        builder.emit_value(Operation.Ext(ExtOp(20u8, flags, 1u8, Scalar.Unit, payload.module_index, payload.index,
            base_place.slot, owner_prod.module_index, owner_prod.index)), DataType.RawOptionalCell(payload), span)
        return
    }
    if k == 26u8 {
        let ptr_val = try builder.pop_value(span)
        let present(res_ty) = value_type(fact) else { throw LoweringError.Inconsistent(span) }
        if flags == 1u8, let DataType.Product(p) = res_ty {
            let pp = DataType.ProductPlace(p)
            builder.emit_value(Operation.Ext(ExtOp.make(3u8, pp, ptr_val.slot)), pp, span)
        } else if let DataType.ReadProductPlace(_) | DataType.ProductPlace(_) = res_ty {
            builder.emit_value(Operation.Ext(ExtOp.make(3u8, res_ty, ptr_val.slot)), res_ty, span)
        } else if let DataType.Product(p) = res_ty, owns_value(checked, res_ty) {
            let rp = DataType.ReadProductPlace(p)
            builder.emit_value(Operation.Ext(ExtOp.make(3u8, rp, ptr_val.slot)), rp, span)
        } else if let DataType.Enumeration(e) = res_ty, owns_value(checked, res_ty) {
            let re = DataType.ReadEnumPlace(e)
            builder.emit_value(Operation.Ext(ExtOp.make(3u8, re, ptr_val.slot)), re, span)
        } else {
            builder.emit_value(Operation.Ext(ExtOp.make(5u8, res_ty, ptr_val.slot)), res_ty, span)
        }
        return
    }
    if k == 27u8 {
        let present(DataType.Optional(mettle_types.CopyPayload.Product(payload))) = value_type(fact) else {
            throw LoweringError.Inconsistent(span)
        }
        let elem_place = try storage_place(mut builder, source, parsed, checked, expressions, signature, a)
        builder.emit_value(Operation.Ext(ExtOp.make(3u8, DataType.RawOptionalCell(payload), elem_place.slot)), DataType.RawOptionalCell(payload), span)
        return
    }
    if k == 28u8 {
        let want_present = flags != 0u8
        let member = c.index as usize
        let base_place = try storage_place(mut builder, source, parsed, checked, expressions, signature, a)
        let present(DataType.Product(owner_prod)) = base_place.value_type.stored_type() else {
            throw LoweringError.Inconsistent(span)
        }
        let present(bf) = expressions.expression(b) else { throw LoweringError.Inconsistent(span) }
        let present(DataType.Optional(mettle_types.CopyPayload.Product(payload))) = value_type(bf) else {
            throw LoweringError.Inconsistent(span)
        }
        builder.emit_value(Operation.Ext(ExtOp(20u8, member as u8, 1u8, Scalar.Unit, payload.module_index, payload.index,
            base_place.slot, owner_prod.module_index, owner_prod.index)), DataType.RawOptionalCell(payload), span)
        let cell = try builder.pop_value(span)
        let yes_blk = builder.continuation(none, span, false, alloc.vec.from_array([DataType.ReadProductPlace(payload)]))
        let no_blk = builder.continuation(none, span)
        let joined = builder.continuation(present(DataType.Scalar(Scalar.Bool)), span)
        let yes_edge = builder.edge(yes_blk)
        let no_edge = builder.edge(no_blk)
        builder.close(Terminator.BranchOptionalCell(payload, cell.slot, take yes_edge, take no_edge))
        builder.enter(yes_blk, 1usize)
        let _ = try builder.pop_value(span)
        builder.emit(Operation.Boolean(want_present), Scalar.Bool, span)
        let j1 = builder.edge(joined)
        builder.close(Terminator.Jump(take j1))
        builder.enter(no_blk)
        builder.emit(Operation.Boolean(!want_present), Scalar.Bool, span)
        let j2 = builder.edge(joined)
        builder.close(Terminator.Jump(take j2))
        builder.enter(joined)
        return
    }
    if k == 29u8 {
        let operand = try builder.pop_value(span)
        let present(sc) = fact.scalar else { throw LoweringError.Inconsistent(span) }
        builder.emit(Operation.Ext(ExtOp.make(22u8, DataType.Scalar(sc), operand.slot)), sc, span)
        return
    }
    if k == 30u8 {
        let new_val = try builder.pop_value(span)
        let present(res_ty) = value_type(fact) else { throw LoweringError.Inconsistent(span) }
        let val_ty = if let present(st) = res_ty.stored_type() { st } else { res_ty }
        if flags == 0u8 {
            let ptr_val = try builder.pop_value(span)
            builder.emit_value(Operation.Ext(ExtOp.make(5u8, val_ty, ptr_val.slot)), val_ty, span)
            if owns_value(checked, val_ty) { try builder.protect(val_ty, span) }
            let old_val = try builder.pop_value(span)
            let raw_new = try builder.take_value(new_val, span)
            builder.emit(Operation.Ext(ExtOp.make(6u8, val_ty, ptr_val.slot, raw_new.slot)), Scalar.Unit, span)
            let _ = try builder.pop_value(span)
            builder.values.push(old_val)
        } else {
            let dest_place = try storage_place(mut builder, source, parsed, checked, expressions, signature, a, true)
            builder.emit_value(Operation.Ext(ExtOp.make(5u8, val_ty, dest_place.slot)), val_ty, span)
            if owns_value(checked, val_ty) { try builder.protect(val_ty, span) }
            let old_val = try builder.pop_value(span)
            let raw_new = try builder.take_value(new_val, span)
            builder.emit(Operation.Ext(ExtOp.make(6u8, val_ty, dest_place.slot, raw_new.slot)), Scalar.Unit, span)
            let _ = try builder.pop_value(span)
            builder.values.push(old_val)
        }
        return
    }
    if k == 31u8 {
        var idx_val = try builder.pop_value(span)
        if let DataType.Scalar(sc) = idx_val.value_type, !sc.is(Scalar.Usize) {
            builder.emit(Operation.Cast(sc, Scalar.Usize, idx_val.slot), Scalar.Usize, span)
            idx_val = try builder.pop_value(span)
        }
        var iter_place = try storage_place(mut builder, source, parsed, checked, expressions, signature, a)
        let present(DataType.Product(first_prod)) = iter_place.value_type.stored_type() else { throw LoweringError.Inconsistent(span) }
        var iter_prod = first_prod
        while checked[iter_prod.module_index].products[iter_prod.index].fields.len() == 1usize {
            let FieldType.Product(next_prod) = checked[iter_prod.module_index].products[iter_prod.index].fields[0usize].field_type else {
                throw LoweringError.Inconsistent(span)
            }
            builder.emit_value(Operation.ProjectStorage(iter_prod, 0usize, iter_place.slot), DataType.ReadProductPlace(next_prod), span)
            iter_place = try builder.pop_value(span)
            iter_prod = next_prod
        }
        let ptr_ft = checked[iter_prod.module_index].products[iter_prod.index].fields[0usize].field_type
        let ptr_dt = try field_data_type(ptr_ft, span)
        builder.emit_value(Operation.LoadField(iter_prod, 0usize, iter_place.slot), ptr_dt, span)
        let ptr_val = try builder.pop_value(span)
        builder.emit_value(Operation.LoadField(iter_prod, 2usize, iter_place.slot), DataType.Scalar(Scalar.Usize), span)
        let head_val = try builder.pop_value(span)
        builder.emit(Operation.Arithmetic(Arithmetic.Add, Scalar.Usize, head_val.slot, idx_val.slot), Scalar.Usize, span)
        let real_idx = try builder.pop_value(span)
        let present(res_ty) = value_type(fact) else { throw LoweringError.Inconsistent(span) }
        let elem_ty = if let present(st) = res_ty.stored_type() { st } else { res_ty }
        builder.emit_value(Operation.Ext(ExtOp.make(4u8, elem_ty, ptr_val.slot, real_idx.slot)), ptr_dt, span)
        let elem_ptr = try builder.pop_value(span)
        builder.emit_value(Operation.Ext(ExtOp.make(3u8, res_ty, elem_ptr.slot)), res_ty, span)
        return
    }
    if k == 32u8 {
        var val = try builder.pop_value(span)
        let state_place = try storage_place(mut builder, source, parsed, checked, expressions, signature, b, true)
        let wf = FunctionId(flags as usize, c.index as usize)
        if val.value_type.is_text() {
            builder.emit_value(Operation.TextBytes(val.slot), DataType.BorrowedBytes, span)
            val = try builder.pop_value(span)
        } else if let DataType.ReadByteProduct(prod) = val.value_type {
            builder.emit_value(Operation.ProjectByteTail(prod, val.slot), DataType.BorrowedBytes, span)
            val = try builder.pop_value(span)
        } else if val.value_type.slice().is_present() && !val.value_type.is(DataType.BorrowedBytes) {
            builder.emit_value(Operation.Ext(ExtOp.make(3u8, DataType.BorrowedBytes, val.slot)), DataType.BorrowedBytes, span)
            val = try builder.pop_value(span)
        } else if let DataType.Product(prod) | DataType.ReadProductPlace(prod) | DataType.ProductPlace(prod) = val.value_type {
            let pfields = read checked[prod.module_index].products[prod.index].fields
            let is_place = val.value_type.stored_type().is_present()
            var hashed = false
            for fi in 0usize..pfields.len() {
                let fdt = try field_data_type(pfields[fi].field_type, span)
                if let DataType.Scalar(sc) = fdt {
                    if is_place {
                        builder.emit_value(Operation.LoadField(prod, fi, val.slot), fdt, span)
                    } else {
                        builder.emit_value(Operation.Project(prod, fi, val.slot), fdt, span)
                    }
                    let fv = try builder.pop_value(span)
                    let u64v = if sc.is(Scalar.U64) { fv } else if sc.is(Scalar.Bool) {
                        builder.emit(Operation.Cast(Scalar.Bool, Scalar.U64, fv.slot), Scalar.U64, span)
                        try builder.pop_value(span)
                    } else if sc.integer_width() != 0u32 || sc.is(Scalar.Char) {
                        builder.emit(Operation.Cast(sc, Scalar.U64, fv.slot), Scalar.U64, span)
                        try builder.pop_value(span)
                    } else {
                        builder.emit(Operation.Integer(Scalar.U64, 0u128), Scalar.U64, span)
                        try builder.pop_value(span)
                    }
                    builder.emit_value(Operation.Call(wf, alloc.vec.from_array([state_place.slot, u64v.slot])), DataType.Scalar(Scalar.Unit), span)
                    let _ = try builder.pop_value(span)
                    hashed = true
                }
            }
            if !hashed {
                builder.emit(Operation.Integer(Scalar.U64, 0u128), Scalar.U64, span)
                let zv = try builder.pop_value(span)
                builder.emit_value(Operation.Call(wf, alloc.vec.from_array([state_place.slot, zv.slot])), DataType.Scalar(Scalar.Unit), span)
                let _ = try builder.pop_value(span)
            }
            builder.emit(Operation.Unit, Scalar.Unit, span)
            return
        } else if let DataType.Scalar(Scalar.Bool) = val.value_type {
            builder.emit(Operation.Cast(Scalar.Bool, Scalar.U8, val.slot), Scalar.U8, span)
            val = try builder.pop_value(span)
        } else if let DataType.Scalar(Scalar.Char) = val.value_type {
            builder.emit(Operation.Cast(Scalar.Char, Scalar.U32, val.slot), Scalar.U32, span)
            val = try builder.pop_value(span)
        } else if let DataType.Enumeration(owner) = val.value_type {
            let enum_def = read checked[owner.module_index].enumerations[owner.index]
            if let present(tag) = enum_def.representation.tag() {
                builder.emit(Operation.Cast(tag, Scalar.U64, val.slot), Scalar.U64, span)
                val = try builder.pop_value(span)
            } else {
                builder.emit(Operation.Integer(Scalar.U64, 0u128), Scalar.U64, span)
                val = try builder.pop_value(span)
            }
        }
        builder.emit_value(Operation.Call(wf, alloc.vec.from_array([state_place.slot, val.slot])), DataType.Scalar(Scalar.Unit), span)
        return
    }
    if k == 33u8 {
        let mid = try builder.pop_value(span)
        let slice = try builder.pop_value(span)
        let present(DataType.Product(tuple_id)) = value_type(fact) else { throw LoweringError.Inconsistent(span) }
        let base_slot = if slice.value_type.is(DataType.BorrowedBytes) || slice.value_type.is(DataType.StaticBytes) {
            slice.slot
        } else {
            builder.emit_value(Operation.Ext(ExtOp.make(3u8, DataType.BorrowedBytes, slice.slot)), DataType.BorrowedBytes, span)
            (try builder.pop_value(span)).slot
        }
        builder.emit(Operation.Integer(Scalar.Usize, 0u128), Scalar.Usize, span)
        let zero = try builder.pop_value(span)
        builder.emit_value(Operation.SliceRange(base_slot, zero.slot, present(mid.slot), false, DataType.Scalar(Scalar.U8)), DataType.BorrowedBytes, span)
        let left_raw = try builder.pop_value(span)
        builder.emit_value(Operation.SliceRange(base_slot, mid.slot, none, false, DataType.Scalar(Scalar.U8)), DataType.BorrowedBytes, span)
        let right_raw = try builder.pop_value(span)
        let target_ty = if flags != 0u8 { DataType.ByteSlicePointer(mettle_types.PointerAccess.Mut) } else { DataType.StaticBytes }
        builder.emit_value(Operation.Ext(ExtOp.make(3u8, target_ty, left_raw.slot)), target_ty, span)
        let left = try builder.pop_value(span)
        builder.emit_value(Operation.Ext(ExtOp.make(3u8, target_ty, right_raw.slot)), target_ty, span)
        let right = try builder.pop_value(span)
        builder.emit_value(Operation.Construct(tuple_id, alloc.vec.from_array([left.slot, right.slot])), DataType.Product(tuple_id), span)
        return
    }
    if k == 34u8 {
        let needle = try builder.pop_value(span)
        let haystack = try builder.pop_value(span)
        try lower_byte_view_op(mut builder, haystack, needle, flags, span)
        return
    }
    if k == 35u8 {
        let key_raw = try builder.pop_value(span)
        let an = parsed.nodes[a.index as usize]
        var base_v = if an.kind.is(NodeKind.Name) || an.kind.is(NodeKind.Field) || an.kind.is(NodeKind.Index) {
            try storage_place(mut builder, source, parsed, checked, expressions, signature, a, false)
        } else {
            let bv = try builder.pop_value(span)
            if bv.root.is_present() { try builder.read_value(bv, span, false) }
            else if bv.value_type.stored_type().is_none() && bv.value_type.as_place().is_present() {
                try builder.address(bv, span)
                try builder.pop_value(span)
            } else { bv }
        }
        let callee_id = FunctionId(flags as usize, c.index as usize)
        let callee = read checked[callee_id.module_index].functions[callee_id.index]
        var temp_forget = List<usize>()
        var temp_borrow = List<usize>()
        if !callee.parameters.is_empty() && !base_v.value_type.is(callee.parameters[0usize]) {
            if let present(c0) = try coerce_call_arg(mut builder, checked, base_v, callee.parameters[0usize], id.index, span, mut temp_forget) {
                base_v = c0
            }
        }
        var key_v = key_raw
        if callee.parameters.len() >= 2usize {
            let p1 = callee.parameters[1usize]
            if key_v.root.is_present() {
                if p1.stored_type().is_present() {
                    let borrowed = try builder.read_value(key_v, span, !p1.is_read_place())
                    if let present(r) = key_v.root {
                        var owned_by_local = false
                        for lb in builder.locals.as_slice() {
                            if lb.value.root == present(r) { owned_by_local = true; break }
                        }
                        if !owned_by_local { temp_borrow.push(r) }
                    }
                    key_v = borrowed
                } else {
                    key_v = try builder.take_value(key_v, span)
                }
            } else if !key_v.value_type.is(p1) {
                if let present(c1) = try coerce_call_arg(mut builder, checked, key_v, p1, id.index, span, mut temp_forget) {
                    key_v = c1
                } else if p1.stored_type().is_present() && key_v.value_type.stored_type().is_none() && key_v.value_type.as_place().is_present() {
                    try builder.address(key_v, span)
                    key_v = try builder.pop_value(span)
                } else if p1.stored_type().is_none(), let present(st) = key_v.value_type.stored_type(), !owns_value(checked, st) {
                    key_v = try builder.load(key_v, span)
                }
            }
        }
        builder.emit_value(Operation.Call(callee_id, alloc.vec.from_array([base_v.slot, key_v.slot])), callee.result, span)
        let opt_v = try builder.pop_value(span)
        for tr in temp_borrow.as_slice() {
            builder.blocks[builder.current].instructions.push(Instruction(Operation.DropOwned(tr), span))
        }
        for fr in temp_forget.as_slice() {
            builder.emit_value(Operation.MoveOwned(fr), builder.owned[fr].value_type, span)
            let mv = try builder.pop_value(span)
            builder.emit(Operation.Ext(ExtOp.make(24u8, DataType.Scalar(Scalar.Unit), mv.slot)), Scalar.Unit, span)
            let _ = try builder.pop_value(span)
        }
        let DataType.Optional(payload) = opt_v.value_type else { throw LoweringError.Inconsistent(span) }
        let matched = builder.continuation(present(payload.value_type()), span)
        let missed = builder.continuation(none, span)
        let taken = builder.edge(matched)
        let skipped = builder.edge(missed)
        builder.close(Terminator.SwitchOptional(payload, opt_v.slot, take taken, take skipped))
        builder.enter(missed)
        builder.close(Terminator.Abort)
        builder.enter(matched)
        var elem = try builder.pop_value(span)
        if let present(rt) = value_type(fact), !elem.value_type.is(rt) {
            if let DataType.Pointer(_) = elem.value_type {
                if rt.stored_type().is_present() {
                    builder.emit_value(Operation.Ext(ExtOp.make(3u8, rt, elem.slot)), rt, span)
                    elem = try builder.pop_value(span)
                } else if !owns_value(checked, rt) {
                    builder.emit_value(Operation.Ext(ExtOp.make(5u8, rt, elem.slot)), rt, span)
                    elem = try builder.pop_value(span)
                }
            } else {
                elem = try coerce_value_to(mut builder, checked, elem, rt, span)
            }
        }
        builder.values.push(elem)
        return
    }
    if k == 36u8 {
        let raw_recv = try builder.pop_value(span)
        let recv_v = if raw_recv.root.is_present() { try builder.read_value(raw_recv, span, true) } else { raw_recv }
        let present(DataType.Outcome(out_ty)) = value_type(fact) else { throw LoweringError.Inconsistent(span) }
        let ok_ty = out_ty.ok.value_type()
        let ok_val = if recv_v.value_type.is(ok_ty) {
            recv_v
        } else if let DataType.Product(gp) = ok_ty {
            let gfields = read checked[gp.module_index].products[gp.index].fields
            let rs = recv_v.slot
            let rty = recv_v.value_type
            var gargs = with_capacity<usize>(gfields.len())
            for fi in 0usize..gfields.len() {
                let fdt = try field_data_type(gfields[fi].field_type, span)
                if fi == 0usize {
                    let s = rs
                    if rty.is(fdt) {
                        gargs.push(s)
                    } else if let DataType.Pointer(_) | DataType.ReadProductPlace(_) | DataType.ProductPlace(_) = fdt {
                        builder.emit_value(Operation.Ext(ExtOp.make(3u8, fdt, s)), fdt, span)
                        gargs.push((try builder.pop_value(span)).slot)
                    } else {
                        let zv = try emit_zero_value(mut builder, checked, fdt, span)
                        gargs.push(zv.slot)
                    }
                } else {
                    let zv = try emit_zero_value(mut builder, checked, fdt, span)
                    gargs.push(zv.slot)
                }
            }
            builder.emit_value(Operation.Construct(gp, take gargs), ok_ty, span)
            try builder.pop_value(span)
        } else {
            builder.emit_value(Operation.Ext(ExtOp.make(3u8, ok_ty, recv_v.slot)), ok_ty, span)
            try builder.pop_value(span)
        }
        let res_ty = DataType.Outcome(out_ty)
        builder.emit_value(Operation.ConstructOutcome(out_ty, false, ok_val.slot), res_ty, span)
        if owns_value(checked, res_ty) { try builder.protect(res_ty, span) }
        return
    }
    throw LoweringError.Inconsistent(span)
}

fn lower_to_vec(mut builder: Builder, read parsed: Parsed, read checked: List<CheckedModule>, read expressions: BodyFacts,
    push_fn: FunctionId, id: NodeId, span: Span): Unit throws LoweringError {
    let present(fact) = expressions.expression(id) else { throw LoweringError.Inconsistent(span) }
    let present(Binding.ToVec(_, recv_id)) = fact.binding else { throw LoweringError.Inconsistent(span) }
    let present(DataType.Product(list_id) | DataType.ProductPlace(list_id) | DataType.ReadProductPlace(list_id)) = value_type(fact) else {
        throw LoweringError.Inconsistent(span)
    }
    let list_ty = DataType.Product(list_id)
    let list_fields = read checked[list_id.module_index].products[list_id.index].fields
    var ctor_args = with_capacity<usize>(list_fields.len())
    for fi in 0usize..list_fields.len() {
        let ft = try field_data_type(list_fields[fi].field_type, span)
        if fi == 0usize, let DataType.Pointer(_) = ft {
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
            builder.emit_value(Operation.BorrowOwned(list_root, true), DataType.ProductPlace(list_id), span)
            let place = try builder.pop_value(span)
            builder.emit_value(Operation.Call(FunctionId(push_fn.module_index, push_fn.index), alloc.vec.from_array([place.slot, ev.slot])), DataType.Scalar(Scalar.Unit), span)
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
    let present(elem_ty) = b_slice.value_type.slice_element() else { throw LoweringError.Inconsistent(span) }
    builder.emit_value(Operation.SliceIndex(b_slice.slot, b_idx.slot, Scalar.Usize, elem_ty, false), elem_ty, span)
    let elem = try builder.pop_value(span)
    builder.emit_value(Operation.BorrowOwned(list_root, true), DataType.ProductPlace(list_id), span)
    let place = try builder.pop_value(span)
    builder.emit_value(Operation.Call(FunctionId(push_fn.module_index, push_fn.index), alloc.vec.from_array([place.slot, elem.slot])), DataType.Scalar(Scalar.Unit), span)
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

fn lower_list_index(mut builder: Builder, read source: SourceFile, read parsed: Parsed, read checked: List<CheckedModule>, read expressions: BodyFacts,
    read signature: frontend.Function, product: ProductId, id: NodeId, base_id: NodeId, is_place: bool, span: Span): Unit throws LoweringError {
    let idx = try builder.pop_value(span)
    let base = if is_place {
        try storage_place(mut builder, source, parsed, checked, expressions, signature, base_id)
    } else {
        try builder.pop_value(span)
    }
    let present(fact) = expressions.expression(id) else { throw LoweringError.Inconsistent(span) }
    let present(elem_ty) = value_type(fact) else { throw LoweringError.Inconsistent(span) }
    let ptr_ty = checked[product.module_index].products[product.index].fields[0usize].field_type
    let ptr_dt = try field_data_type(ptr_ty, span)
    if let DataType.RegionProduct(rp, _) = base.value_type {
        let place_ty = DataType.ReadProductPlace(rp)
        builder.emit_value(Operation.Ext(ExtOp.make(3u8, place_ty, base.slot)), place_ty, span)
        let base_pl = try builder.pop_value(span)
        builder.emit_value(Operation.LoadField(product, 0usize, base_pl.slot), ptr_dt, span)
    } else if base.value_type.is_read_place() || base.value_type.is(DataType.ProductPlace(product)) ||
        (if let DataType.Pointer(pt) = base.value_type, let Pointee.Product(pp) = pt.pointee { pp.is(product) } else { false }) {
        builder.emit_value(Operation.LoadField(product, 0usize, base.slot), ptr_dt, span)
    } else {
        builder.emit_value(Operation.Project(product, 0usize, base.slot), ptr_dt, span)
    }
    let ptr_val = try builder.pop_value(span)
    if let DataType.ReadProductPlace(p) = elem_ty {
        builder.emit_value(Operation.Ext(ExtOp.make(4u8, DataType.Product(p), ptr_val.slot, idx.slot)), ptr_dt, span)
        let elem_ptr = try builder.pop_value(span)
        builder.emit_value(Operation.Ext(ExtOp.make(3u8, elem_ty, elem_ptr.slot)), elem_ty, span)
        return
    }
    if let DataType.Product(p) = elem_ty, owns_value(checked, elem_ty) {
        builder.emit_value(Operation.Ext(ExtOp.make(4u8, elem_ty, ptr_val.slot, idx.slot)), ptr_dt, span)
        let elem_ptr = try builder.pop_value(span)
        let rp = DataType.ReadProductPlace(p)
        builder.emit_value(Operation.Ext(ExtOp.make(3u8, rp, elem_ptr.slot)), rp, span)
        return
    }
    if let DataType.Enumeration(e) = elem_ty, owns_value(checked, elem_ty) {
        builder.emit_value(Operation.Ext(ExtOp.make(4u8, elem_ty, ptr_val.slot, idx.slot)), ptr_dt, span)
        let elem_ptr = try builder.pop_value(span)
        let re = DataType.ReadEnumPlace(e)
        builder.emit_value(Operation.Ext(ExtOp.make(3u8, re, elem_ptr.slot)), re, span)
        return
    }
    builder.emit_value(Operation.Ext(ExtOp.make(4u8, elem_ty, ptr_val.slot, idx.slot)), ptr_dt, span)
    let elem_ptr = try builder.pop_value(span)
    builder.emit_value(Operation.Ext(ExtOp.make(5u8, elem_ty, elem_ptr.slot)), elem_ty, span)
}

fn unwrap_byte_list_chain(read checked: List<CheckedModule>, start: ProductId): List<ProductId>? {
    var chain = List<ProductId>()
    var cur = start
    var depth = 0usize
    while depth < 4usize {
        let cur_m = cur.module_index
        let cur_i = cur.index
        chain.push(ProductId(cur_m, cur_i))
        let cf = read checked[cur_m].products[cur_i].fields
        if cf.len() == 4usize, let FieldType.ThinPointer(_, Pointee.Scalar(Scalar.U8)) = cf[0usize].field_type {
            return present(take chain)
        }
        if cf.len() == 1usize, let FieldType.Product(inner) = cf[0usize].field_type {
            cur = inner
            depth += 1usize
        } else { break }
    }
    none
}

fn coerce_call_arg(mut builder: Builder, read checked: List<CheckedModule>, value: Value, pty: DataType,
    site: u32, span: Span, mut temp_forget_roots: List<usize>): Value? throws LoweringError {
    if value.value_type.is(pty) { return none }
    if let DataType.Optional(ep) = pty,
        let DataType.Optional(CopyPayload.Scalar(Scalar.Usize)) = value.value_type,
        value.root.is_none(), !ep.value_type().is(DataType.Scalar(Scalar.Usize)) {
        builder.emit_value(Operation.ConstructOptional(ep, none), pty, span)
        return present(try builder.pop_value(span))
    }
    if let DataType.Product(ep) = pty, let DataType.Product(ap) = value.value_type, !ep.is(ap) {
        let efields = read checked[ep.module_index].products[ep.index].fields
        let afields = read checked[ap.module_index].products[ap.index].fields
        if efields.len() == afields.len() {
            let raw = try builder.take_value(value, span)
            var parts = with_capacity<usize>(efields.len())
            for fi in 0usize..efields.len() {
                let fdt = try field_data_type(afields[fi].field_type, span)
                builder.emit_value(Operation.Project(ap, fi, raw.slot), fdt, span)
                let pv = try builder.pop_value(span)
                let efdt = try field_data_type(efields[fi].field_type, span)
                if !pv.value_type.is(efdt), let present(c) = try coerce_call_arg(mut builder, checked, pv, efdt, site, span, mut temp_forget_roots) {
                    parts.push(c.slot)
                } else {
                    parts.push(pv.slot)
                }
            }
            builder.emit_value(Operation.Construct(ep, take parts), pty, span)
            return present(try builder.pop_value(span))
        }
    }
    let scalar_arr = match value.value_type {
        DataType.Array(arr) => present((arr, false)),
        DataType.ArrayPlace(arr) | DataType.ReadArrayPlace(arr) => present((arr, true)),
        _ => none
    }
    if let present((arr, is_pl)) = scalar_arr, !arr.element.is(Scalar.U8),
        let DataType.TrackedSlice(SliceElement.Scalar(el), _) = pty, el.is(arr.element) {
        let addr = if is_pl { value } else {
            try builder.address(value, span)
            try builder.pop_value(span)
        }
        let ptr_ty = DataType.Pointer(mettle_types.ThinPointer(mettle_types.PointerAccess.Read, Pointee.Scalar(arr.element)))
        builder.emit_value(Operation.Ext(ExtOp.make(3u8, ptr_ty, addr.slot)), ptr_ty, span)
        let pv = try builder.pop_value(span)
        builder.emit(Operation.Integer(Scalar.Usize, arr.count as u128), Scalar.Usize, span)
        let lv = try builder.pop_value(span)
        builder.emit_value(Operation.Ext(ExtOp.make(8u8, pty, pv.slot, lv.slot)), pty, span)
        return present(try builder.pop_value(span))
    }
    let is_byte_arr = match value.value_type {
        DataType.Array(arr) => if arr.element.is(Scalar.U8) { present((arr.count, false, false)) } else { none },
        DataType.ArrayPlace(arr) => if arr.element.is(Scalar.U8) { present((arr.count, true, true)) } else { none },
        DataType.ReadArrayPlace(arr) => if arr.element.is(Scalar.U8) { present((arr.count, true, false)) } else { none },
        _ => none
    }
    if let present((arr_len, is_place, arr_mut)) = is_byte_arr {
        let want_bytes = match pty {
            DataType.BorrowedBytes | DataType.MutableBytes(_) | DataType.ByteSlicePointer(_) => true,
            _ => false
        }
        if want_bytes {
            let want_mut = match pty {
                DataType.MutableBytes(_) | DataType.ByteSlicePointer(mettle_types.PointerAccess.Mut) => true,
                _ => false
            }
            let addr = if is_place { value } else {
                try builder.address(value, span)
                try builder.pop_value(span)
            }
            let view_mut = want_mut && (!is_place || arr_mut)
            let view_ty = SliceBacking.Temporary(site).byte_view(view_mut)
            builder.emit_value(Operation.ByteArrayView(site, arr_len, addr.slot, view_mut, none), view_ty, span)
            let view_v = try builder.pop_value(span)
            if let DataType.ByteSlicePointer(acc) = pty {
                builder.emit_value(Operation.ByteSliceToRaw(acc, view_v.slot), pty, span)
                return present(try builder.pop_value(span))
            }
            return present(view_v)
        }
    }
    if let DataType.ByteSlicePointer(_) = value.value_type {
        if pty.is(DataType.BorrowedBytes) || pty.is(DataType.StaticBytes) {
            builder.emit_value(Operation.RawToByteSlice(value.slot), DataType.BorrowedBytes, span)
            return present(try builder.pop_value(span))
        }
        if let DataType.MutableBytes(_) = pty {
            builder.emit_value(Operation.Ext(ExtOp.make(3u8, pty, value.slot)), pty, span)
            return present(try builder.pop_value(span))
        }
    }
    if let DataType.ByteSlicePointer(acc) = pty {
        if let DataType.Optional(CopyPayload.Scalar(Scalar.Usize)) = value.value_type, value.root.is_none() {
            let ptr_ty = mettle_types.ThinPointer(acc, Pointee.Scalar(Scalar.U8))
            builder.emit_value(Operation.NullPointer(ptr_ty), DataType.Pointer(ptr_ty), span)
            let null_p = try builder.pop_value(span)
            builder.emit(Operation.Integer(Scalar.Usize, 0u128), Scalar.Usize, span)
            let zero_l = try builder.pop_value(span)
            builder.emit_value(Operation.Ext(ExtOp.make(8u8, pty, null_p.slot, zero_l.slot)), pty, span)
            return present(try builder.pop_value(span))
        }
        if value.value_type.is_byte_view() || value.value_type.is_text() || (if let DataType.MutableBytes(_) = value.value_type { true } else { false }) {
            let src = if value.value_type.is_text() {
                builder.emit_value(Operation.TextBytes(value.slot), DataType.BorrowedBytes, span)
                try builder.pop_value(span)
            } else { value }
            builder.emit_value(Operation.ByteSliceToRaw(acc, src.slot), pty, span)
            return present(try builder.pop_value(span))
        }
        if let DataType.ReadByteProduct(src_bp) = value.value_type {
            builder.emit_value(Operation.ProjectByteTail(src_bp, value.slot), DataType.BorrowedBytes, span)
            let bv = try builder.pop_value(span)
            builder.emit_value(Operation.ByteSliceToRaw(acc, bv.slot), pty, span)
            return present(try builder.pop_value(span))
        }
        let prod_opt: (ProductId, bool)? = match value.value_type {
            DataType.Product(p) => present((p, false)),
            DataType.ReadProductPlace(p) | DataType.ProductPlace(p) => present((p, true)),
            _ => none
        }
        if let present((p, is_pl)) = prod_opt, let present(chain) = unwrap_byte_list_chain(checked, p) {
            var cur_v = if value.root.is_present() { try builder.read_value(value, span, false) }
                else if is_pl { value }
                else {
                    try builder.address(value, span)
                    try builder.pop_value(span)
                }
            var ci = 0usize
            while ci + 1usize < chain.len() {
                let outer = chain[ci]
                let inner = chain[ci + 1usize]
                builder.emit_value(Operation.ProjectStorage(outer, 0usize, cur_v.slot), DataType.ReadProductPlace(inner), span)
                cur_v = try builder.pop_value(span)
                ci += 1usize
            }
            let list_p = chain[chain.len() - 1usize]
            let ptr_dt = try field_data_type(checked[list_p.module_index].products[list_p.index].fields[0usize].field_type, span)
            builder.emit_value(Operation.LoadField(list_p, 0usize, cur_v.slot), ptr_dt, span)
            let p_v = try builder.pop_value(span)
            builder.emit_value(Operation.LoadField(list_p, 1usize, cur_v.slot), DataType.Scalar(Scalar.Usize), span)
            let l_v = try builder.pop_value(span)
            builder.emit_value(Operation.Ext(ExtOp.make(8u8, DataType.BorrowedBytes, p_v.slot, l_v.slot)), DataType.BorrowedBytes, span)
            let b_v = try builder.pop_value(span)
            builder.emit_value(Operation.ByteSliceToRaw(acc, b_v.slot), pty, span)
            return present(try builder.pop_value(span))
        }
    }
    if let DataType.ReadByteProduct(bp) = pty {
        if let DataType.Pointer(pt) = value.value_type, let Pointee.Product(pp) = pt.pointee, pp.is(bp) {
            builder.emit_value(Operation.Ext(ExtOp.make(5u8, pty, value.slot)), pty, span)
            return present(try builder.pop_value(span))
        }
        if let DataType.ReadProductPlace(pp) | DataType.ProductPlace(pp) = value.value_type, pp.is(bp) {
            builder.emit_value(Operation.Ext(ExtOp.make(5u8, pty, value.slot)), pty, span)
            return present(try builder.pop_value(span))
        }
        if value.value_type.is_text() {
            builder.emit_value(Operation.TextBytes(value.slot), DataType.BorrowedBytes, span)
            let bv = try builder.pop_value(span)
            builder.emit_value(Operation.Ext(ExtOp.make(3u8, pty, bv.slot)), pty, span)
            return present(try builder.pop_value(span))
        }
        if value.value_type.is_byte_view() || (if let DataType.ByteSlicePointer(_) = value.value_type { true } else { false }) {
            builder.emit_value(Operation.Ext(ExtOp.make(3u8, pty, value.slot)), pty, span)
            return present(try builder.pop_value(span))
        }
        let prod_opt: (ProductId, bool)? = match value.value_type {
            DataType.Product(p) => present((p, false)),
            DataType.ReadProductPlace(p) | DataType.ProductPlace(p) => present((p, true)),
            _ => none
        }
        if let present((p, is_pl)) = prod_opt, let present(chain) = unwrap_byte_list_chain(checked, p) {
            var cur_v = if value.root.is_present() { try builder.read_value(value, span, false) }
                else if is_pl { value }
                else {
                    try builder.address(value, span)
                    try builder.pop_value(span)
                }
            var ci = 0usize
            while ci + 1usize < chain.len() {
                let outer = chain[ci]
                let inner = chain[ci + 1usize]
                builder.emit_value(Operation.ProjectStorage(outer, 0usize, cur_v.slot), DataType.ReadProductPlace(inner), span)
                cur_v = try builder.pop_value(span)
                ci += 1usize
            }
            let list_p = chain[chain.len() - 1usize]
            let ptr_dt = try field_data_type(checked[list_p.module_index].products[list_p.index].fields[0usize].field_type, span)
            builder.emit_value(Operation.LoadField(list_p, 0usize, cur_v.slot), ptr_dt, span)
            let p_v = try builder.pop_value(span)
            builder.emit_value(Operation.LoadField(list_p, 1usize, cur_v.slot), DataType.Scalar(Scalar.Usize), span)
            let l_v = try builder.pop_value(span)
            builder.emit_value(Operation.Ext(ExtOp.make(8u8, DataType.BorrowedBytes, p_v.slot, l_v.slot)), DataType.BorrowedBytes, span)
            let b_v = try builder.pop_value(span)
            builder.emit_value(Operation.Ext(ExtOp.make(3u8, DataType.ReadByteProduct(bp), b_v.slot)), DataType.ReadByteProduct(bp), span)
            return present(try builder.pop_value(span))
        }
    }
    if let DataType.ReadByteProduct(src_bp) = value.value_type {
        if pty.is_byte_view() {
            builder.emit_value(Operation.ProjectByteTail(src_bp, value.slot), DataType.BorrowedBytes, span)
            let bv = try builder.pop_value(span)
            if pty.is(DataType.BorrowedBytes) { return present(bv) }
            builder.emit_value(Operation.Ext(ExtOp.make(3u8, pty, bv.slot)), pty, span)
            return present(try builder.pop_value(span))
        }
        if pty.is_text() {
            builder.emit_value(Operation.ProjectByteTail(src_bp, value.slot), DataType.BorrowedBytes, span)
            let bv = try builder.pop_value(span)
            builder.emit_value(Operation.Ext(ExtOp.make(3u8, pty, bv.slot)), pty, span)
            return present(try builder.pop_value(span))
        }
        if let DataType.ReadByteProduct(dst_bp) = pty, !src_bp.is(dst_bp) {
            builder.emit_value(Operation.ProjectByteTail(src_bp, value.slot), DataType.BorrowedBytes, span)
            let bv = try builder.pop_value(span)
            builder.emit_value(Operation.Ext(ExtOp.make(3u8, pty, bv.slot)), pty, span)
            return present(try builder.pop_value(span))
        }
    }
    if value.value_type.is_text() && pty.is_byte_view() {
        builder.emit_value(Operation.TextBytes(value.slot), DataType.BorrowedBytes, span)
        let bv = try builder.pop_value(span)
        if pty.is(DataType.BorrowedBytes) { return present(bv) }
        builder.emit_value(Operation.Ext(ExtOp.make(3u8, pty, bv.slot)), pty, span)
        return present(try builder.pop_value(span))
    }
    if value.value_type.is_byte_view() && pty.is_text() {
        builder.emit_value(Operation.Ext(ExtOp.make(3u8, pty, value.slot)), pty, span)
        return present(try builder.pop_value(span))
    }
    if pty.is_byte_view() || pty.is_text() || (if let DataType.MutableBytes(_) | DataType.TrackedSlice(_, _) = pty { true } else { false }) {
        let prod_opt: (ProductId, bool)? = match value.value_type {
            DataType.Product(p) => present((p, false)),
            DataType.ReadProductPlace(p) | DataType.ProductPlace(p) => present((p, true)),
            _ => none
        }
        if let present((p, is_pl)) = prod_opt {
            if let present(chain) = unwrap_byte_list_chain(checked, p) {
                var cur_v = if value.root.is_present() { try builder.read_value(value, span, false) }
                    else if is_pl { value }
                    else {
                        try builder.address(value, span)
                        try builder.pop_value(span)
                    }
                var ci = 0usize
                while ci + 1usize < chain.len() {
                    let outer = chain[ci]
                    let inner = chain[ci + 1usize]
                    builder.emit_value(Operation.ProjectStorage(outer, 0usize, cur_v.slot), DataType.ReadProductPlace(inner), span)
                    cur_v = try builder.pop_value(span)
                    ci += 1usize
                }
                let list_p = chain[chain.len() - 1usize]
                let ptr_dt = try field_data_type(checked[list_p.module_index].products[list_p.index].fields[0usize].field_type, span)
                builder.emit_value(Operation.LoadField(list_p, 0usize, cur_v.slot), ptr_dt, span)
                let p_v = try builder.pop_value(span)
                builder.emit_value(Operation.LoadField(list_p, 1usize, cur_v.slot), DataType.Scalar(Scalar.Usize), span)
                let l_v = try builder.pop_value(span)
                builder.emit_value(Operation.Ext(ExtOp.make(8u8, pty, p_v.slot, l_v.slot)), pty, span)
                return present(try builder.pop_value(span))
            }
            let addr = if value.root.is_present() { try builder.read_value(value, span, true) }
                else if is_pl { value }
                else {
                    try builder.address(value, span)
                    try builder.pop_value(span)
                }
            builder.emit(Operation.Integer(Scalar.Usize, 0u128), Scalar.Usize, span)
            let zero_len = try builder.pop_value(span)
            builder.emit_value(Operation.Ext(ExtOp.make(8u8, pty, addr.slot, zero_len.slot)), pty, span)
            return present(try builder.pop_value(span))
        }
    }
    if let DataType.RawOptionalCell(prod) = value.value_type,
        let DataType.Optional(CopyPayload.ReadProduct(dst_p)) = pty, prod.is(dst_p) {
        let opt_ty = DataType.Optional(CopyPayload.ReadProduct(dst_p))
        let yes_blk = builder.continuation(none, span, false, alloc.vec.from_array([DataType.ReadProductPlace(prod)]))
        let no_blk = builder.continuation(none, span)
        let done = builder.continuation(present(opt_ty), span)
        let ye = builder.edge(yes_blk)
        let ne = builder.edge(no_blk)
        builder.close(Terminator.BranchOptionalCell(prod, value.slot, take ye, take ne))
        builder.enter(yes_blk, 1usize)
        let elem = try builder.pop_value(span)
        builder.emit_value(Operation.ConstructOptional(CopyPayload.ReadProduct(dst_p), present(elem.slot)), opt_ty, span)
        let j1 = builder.edge(done)
        builder.close(Terminator.Jump(take j1))
        builder.enter(no_blk)
        builder.emit_value(Operation.ConstructOptional(CopyPayload.ReadProduct(dst_p), none), opt_ty, span)
        let j2 = builder.edge(done)
        builder.close(Terminator.Jump(take j2))
        builder.enter(done)
        return present(try builder.pop_value(span))
    }
    if let DataType.Pointer(pt) = pty, let Pointee.Product(target_p) = pt.pointee {
        if let DataType.ReadByteProduct(src_p) = value.value_type, src_p.is(target_p) {
            builder.emit_value(Operation.LocalStorage(DataType.Product(src_p), value.slot), DataType.ProductPlace(src_p), span)
            let addr = try builder.pop_value(span)
            builder.emit_value(Operation.Ext(ExtOp.make(3u8, pty, addr.slot)), pty, span)
            return present(try builder.pop_value(span))
        }
    }
    if let DataType.ProductPlace(target_p) | DataType.ReadProductPlace(target_p) = pty {
        if let DataType.ReadByteProduct(src_p) = value.value_type, src_p.is(target_p) {
            builder.emit_value(Operation.LocalStorage(DataType.Product(src_p), value.slot), DataType.ProductPlace(src_p), span)
            return present(try builder.pop_value(span))
        }
        if let DataType.Pointer(pt) = value.value_type, let Pointee.Product(ap) = pt.pointee, ap.is(target_p) {
            builder.emit_value(Operation.Ext(ExtOp.make(3u8, pty, value.slot)), pty, span)
            return present(try builder.pop_value(span))
        }
        if let DataType.RegionProduct(src_p, _) = value.value_type, src_p.is(target_p) {
            builder.emit_value(Operation.LocalStorage(DataType.Product(src_p), value.slot), DataType.ProductPlace(src_p), span)
            return present(try builder.pop_value(span))
        }
        let src_info: (ProductId, bool)? = match value.value_type {
            DataType.Product(p) => present((p, false)),
            DataType.ProductPlace(p) | DataType.ReadProductPlace(p) => present((p, true)),
            _ => none
        }
        if let present((src_p, is_pl)) = src_info, !src_p.is(target_p) {
            let sfields = read checked[src_p.module_index].products[src_p.index].fields
            for fi in 0usize..sfields.len() {
                if let FieldType.ThinPointer(_, Pointee.Product(fp)) = sfields[fi].field_type, fp.is(target_p) {
                    let cur_v = if value.root.is_present() { try builder.read_value(value, span, false) } else { value }
                    let ptr_dt = try field_data_type(sfields[fi].field_type, span)
                    if is_pl || value.root.is_present() {
                        builder.emit_value(Operation.LoadField(src_p, fi, cur_v.slot), ptr_dt, span)
                    } else {
                        builder.emit_value(Operation.Project(src_p, fi, cur_v.slot), ptr_dt, span)
                    }
                    let pv = try builder.pop_value(span)
                    builder.emit_value(Operation.Ext(ExtOp.make(3u8, pty, pv.slot)), pty, span)
                    return present(try builder.pop_value(span))
                }
                if let FieldType.Product(fp) = sfields[fi].field_type, fp.is(target_p) {
                    let cur_v = if value.root.is_present() { try builder.read_value(value, span, !pty.is_read_place()) }
                        else if is_pl { value }
                        else {
                            try builder.address(value, span)
                            try builder.pop_value(span)
                        }
                    builder.emit_value(Operation.ProjectStorage(src_p, fi, cur_v.slot), pty, span)
                    return present(try builder.pop_value(span))
                }
            }
        }
    }
    if pty.is_byte_view() || pty.is_text() {
        let prod_opt: (ProductId, bool)? = match value.value_type {
            DataType.Product(p) => present((p, false)),
            DataType.ReadProductPlace(p) | DataType.ProductPlace(p) => present((p, true)),
            _ => none
        }
        if let present((p, is_pl)) = prod_opt, let present(chain) = unwrap_byte_list_chain(checked, p) {
            var cur_v = if value.root.is_present() { try builder.read_value(value, span, false) }
                else if is_pl { value }
                else {
                    try builder.address(value, span)
                    try builder.pop_value(span)
                }
            var ci = 0usize
            while ci + 1usize < chain.len() {
                let outer = chain[ci]
                let inner = chain[ci + 1usize]
                builder.emit_value(Operation.ProjectStorage(outer, 0usize, cur_v.slot), DataType.ReadProductPlace(inner), span)
                cur_v = try builder.pop_value(span)
                ci += 1usize
            }
            let list_p = chain[chain.len() - 1usize]
            let ptr_dt = try field_data_type(checked[list_p.module_index].products[list_p.index].fields[0usize].field_type, span)
            builder.emit_value(Operation.LoadField(list_p, 0usize, cur_v.slot), ptr_dt, span)
            let p_v = try builder.pop_value(span)
            builder.emit_value(Operation.LoadField(list_p, 1usize, cur_v.slot), DataType.Scalar(Scalar.Usize), span)
            let l_v = try builder.pop_value(span)
            builder.emit_value(Operation.Ext(ExtOp.make(8u8, DataType.BorrowedBytes, p_v.slot, l_v.slot)), DataType.BorrowedBytes, span)
            let b_v = try builder.pop_value(span)
            if pty.is_text() || !b_v.value_type.is(pty) {
                builder.emit_value(Operation.Ext(ExtOp.make(3u8, pty, b_v.slot)), pty, span)
                return present(try builder.pop_value(span))
            }
            return present(b_v)
        }
    }
    if let DataType.ReadProductPlace(str_id) = pty,
        value.value_type.is_text() || value.value_type.is_byte_view(),
        let present(chain) = unwrap_byte_list_chain(checked, str_id) {
        let bv = if value.value_type.is_text() {
            builder.emit_value(Operation.TextBytes(value.slot), DataType.BorrowedBytes, span)
            try builder.pop_value(span)
        } else { value }
        let list_p = chain[chain.len() - 1usize]
        let list_fields = read checked[list_p.module_index].products[list_p.index].fields
        let ptr_dt = try field_data_type(list_fields[0usize].field_type, span)
        let alloc_dt = try field_data_type(list_fields[3usize].field_type, span)
        builder.emit_value(Operation.Ext(ExtOp.make(25u8, ptr_dt, bv.slot)), ptr_dt, span)
        let ptr_v = try builder.pop_value(span)
        builder.emit(Operation.SliceLength(bv.slot), Scalar.Usize, span)
        let len_v = try builder.pop_value(span)
        let alloc_v = try emit_zero_value(mut builder, checked, alloc_dt, span)
        builder.emit_value(Operation.Construct(list_p, alloc.vec.from_array([ptr_v.slot, len_v.slot, len_v.slot, alloc_v.slot])), DataType.Product(list_p), span)
        var cur = try builder.pop_value(span)
        var ci = chain.len() - 1usize
        while ci > 0usize {
            ci -= 1usize
            let outer = chain[ci]
            builder.emit_value(Operation.Construct(outer, alloc.vec.from_array([cur.slot])), DataType.Product(outer), span)
            cur = try builder.pop_value(span)
        }
        let root_v = builder.new_root(DataType.Product(str_id))
        let present(r_idx) = root_v.root else { throw LoweringError.Inconsistent(span) }
        builder.blocks[builder.current].instructions.push(Instruction(Operation.InitOwned(r_idx, cur.slot), span))
        temp_forget_roots.push(r_idx)
        let borrowed = try builder.read_value(root_v, span, false)
        return present(borrowed)
    }
    none
}

fn callee_param_names(read sources: List<SourceModule>, read checked: List<CheckedModule>, mod_idx: usize, fn_idx: usize): List<List<u8>> {
    let callee = read checked[mod_idx].functions[fn_idx]
    let src = source_file(sources, mod_idx)
    let decl = src.syntax.nodes[callee.declaration.index as usize]
    var raw_names = List<List<u8>>()
    for ci in decl.children.begin..decl.children.end {
        let ch = src.syntax.nodes[src.syntax.children[ci as usize].index as usize]
        if ch.kind.is(NodeKind.Parameters) {
            for pi in ch.children.begin..ch.children.end {
                let pnode = src.syntax.nodes[src.syntax.children[pi as usize].index as usize]
                if !pnode.kind.is(NodeKind.Parameter) { continue }
                var found = List<u8>()
                for ni in pnode.children.begin..pnode.children.end {
                    let nn = src.syntax.nodes[src.syntax.children[ni as usize].index as usize]
                    if nn.kind.is(NodeKind.Name) {
                        let sp = read src.bytes.as_slice()[nn.span.begin as usize..nn.span.end as usize]
                        found = sp.to_vec()
                        break
                    }
                }
                raw_names.push(take found)
            }
            break
        }
    }
    var names = List<List<u8>>()
    let prefix = if callee.parameters.len() > raw_names.len() { callee.parameters.len() - raw_names.len() } else { 0usize }
    for _ in 0usize..prefix { names.push(b"self".to_vec()) }
    for n in take raw_names { names.push(take n) }
    names
}

fn coerce_value_to(mut builder: Builder, read checked: List<CheckedModule>, value: Value, expected: DataType,
    span: Span): Value throws LoweringError {
    if value.value_type.is(expected) { return value }
    if let DataType.Optional(ep) = expected,
        let DataType.Optional(CopyPayload.Scalar(Scalar.Usize)) = value.value_type,
        value.root.is_none(), !ep.value_type().is(DataType.Scalar(Scalar.Usize)) {
        builder.emit_value(Operation.ConstructOptional(ep, none), expected, span)
        return try builder.pop_value(span)
    }
    if let present(st) = value.value_type.stored_type(), st.is(expected), !owns_value(checked, expected) {
        return try builder.load(value, span)
    }
    if let DataType.ByteSlicePointer(_) | DataType.MutableBytes(_) | DataType.TrackedSlice(_, _) = expected {
        if let DataType.Product(ap) = value.value_type, value.root.is_none() {
            let afields = read checked[ap.module_index].products[ap.index].fields
            if afields.len() == 2usize,
                let FieldType.ThinPointer(_, _) = afields[0usize].field_type,
                let FieldType.Scalar(Scalar.Usize) = afields[1usize].field_type {
                let ptr_dt = try field_data_type(afields[0usize].field_type, span)
                builder.emit_value(Operation.Project(ap, 0usize, value.slot), ptr_dt, span)
                let pv = try builder.pop_value(span)
                builder.emit_value(Operation.Project(ap, 1usize, value.slot), DataType.Scalar(Scalar.Usize), span)
                let lv = try builder.pop_value(span)
                builder.emit_value(Operation.Ext(ExtOp.make(8u8, expected, pv.slot, lv.slot)), expected, span)
                return try builder.pop_value(span)
            }
        }
    }
    if expected.is_byte_view() || expected.is_text() {
        if let DataType.Product(ap) = value.value_type, value.root.is_none() {
            let afields = read checked[ap.module_index].products[ap.index].fields
            if afields.len() == 2usize,
                let FieldType.ThinPointer(_, _) = afields[0usize].field_type,
                let FieldType.Scalar(Scalar.Usize) = afields[1usize].field_type {
                let ptr_dt = try field_data_type(afields[0usize].field_type, span)
                builder.emit_value(Operation.Project(ap, 0usize, value.slot), ptr_dt, span)
                let pv = try builder.pop_value(span)
                builder.emit_value(Operation.Project(ap, 1usize, value.slot), DataType.Scalar(Scalar.Usize), span)
                let lv = try builder.pop_value(span)
                builder.emit_value(Operation.Ext(ExtOp.make(8u8, expected, pv.slot, lv.slot)), expected, span)
                return try builder.pop_value(span)
            }
        }
    }
    if let DataType.ByteSlicePointer(acc) = expected {
        if value.value_type.is_byte_view() || (if let DataType.MutableBytes(_) = value.value_type { true } else { false }) {
            builder.emit_value(Operation.ByteSliceToRaw(acc, value.slot), expected, span)
            return try builder.pop_value(span)
        }
        if value.value_type.is_text() {
            builder.emit_value(Operation.TextBytes(value.slot), DataType.BorrowedBytes, span)
            let bv = try builder.pop_value(span)
            builder.emit_value(Operation.ByteSliceToRaw(acc, bv.slot), expected, span)
            return try builder.pop_value(span)
        }
        if let DataType.ReadByteProduct(src_bp) = value.value_type {
            builder.emit_value(Operation.ProjectByteTail(src_bp, value.slot), DataType.BorrowedBytes, span)
            let bv = try builder.pop_value(span)
            builder.emit_value(Operation.ByteSliceToRaw(acc, bv.slot), expected, span)
            return try builder.pop_value(span)
        }
        if let DataType.Optional(_) = value.value_type {
            return try emit_zero_value(mut builder, checked, expected, span)
        }
    }
    if let DataType.RegionProduct(ep, _) = expected {
        let same_p = match value.value_type {
            DataType.ReadProductPlace(ap) | DataType.ProductPlace(ap) | DataType.Product(ap) => ep.is(ap),
            DataType.Pointer(pt) => if let Pointee.Product(ap) = pt.pointee { ep.is(ap) } else { false },
            _ => false
        }
        if same_p {
            builder.emit_value(Operation.Ext(ExtOp.make(3u8, expected, value.slot)), expected, span)
            return try builder.pop_value(span)
        }
    }
    if let DataType.Optional(CopyPayload.ReadProduct(dst_p)) = expected,
        let DataType.RawOptionalCell(src_p) = value.value_type, src_p.is(dst_p) {
        let opt_ty = DataType.Optional(CopyPayload.ReadProduct(dst_p))
        let yes_blk = builder.continuation(none, span, false, alloc.vec.from_array([DataType.ReadProductPlace(src_p)]))
        let no_blk = builder.continuation(none, span)
        let done = builder.continuation(present(opt_ty), span)
        let ye = builder.edge(yes_blk)
        let ne = builder.edge(no_blk)
        builder.close(Terminator.BranchOptionalCell(src_p, value.slot, take ye, take ne))
        builder.enter(yes_blk, 1usize)
        let elem = try builder.pop_value(span)
        builder.emit_value(Operation.ConstructOptional(CopyPayload.ReadProduct(dst_p), present(elem.slot)), opt_ty, span)
        let j1 = builder.edge(done)
        builder.close(Terminator.Jump(take j1))
        builder.enter(no_blk)
        builder.emit_value(Operation.ConstructOptional(CopyPayload.ReadProduct(dst_p), none), opt_ty, span)
        let j2 = builder.edge(done)
        builder.close(Terminator.Jump(take j2))
        builder.enter(done)
        return try builder.pop_value(span)
    }
    if let DataType.ReadProductPlace(ep) | DataType.ProductPlace(ep) = expected {
        if value.value_type.is(DataType.Product(ep)) {
            if value.root.is_present() {
                return try builder.read_value(value, span, !expected.is_read_place())
            }
            try builder.address(value, span)
            return try builder.pop_value(span)
        }
        if let DataType.Pointer(pt) = value.value_type, let Pointee.Product(ap) = pt.pointee, ap.is(ep) {
            builder.emit_value(Operation.Ext(ExtOp.make(3u8, expected, value.slot)), expected, span)
            return try builder.pop_value(span)
        }
        if let DataType.RegionProduct(ap, _) = value.value_type, ap.is(ep) {
            builder.emit_value(Operation.LocalStorage(DataType.Product(ap), value.slot), DataType.ProductPlace(ap), span)
            return try builder.pop_value(span)
        }
    }
    if let DataType.Product(ep) = expected {
        if let present(st) = value.value_type.stored_type(), st.is(expected), !owns_value(checked, expected) {
            return try builder.load(value, span)
        }
        if let DataType.Product(ap) = value.value_type, !ep.is(ap) {
            let efields = read checked[ep.module_index].products[ep.index].fields
            let afields = read checked[ap.module_index].products[ap.index].fields
            if efields.len() == afields.len() {
                let raw = try builder.take_value(value, span)
                var parts = with_capacity<usize>(efields.len())
                for fi in 0usize..efields.len() {
                    let fdt = try field_data_type(afields[fi].field_type, span)
                    builder.emit_value(Operation.Project(ap, fi, raw.slot), fdt, span)
                    parts.push((try builder.pop_value(span)).slot)
                }
                builder.emit_value(Operation.Construct(ep, take parts), expected, span)
                if owns_value(checked, expected) { try builder.protect(expected, span) }
                return try builder.pop_value(span)
            }
        }
    }
    if let DataType.ReadByteProduct(src_bp) = value.value_type {
        if expected.is_byte_view() {
            builder.emit_value(Operation.ProjectByteTail(src_bp, value.slot), DataType.BorrowedBytes, span)
            let bv = try builder.pop_value(span)
            if expected.is(DataType.BorrowedBytes) { return bv }
            builder.emit_value(Operation.Ext(ExtOp.make(3u8, expected, bv.slot)), expected, span)
            return try builder.pop_value(span)
        }
        if expected.is_text() || (if let DataType.ReadByteProduct(dst_bp) = expected { !src_bp.is(dst_bp) } else { false }) {
            builder.emit_value(Operation.ProjectByteTail(src_bp, value.slot), DataType.BorrowedBytes, span)
            let bv = try builder.pop_value(span)
            builder.emit_value(Operation.Ext(ExtOp.make(3u8, expected, bv.slot)), expected, span)
            return try builder.pop_value(span)
        }
    }
    if let DataType.ReadByteProduct(_) = expected {
        if value.value_type.is_text() {
            builder.emit_value(Operation.TextBytes(value.slot), DataType.BorrowedBytes, span)
            let bv = try builder.pop_value(span)
            builder.emit_value(Operation.Ext(ExtOp.make(3u8, expected, bv.slot)), expected, span)
            return try builder.pop_value(span)
        }
        if value.value_type.is_byte_view() || (if let DataType.ByteSlicePointer(_) = value.value_type { true } else { false }) {
            builder.emit_value(Operation.Ext(ExtOp.make(3u8, expected, value.slot)), expected, span)
            return try builder.pop_value(span)
        }
    }
    if value.value_type.is_text() && expected.is_byte_view() {
        builder.emit_value(Operation.TextBytes(value.slot), DataType.BorrowedBytes, span)
        let bv = try builder.pop_value(span)
        if expected.is(DataType.BorrowedBytes) { return bv }
        builder.emit_value(Operation.Ext(ExtOp.make(3u8, expected, bv.slot)), expected, span)
        return try builder.pop_value(span)
    }
    if value.value_type.is_byte_view() && expected.is_text() {
        builder.emit_value(Operation.Ext(ExtOp.make(3u8, expected, value.slot)), expected, span)
        return try builder.pop_value(span)
    }
    if let DataType.ByteSlicePointer(_) = value.value_type, expected.is_byte_view() {
        builder.emit_value(Operation.RawToByteSlice(value.slot), DataType.BorrowedBytes, span)
        let bv = try builder.pop_value(span)
        if expected.is(DataType.BorrowedBytes) { return bv }
        builder.emit_value(Operation.Ext(ExtOp.make(3u8, expected, bv.slot)), expected, span)
        return try builder.pop_value(span)
    }
    value
}

fn lower_function(read sources: List<SourceModule>, owner: usize, read expressions: BodyFacts, read signature: frontend.Function,
    read checked: List<CheckedModule>, read arrays: Map<usize, usize>,
    take async_setup: (CoroutinePlan, ProductId, EnumId, DataType?, List<DataType>, DataType)? = none): Function throws LoweringError {
    let source = source_file(sources, owner)
    let parsed = read source.syntax
    let span = parsed.nodes[signature.body.index as usize].span
    let constructed = if signature.result_source.is_none() && parsed.nodes[signature.declaration.index as usize].kind.is(NodeKind.Constructor),
        let DataType.ProductPlace(id) = signature.result {
        present(id)
    } else { none }
    let param_slots = if let present(setup) = async_setup.as_view() { setup.4.len() } else { signature.parameters.len() }
    var local_indices = List<usize?>()
    local_indices.resize(signature.local_count + param_slots, none)
    var split_targets = Set<usize>()
    for (parameter, index) in expressions.split_tuple_places().as_slice() {
        let _ = split_targets.insert(if parameter { signature.local_count + index } else { index })
    }
    var builder = Builder(List<PendingBlock>(), 0usize, List<Value>(), List<LocalValue>(), take local_indices,
        List<Work>(), List<LoopFrame>(), none, List<OwnedRoot>(), take split_targets, Map<usize, usize>(), none)
    let _ = builder.add_block(List<DataType>(), span)
    match take async_setup {
        present((plan, coro_id, poll_enum, body_error, body_params, body_result)) => {
            try init_async_entry(mut builder, expressions, signature, take plan, coro_id, poll_enum,
                body_error, take body_params, body_result, span)
        },
        none => {
            for index in 0usize..signature.parameters.len() {
                let ty = signature.parameters[index]
                if owns_value(checked, ty) {
                    let value = builder.new_root(ty, present(index))
                    try builder.bind_maybe_split(expressions, checked, signature.local_count + index, value, span)
                } else if expressions.parameter_is_taken(index) {
                    builder.emit_value(Operation.Parameter(index), ty, span)
                    let value = try builder.pop_value(span)
                    try builder.bind(expressions, signature.local_count + index, value, span, true)
                }
            }
            for index in 0usize..signature.parameters.len() {
                if !expressions.parameter_is_addressed(index) || signature.parameters[index].as_place().is_none() { continue }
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
            Work.Evaluate(id) => { try evaluate(mut builder, sources, source, expressions, signature, checked, id) },
            Work.MoveLocal(slot) => builder.blocks[builder.current].locals.push(LocalEvent.Move(slot)),
            Work.Borrow(argument, at, writable) => {
                match argument {
                    MutArgument.Local(id, operand) => {
                        let position = try builder.local_position(id, at)
                        let place = builder.locals[position].value
                        if expressions.local_is_taken(id) || place.root.is_present() {
                            builder.blocks[builder.current].locals.push(LocalEvent.Read(id, operand))
                        }
                        let address = try builder.read_value(place, at, writable || expressions.local_is_addressed(id))
                        if address.root.is_none() && address.value_type.stored_type().is_none() && address.value_type.as_place().is_present() {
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
                        builder.emit_value(Operation.StaticAddress(StaticId(index)), DataType.ReadScalarPlace(scalar), at),
                    MutArgument.AtomicPlace(node) => builder.work.push(Work.Evaluate(node)),
                    MutArgument.Projected(id) => {
                        let place = try storage_place(mut builder, source, parsed, checked, expressions, signature, id, writable)
                        builder.values.push(place)
                    },
                    MutArgument.Temporary(id) => {
                        builder.work.push(Work.BorrowTemporary(at))
                        builder.work.push(Work.Evaluate(id))
                    }
                }
            },
            Work.BorrowTemporary(at) => {
                let value = try builder.pop_value(at)
                if value.root.is_present() {
                    let addr = try builder.read_value(value, at)
                    builder.values.push(addr)
                } else if value.value_type.stored_type().is_present() {
                    builder.values.push(value)
                } else if let DataType.ReadByteProduct(_) | DataType.RegionProduct(_, _) = value.value_type {
                    builder.values.push(value)
                } else if value.value_type.is_text() || value.value_type.is_byte_view() {
                    builder.values.push(value)
                } else { try builder.address(value, at) }
            },
            Work.ByteArrayView(site, writable, descriptor, at) => {
                let address = try builder.pop_value(at)
                let present(DataType.Array(array)) = address.value_type.stored_type() else {
                    throw LoweringError.Inconsistent(at)
                }
                let backing = SliceBacking.Temporary(site)
                let ty = if let present(id) = descriptor { DataType.ExclusiveByteDescriptor(id, backing) } else { backing.byte_view(writable) }
                builder.emit_value(Operation.ByteArrayView(site, array.count, address.slot, writable, descriptor), ty, at)
            },
            Work.ByteSliceReborrow(site, parameter, writable, descriptor, at) => {
                let source = try parameter_value(mut builder, expressions, signature, parameter, at)
                let backing = SliceBacking.Temporary(site)
                let ty = if let present(id) = descriptor { DataType.ExclusiveByteDescriptor(id, backing) } else { backing.byte_view(writable) }
                builder.emit_value(Operation.ByteSliceReborrow(site, source.slot, writable, descriptor), ty, at)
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
                builder.emit(Operation.Ext(ExtOp.make(24u8, DataType.Scalar(Scalar.Unit), mv.slot)), Scalar.Unit, at)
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
                let target_ty = if failed { outcome.err.value_type() } else { outcome.ok.value_type() }
                if operand.root.is_none() && !operand.value_type.is(target_ty) {
                    operand = try coerce_value_to(mut builder, checked, operand, target_ty, at)
                }
                let operand = try builder.take_value(operand, at)
                builder.emit_value(Operation.ConstructOutcome(outcome, failed, operand.slot), DataType.Outcome(outcome), at)
                if owns_value(checked, DataType.Outcome(outcome)) { try builder.protect(DataType.Outcome(outcome), at) }
            },
            Work.BlackBox(id) => {
                let at = parsed.nodes[id.index as usize].span
                let present(fact) = expressions.expression(id) else { throw LoweringError.Inconsistent(at) }
                let present(ty) = value_type(fact) else { throw LoweringError.Inconsistent(at) }
                let input = try builder.pop_value(at)
                if !ty.is(input.value_type) { throw LoweringError.Inconsistent(at) }
                let operand = try builder.take_value(input, at)
                builder.emit_value(Operation.BlackBox(ty, operand.slot), ty, at)
                if owns_value(checked, ty) { try builder.protect(ty, at) }
            },
            Work.ConstructPresent(payload, at) => {
                var operand = try builder.pop_value(at)
                if let CopyPayload.ReadProduct(p) = payload {
                    if operand.root.is_present() {
                        operand = try builder.read_value(operand, at, false)
                    } else if operand.value_type.is(DataType.Product(p)) {
                        try builder.address(operand, at)
                        operand = try builder.pop_value(at)
                    }
                } else if let present(st) = operand.value_type.stored_type(), st.is(payload.value_type()) {
                    builder.emit_value(Operation.Ext(ExtOp.make(5u8, payload.value_type(), operand.slot)), payload.value_type(), at)
                    operand = try builder.pop_value(at)
                } else if operand.root.is_none() && !operand.value_type.is(payload.value_type()) {
                    operand = try coerce_value_to(mut builder, checked, operand, payload.value_type(), at)
                }
                let operand = try builder.take_value(operand, at)
                let ty = DataType.Optional(payload)
                builder.emit_value(Operation.ConstructOptional(payload, present(operand.slot)), ty, at)
                if owns_value(checked, ty) { try builder.protect(ty, at) }
            },
            Work.BindPayload(id, at) => {
                let payload = try builder.pop_value(at)
                let stored = if expressions.local_is_addressed(id) && payload.value_type.stored_type().is_none() && payload.value_type.as_place().is_present() {
                    try builder.address(payload, at)
                    try builder.pop_value(at)
                } else { payload }
                try builder.bind(expressions, id, stored, at)
            },
            Work.BindOwnedPayload(id, root, at) => {
                let value = Value(0usize, builder.owned[root].value_type, present(root))
                if let present(index) = id { try builder.bind_maybe_split(expressions, checked, index, value, at) }
                else { builder.drop_value(value, at) }
            },
            Work.BindTuplePattern(id) => {
                let input = try builder.pop_value(parsed.nodes[id.index as usize].span)
                try lower_tuple_pattern(mut builder, source, parsed, expressions, checked, id, input)
            },
            Work.BindNestedPattern(pat_id, missed_blk, owned_root, mark, scope_node) => {
                let at = parsed.nodes[pat_id.index as usize].span
                let input = if let present(r) = owned_root {
                    Value(0usize, builder.owned[r].value_type, present(r))
                } else {
                    try builder.pop_value(at)
                }
                try lower_nested_pattern(mut builder, source, parsed, expressions, checked, pat_id, input, missed_blk, mark, scope_node)
            },
            Work.BindOwnedTuplePattern(id, root) => {
                let input = Value(0usize, builder.owned[root].value_type, present(root))
                try lower_tuple_pattern(mut builder, source, parsed, expressions, checked, id, input)
            },
            Work.Bind(id) => {
                let at = parsed.nodes[id.index as usize].span
                let value = try builder.pop_value(at)
                let present(fact) = expressions.expression(id) else { throw LoweringError.Inconsistent(at) }
                match fact.binding {
                    present(Binding.Local(slot)) => {
                        let addressable = value.root.is_none() && value.value_type.as_place().is_present()
                        let stored = if expressions.local_is_addressed(slot) && addressable {
                            try builder.address(value, at)
                            try builder.pop_value(at)
                        } else { value }
                        try builder.bind_maybe_split(expressions, checked, slot, stored, at)
                    },
                    present(Binding.TuplePattern) => {
                        let pattern = child(parsed, parsed.nodes[id.index as usize], 0usize)
                        try lower_tuple_pattern(mut builder, source, parsed, expressions, checked, pattern, value)
                    },
                    present(Binding.LetElse) => {
                        try lower_let_else(mut builder, source, parsed, expressions, checked, id, value, at, signature.body)
                        continue
                    },
                    none => builder.drop_value(value, at),
                    _ => { throw LoweringError.Inconsistent(at) }
                }
                builder.emit(Operation.Unit, Scalar.Unit, at)
            },
            Work.Assembly(id) => {
                let item = parsed.nodes[id.index as usize]
                let at = item.span
                let success(spec) = take capture frontend.assembly.describe(source, item) else {
                    throw LoweringError.Inconsistent(at)
                }
                var outputs = with_capacity<(Scalar, AssemblyRegister)>(spec.outputs.len())
                var destinations = with_capacity<(usize, Scalar)>(spec.outputs.len())
                for (id, register) in spec.outputs.as_slice() {
                    let present(fact) = expressions.expression(id) else { throw LoweringError.Inconsistent(at) }
                    let present(Binding.Local(slot)) = fact.binding else { throw LoweringError.Inconsistent(at) }
                    let present(scalar) = fact.scalar else { throw LoweringError.Inconsistent(at) }
                    let position = try builder.local_position(slot, at)
                    outputs.push((scalar, register))
                    destinations.push((position, scalar))
                    if expressions.local_is_taken(slot) { builder.blocks[builder.current].locals.push(LocalEvent.Initialize(slot)) }
                }
                var inputs = with_capacity<(usize, Scalar, AssemblyRegister, usize?)>(spec.inputs.len())
                var input = spec.inputs.len()
                while input > 0usize {
                    input -= 1usize
                    let value = try builder.pop_value(at)
                    inputs.push((value.slot, try value.scalar(at), spec.inputs[input].1, spec.inputs[input].2))
                }
                inputs.reverse()
                builder.emit(Operation.InlineAssembly(Assembly(take spec.template, take inputs, take outputs, spec.options)),
                    Scalar.Unit, at)
                let emitted = builder.values.last().or_panic().slot
                for output in 0usize..destinations.len() {
                    let scalar = destinations[output].1
                    builder.emit(Operation.AssemblyOutput(emitted, output), scalar, at)
                }
                var output = destinations.len()
                while output > 0usize {
                    output -= 1usize
                    let value = try builder.pop_value(at)
                    let position = destinations[output].0
                    let destination = builder.locals[position].value
                    if let present(st) = destination.value_type.stored_type() {
                        if owns_value(checked, st) {
                            var raw = try builder.take_value(value, at)
                            if let present(rst) = raw.value_type.stored_type() {
                                builder.emit_value(Operation.Ext(ExtOp.make(5u8, rst, raw.slot)), rst, at)
                                raw = try builder.pop_value(at)
                            }
                            builder.emit(Operation.Ext(ExtOp.make(6u8, raw.value_type, destination.slot, raw.slot)), Scalar.Unit, at)
                            let _ = try builder.pop_value(at)
                        } else { try builder.store(destination, value, at) }
                    } else { builder.locals[position].value = value }
                }
            },
            Work.Assign(id) => {
                let item = parsed.nodes[id.index as usize]
                let at = item.span
                let present(fact) = expressions.expression(id) else { throw LoweringError.Inconsistent(at) }
                if let present(Binding.ListIndex(product)) = fact.binding {
                    let idx_val = try builder.pop_value(at)
                    let val = try builder.pop_value(at)
                    var target = child(parsed, item, 0usize)
                    while parsed.nodes[target.index as usize].kind.is(NodeKind.Group) {
                        target = child(parsed, parsed.nodes[target.index as usize], 0usize)
                    }
                    let base_id = child(parsed, parsed.nodes[target.index as usize], 0usize)
                    let base = try storage_place(mut builder, source, parsed, checked, expressions, signature, base_id)
                    let ptr_ty = checked[product.module_index].products[product.index].fields[0usize].field_type
                    let ptr_dt = try field_data_type(ptr_ty, at)
                    builder.emit_value(Operation.LoadField(product, 0usize, base.slot), ptr_dt, at)
                    let ptr_val = try builder.pop_value(at)
                    var raw_val = try builder.take_value(val, at)
                    if let present(rst) = raw_val.value_type.stored_type() {
                        builder.emit_value(Operation.Ext(ExtOp.make(5u8, rst, raw_val.slot)), rst, at)
                        raw_val = try builder.pop_value(at)
                    }
                    builder.emit_value(Operation.Ext(ExtOp.make(4u8, raw_val.value_type, ptr_val.slot, idx_val.slot)), ptr_dt, at)
                    let elem_ptr = try builder.pop_value(at)
                    builder.emit(Operation.Ext(ExtOp.make(6u8, raw_val.value_type, elem_ptr.slot, raw_val.slot)), Scalar.Unit, at)
                    continue
                }
                let element = if let present(Binding.ArrayIndex(_) | Binding.MutableSliceIndex) = fact.binding {
                    present(try builder.pop_value(at))
                } else { none }
                let right = try builder.pop_value(at)
                if let present(Binding.LoadField(owner, member)) = fact.binding {
                    var target = child(parsed, item, 0usize)
                    while parsed.nodes[target.index as usize].kind.is(NodeKind.Group) {
                        target = child(parsed, parsed.nodes[target.index as usize], 0usize)
                    }
                    let base = try storage_place(mut builder, source, parsed, checked, expressions, signature, child(parsed, parsed.nodes[target.index as usize], 0usize), true)
                    let raw_right = try builder.take_value(right, at)
                    builder.emit(Operation.Ext(ExtOp(17u8, 0u8, 1u8, Scalar.Unit, owner.module_index, owner.index, base.slot, raw_right.slot, member)), Scalar.Unit, at)
                    continue
                }
                if let present(Binding.ReplaceOptionalCell(storage, payload)) = fact.binding {
                    let present(root) = right.root else { throw LoweringError.Inconsistent(at) }
                    let pointer = try optional_cell_pointer(mut builder, storage, payload, at)
                    builder.emit(Operation.ReplaceOptionalCell(payload, pointer.slot, root), Scalar.Unit, at)
                    continue
                }
                if let present(Binding.InitializeResultField(product, member)) = fact.binding {
                    if right.value_type.is_read_place() { throw LoweringError.Unsupported(at) }
                    var raw = try builder.take_value(right, at)
                    if let DataType.ProductPlace(rp) = raw.value_type {
                        let fty = try field_data_type(checked[product.module_index].products[product.index].fields[member].field_type, at)
                        if fty.is(DataType.Product(rp)) {
                            builder.emit_value(Operation.Ext(ExtOp.make(5u8, fty, raw.slot)), fty, at)
                            raw = try builder.pop_value(at)
                        }
                    }
                    builder.emit(Operation.InitializeResultField(product, member, raw.slot), Scalar.Unit, at)
                    continue
                }
                if right.root.is_present(), let present(Binding.ProjectPlace(owner, member) | Binding.Project(owner, member)) = fact.binding {
                    var target = child(parsed, item, 0usize)
                    while parsed.nodes[target.index as usize].kind.is(NodeKind.Group) {
                        target = child(parsed, parsed.nodes[target.index as usize], 0usize)
                    }
                    let base = try storage_place(mut builder, source, parsed, checked, expressions, signature, child(parsed, parsed.nodes[target.index as usize], 0usize), true)
                    let raw_right = try builder.take_value(right, at)
                    builder.emit(Operation.Ext(ExtOp(17u8, 0u8, 1u8, Scalar.Unit, owner.module_index, owner.index, base.slot, raw_right.slot, member)), Scalar.Unit, at)
                    continue
                }
                let position = if let present(Binding.Local(slot)) = fact.binding {
                    present(try builder.local_position(slot, at))
                } else { none }
                let destination = if let present(place) = element { place }
                    else if let present(index) = position { builder.locals[index].value }
                    else if let present(Binding.Parameter(index)) = fact.binding {
                        builder.emit_value(Operation.Parameter(index), signature.parameters[index], at)
                        try builder.pop_value(at)
                    } else if let present(Binding.ProjectPlace(_, _) | Binding.Project(_, _)) = fact.binding {
                        try storage_place(mut builder, source, parsed, checked, expressions, signature, child(parsed, item, 0usize), true)
                    } else if parsed.nodes[child(parsed, item, 0usize).index as usize].kind.is(NodeKind.Field) {
                        let base_f = child(parsed, item, 0usize)
                        let f_node = parsed.nodes[base_f.index as usize]
                        let owner_place = try storage_place(mut builder, source, parsed, checked, expressions, signature, child(parsed, f_node, 0usize), true)
                        if let present(ff) = expressions.expression(base_f),
                            let present(Binding.Project(owner, member) | Binding.ProjectPlace(owner, member) | Binding.LoadField(owner, member)) = ff.binding {
                            let raw_right = try builder.take_value(right, at)
                            builder.emit(Operation.Ext(ExtOp(17u8, 0u8, 1u8, Scalar.Unit, owner.module_index, owner.index, owner_place.slot, raw_right.slot, member)), Scalar.Unit, at)
                            continue
                        }
                        throw LoweringError.Inconsistent(at)
                    } else { throw LoweringError.Inconsistent(at) }
                let spelling = try operator(source, item)
                if let present(Binding.Local(slot)) = fact.binding {
                    if spelling != b"=" {
                        let target = parsed.nodes[child(parsed, item, 0usize).index as usize].span
                        builder.blocks[builder.current].locals.push(LocalEvent.Read(slot, target))
                    }
                    builder.blocks[builder.current].locals.push(LocalEvent.Initialize(slot))
                }
                let value = if spelling == b"=" { right } else {
                    let left = try builder.load(destination, at)
                    let operation = try binary(read spelling[0usize..spelling.len() - 1usize], left, right, at)
                    builder.emit(take operation, try left.scalar(at), at)
                    try builder.pop_value(at)
                }
                if let present(dest_root) = destination.root {
                    if value.root != present(dest_root) {
                        builder.blocks[builder.current].instructions.push(Instruction(Operation.DropOwned(dest_root), at))
                        let raw = try builder.take_value(value, at)
                        builder.blocks[builder.current].instructions.push(Instruction(Operation.InitOwned(dest_root, raw.slot), at))
                    }
                } else if let DataType.Pointer(_) = destination.value_type {
                    let raw = try builder.take_value(value, at)
                    builder.emit(Operation.Ext(ExtOp.make(6u8, raw.value_type, destination.slot, raw.slot)), Scalar.Unit, at)
                    let _ = try builder.pop_value(at)
                } else if let present(st) = destination.value_type.stored_type() {
                    if owns_value(checked, st) {
                        var raw = try builder.take_value(value, at)
                        if let present(rst) = raw.value_type.stored_type() {
                            builder.emit_value(Operation.Ext(ExtOp.make(5u8, rst, raw.slot)), rst, at)
                            raw = try builder.pop_value(at)
                        }
                        builder.emit(Operation.Ext(ExtOp.make(6u8, raw.value_type, destination.slot, raw.slot)), Scalar.Unit, at)
                        let _ = try builder.pop_value(at)
                    } else { try builder.store(destination, value, at) }
                } else if let present(index) = position { builder.locals[index].value = value }
                else { throw LoweringError.Inconsistent(at) }
                builder.emit(Operation.Unit, Scalar.Unit, at)
            },
            Work.Enter(block) => builder.enter(block),
            Work.Jump(block) => {
                let result = builder.blocks[block].result_root
                let at = builder.blocks[block].span
                if let present(owner) = result, let present(root) = owner.root {
                    let value = try builder.pop_value(at)
                    var raw = try builder.take_value(value, at)
                    if let DataType.Product(ep) = owner.value_type, let DataType.Product(ap) = raw.value_type, !ep.is(ap) {
                        let efields = read checked[ep.module_index].products[ep.index].fields
                        let afields = read checked[ap.module_index].products[ap.index].fields
                        if efields.len() == afields.len() {
                            var parts = with_capacity<usize>(efields.len())
                            for fi in 0usize..efields.len() {
                                let fdt = try field_data_type(afields[fi].field_type, at)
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
                            let unpacked = if exp_ty.stored_type().is_present() {
                                try builder.read_value(popped, at, !exp_ty.is_read_place())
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
            Work.Binary(id) => {
                let item = parsed.nodes[id.index as usize]
                let at = item.span
                let right = try builder.pop_value(at)
                let left = try builder.pop_value(at)
                let present(fact) = expressions.expression(id) else { throw LoweringError.Inconsistent(at) }
                let present(scalar) = fact.scalar else { throw LoweringError.Inconsistent(at) }
                let op = try operator(source, item)
                if (op == b"==" || op == b"!=") && (left.value_type.is_byte_view() || left.value_type.is_text()) {
                    try lower_bytes_eq(mut builder, left, right, op == b"==", at)
                    continue
                }
                if (op == b"<" || op == b"<=" || op == b">" || op == b">=") && (left.value_type.is_byte_view() || left.value_type.is_text()) {
                    let lhs = if left.value_type.is_text() {
                        builder.emit_value(Operation.TextBytes(left.slot), DataType.BorrowedBytes, at)
                        try builder.pop_value(at)
                    } else { left }
                    let rhs = if right.value_type.is_text() {
                        builder.emit_value(Operation.TextBytes(right.slot), DataType.BorrowedBytes, at)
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
                    let done = builder.continuation(present(DataType.Scalar(Scalar.Bool)), at)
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
                    builder.emit_value(Operation.SliceIndex(s_lhs.slot, s_i.slot, Scalar.Usize, DataType.Scalar(Scalar.U8), false), DataType.Scalar(Scalar.U8), at)
                    let lb = try builder.pop_value(at)
                    builder.emit_value(Operation.SliceIndex(s_rhs.slot, s_i.slot, Scalar.Usize, DataType.Scalar(Scalar.U8), false), DataType.Scalar(Scalar.U8), at)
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
                    continue
                }
                if (op == b"==" || op == b"!="), let DataType.ReadByteProduct(lp) = left.value_type, let DataType.ReadByteProduct(rp) = right.value_type {
                    builder.emit_value(Operation.ProjectByteTail(lp, left.slot), DataType.BorrowedBytes, at)
                    let lb = try builder.pop_value(at)
                    builder.emit_value(Operation.ProjectByteTail(rp, right.slot), DataType.BorrowedBytes, at)
                    let rb = try builder.pop_value(at)
                    try lower_bytes_eq(mut builder, lb, rb, op == b"==", at)
                    continue
                }
                if (op == b"==" || op == b"!="), let present(DataType.Scalar(sc)) = left.value_type.slice_element() {
                    let want_eq = op == b"=="
                    builder.emit(Operation.SliceLength(left.slot), Scalar.Usize, at)
                    let llen = try builder.pop_value(at)
                    builder.emit(Operation.SliceLength(right.slot), Scalar.Usize, at)
                    let rlen = try builder.pop_value(at)
                    builder.emit(Operation.Compare(Comparison.Equal, Scalar.Usize, llen.slot, rlen.slot), Scalar.Bool, at)
                    let same_len = try builder.pop_value(at)
                    let done = builder.continuation(present(DataType.Scalar(Scalar.Bool)), at)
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
                    builder.emit_value(Operation.SliceIndex(s_lhs.slot, s_i.slot, Scalar.Usize, DataType.Scalar(sc), false), DataType.Scalar(sc), at)
                    let lb = try builder.pop_value(at)
                    builder.emit_value(Operation.SliceIndex(s_rhs.slot, s_i.slot, Scalar.Usize, DataType.Scalar(sc), false), DataType.Scalar(sc), at)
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
                    continue
                }
                if (op == b"==" || op == b"!="), let present(DataType.Product(elem_p)) = left.value_type.slice_element() {
                    let want_eq = op == b"=="
                    builder.emit(Operation.SliceLength(left.slot), Scalar.Usize, at)
                    let llen = try builder.pop_value(at)
                    builder.emit(Operation.SliceLength(right.slot), Scalar.Usize, at)
                    let rlen = try builder.pop_value(at)
                    builder.emit(Operation.Compare(Comparison.Equal, Scalar.Usize, llen.slot, rlen.slot), Scalar.Bool, at)
                    let same_len = try builder.pop_value(at)
                    let done = builder.continuation(present(DataType.Scalar(Scalar.Bool)), at)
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
                    builder.emit_value(Operation.Ext(ExtOp(21u8, 0u8, 1u8, Scalar.Unit, elem_p.module_index, elem_p.index, s_lhs.slot, s_i.slot, 0usize)), DataType.ReadProductPlace(elem_p), at)
                    var lp = try builder.pop_value(at)
                    builder.emit_value(Operation.Ext(ExtOp(21u8, 0u8, 1u8, Scalar.Unit, elem_p.module_index, elem_p.index, s_rhs.slot, s_i.slot, 0usize)), DataType.ReadProductPlace(elem_p), at)
                    var rp = try builder.pop_value(at)
                    var cur_p = elem_p
                    var found_list: ProductId? = none
                    var depth = 0usize
                    while depth < 4usize {
                        let cf = read checked[cur_p.module_index].products[cur_p.index].fields
                        if cf.len() == 4usize, let FieldType.ThinPointer(_, Pointee.Scalar(Scalar.U8)) = cf[0usize].field_type {
                            found_list = present(cur_p)
                            break
                        }
                        if cf.len() == 1usize, let FieldType.Product(inner) = cf[0usize].field_type {
                            cur_p = inner
                            depth += 1usize
                        } else { break }
                    }
                    let b_eq = if let present(list_p) = found_list {
                        var walk_p = elem_p
                        while !walk_p.is(list_p) {
                            let FieldType.Product(inner) = checked[walk_p.module_index].products[walk_p.index].fields[0usize].field_type else { break }
                            builder.emit_value(Operation.ProjectStorage(walk_p, 0usize, lp.slot), DataType.ReadProductPlace(inner), at)
                            lp = try builder.pop_value(at)
                            builder.emit_value(Operation.ProjectStorage(walk_p, 0usize, rp.slot), DataType.ReadProductPlace(inner), at)
                            rp = try builder.pop_value(at)
                            walk_p = inner
                        }
                        let ptr_dt = try field_data_type(checked[list_p.module_index].products[list_p.index].fields[0usize].field_type, at)
                        builder.emit_value(Operation.LoadField(list_p, 0usize, lp.slot), ptr_dt, at)
                        let lptr = try builder.pop_value(at)
                        builder.emit_value(Operation.LoadField(list_p, 1usize, lp.slot), DataType.Scalar(Scalar.Usize), at)
                        let l_len = try builder.pop_value(at)
                        builder.emit_value(Operation.Ext(ExtOp.make(8u8, DataType.BorrowedBytes, lptr.slot, l_len.slot)), DataType.BorrowedBytes, at)
                        let lbytes = try builder.pop_value(at)
                        builder.emit_value(Operation.LoadField(list_p, 0usize, rp.slot), ptr_dt, at)
                        let rptr = try builder.pop_value(at)
                        builder.emit_value(Operation.LoadField(list_p, 1usize, rp.slot), DataType.Scalar(Scalar.Usize), at)
                        let r_len = try builder.pop_value(at)
                        builder.emit_value(Operation.Ext(ExtOp.make(8u8, DataType.BorrowedBytes, rptr.slot, r_len.slot)), DataType.BorrowedBytes, at)
                        let rbytes = try builder.pop_value(at)
                        try lower_bytes_eq(mut builder, lbytes, rbytes, true, at)
                        try builder.pop_value(at)
                    } else {
                        builder.emit(Operation.Boolean(true), Scalar.Bool, at)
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
                    continue
                }
                if (op == b"==" || op == b"!="), let present(p) = match left.value_type {
                    DataType.Product(p) | DataType.ReadProductPlace(p) | DataType.ProductPlace(p) => present(p),
                    _ => none
                } {
                    let want_eq = op == b"=="
                    let fields = read checked[p.module_index].products[p.index].fields
                    let mut_list_p = {
                        var cur_p = p
                        var found_list: ProductId? = none
                        var depth = 0usize
                        while depth < 4usize {
                            let cf = read checked[cur_p.module_index].products[cur_p.index].fields
                            if cf.len() == 4usize, let FieldType.ThinPointer(_, Pointee.Scalar(Scalar.U8)) = cf[0usize].field_type {
                                found_list = present(cur_p)
                                break
                            }
                            if cf.len() == 1usize, let FieldType.Product(inner) = cf[0usize].field_type {
                                cur_p = inner
                                depth += 1usize
                            } else { break }
                        }
                        found_list
                    }
                    if let present(list_p) = mut_list_p {
                        var lp = if left.root.is_present() { try builder.read_value(left, at, false) } else { left }
                        var rp = if right.root.is_present() { try builder.read_value(right, at, false) } else { right }
                        var cur_p = p
                        while !cur_p.is(list_p) {
                            let FieldType.Product(inner) = checked[cur_p.module_index].products[cur_p.index].fields[0usize].field_type else { break }
                            builder.emit_value(Operation.ProjectStorage(cur_p, 0usize, lp.slot), DataType.ReadProductPlace(inner), at)
                            lp = try builder.pop_value(at)
                            builder.emit_value(Operation.ProjectStorage(cur_p, 0usize, rp.slot), DataType.ReadProductPlace(inner), at)
                            rp = try builder.pop_value(at)
                            cur_p = inner
                        }
                        let ptr_dt = try field_data_type(checked[list_p.module_index].products[list_p.index].fields[0usize].field_type, at)
                        builder.emit_value(Operation.LoadField(list_p, 0usize, lp.slot), ptr_dt, at)
                        let lptr = try builder.pop_value(at)
                        builder.emit_value(Operation.LoadField(list_p, 1usize, lp.slot), DataType.Scalar(Scalar.Usize), at)
                        let llen = try builder.pop_value(at)
                        builder.emit_value(Operation.Ext(ExtOp.make(8u8, DataType.BorrowedBytes, lptr.slot, llen.slot)), DataType.BorrowedBytes, at)
                        let lbytes = try builder.pop_value(at)
                        builder.emit_value(Operation.LoadField(list_p, 0usize, rp.slot), ptr_dt, at)
                        let rptr = try builder.pop_value(at)
                        builder.emit_value(Operation.LoadField(list_p, 1usize, rp.slot), DataType.Scalar(Scalar.Usize), at)
                        let rlen = try builder.pop_value(at)
                        builder.emit_value(Operation.Ext(ExtOp.make(8u8, DataType.BorrowedBytes, rptr.slot, rlen.slot)), DataType.BorrowedBytes, at)
                        let rbytes = try builder.pop_value(at)
                        try lower_bytes_eq(mut builder, lbytes, rbytes, want_eq, at)
                        let res = try builder.pop_value(at)
                        builder.drop_value(left, at)
                        builder.drop_value(right, at)
                        builder.values.push(res)
                        continue
                    }
                    var all_scalar = !fields.is_empty()
                    for f in fields.as_slice() {
                        if let FieldType.Scalar(_) = f.field_type {} else { all_scalar = false; break }
                    }
                    if all_scalar {
                        let l_is_place = left.value_type.stored_type().is_present()
                        let r_is_place = right.value_type.stored_type().is_present()
                        var acc: Value? = none
                        for fi in 0usize..fields.len() {
                            let FieldType.Scalar(sc) = fields[fi].field_type else { throw LoweringError.Inconsistent(at) }
                            if l_is_place { builder.emit_value(Operation.LoadField(p, fi, left.slot), DataType.Scalar(sc), at) }
                            else { builder.emit_value(Operation.Project(p, fi, left.slot), DataType.Scalar(sc), at) }
                            let lf = try builder.pop_value(at)
                            if r_is_place { builder.emit_value(Operation.LoadField(p, fi, right.slot), DataType.Scalar(sc), at) }
                            else { builder.emit_value(Operation.Project(p, fi, right.slot), DataType.Scalar(sc), at) }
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
                        continue
                    }
                }
                if (op == b"==" || op == b"!="), let DataType.Optional(payload) = left.value_type, left.root.is_none(), right.root.is_none() {
                    let want_eq = op == b"=="
                    let done = builder.continuation(present(DataType.Scalar(Scalar.Bool)), at)
                    let base_vals = builder.values.len()
                    builder.values.push(right)
                    let l_some = builder.continuation(present(payload.value_type()), at)
                    let l_none = builder.continuation(none, at)
                    let l_some_e = builder.edge(l_some)
                    let l_none_e = builder.edge(l_none)
                    builder.values.truncate(base_vals)
                    builder.close(Terminator.SwitchOptional(payload, left.slot, take l_some_e, take l_none_e))
                    builder.enter(l_none)
                    let rn0 = builder.values[base_vals]
                    builder.values.truncate(base_vals)
                    let rn_some = builder.continuation(present(payload.value_type()), at)
                    let rn_none = builder.continuation(none, at)
                    let e_rns = builder.edge(rn_some)
                    let e_rnn = builder.edge(rn_none)
                    builder.close(Terminator.SwitchOptional(payload, rn0.slot, take e_rns, take e_rnn))
                    builder.enter(rn_some)
                    let _ = try builder.pop_value(at)
                    builder.emit(Operation.Boolean(!want_eq), Scalar.Bool, at)
                    let j1 = builder.edge(done)
                    builder.close(Terminator.Jump(take j1))
                    builder.enter(rn_none)
                    builder.emit(Operation.Boolean(want_eq), Scalar.Bool, at)
                    let j2 = builder.edge(done)
                    builder.close(Terminator.Jump(take j2))
                    builder.enter(l_some)
                    let lv = try builder.pop_value(at)
                    let rs0 = builder.values[base_vals]
                    builder.values.truncate(base_vals)
                    let rs_none = builder.continuation(none, at)
                    builder.values.push(lv)
                    let rs_some = builder.continuation(present(payload.value_type()), at)
                    let e_rss = builder.edge(rs_some)
                    builder.values.truncate(base_vals)
                    let e_rsn = builder.edge(rs_none)
                    builder.close(Terminator.SwitchOptional(payload, rs0.slot, take e_rss, take e_rsn))
                    builder.enter(rs_none)
                    builder.emit(Operation.Boolean(!want_eq), Scalar.Bool, at)
                    let j3 = builder.edge(done)
                    builder.close(Terminator.Jump(take j3))
                    builder.enter(rs_some)
                    let rv = try builder.pop_value(at)
                    let lv2 = builder.values[base_vals]
                    builder.values.truncate(base_vals)
                    if let DataType.Scalar(sc) = lv2.value_type {
                        let cmp = if want_eq { Comparison.Equal } else { Comparison.NotEqual }
                        builder.emit(Operation.Compare(cmp, sc, lv2.slot, rv.slot), Scalar.Bool, at)
                    } else if let DataType.Enumeration(owner) = lv2.value_type,
                        let present(tag) = checked[owner.module_index].enumerations[owner.index].representation.tag() {
                        builder.emit(Operation.Cast(tag, tag, lv2.slot), tag, at)
                        let lt = try builder.pop_value(at)
                        builder.emit(Operation.Cast(tag, tag, rv.slot), tag, at)
                        let rt = try builder.pop_value(at)
                        let cmp = if want_eq { Comparison.Equal } else { Comparison.NotEqual }
                        builder.emit(Operation.Compare(cmp, tag, lt.slot, rt.slot), Scalar.Bool, at)
                    } else {
                        builder.emit(Operation.Boolean(want_eq), Scalar.Bool, at)
                    }
                    let j4 = builder.edge(done)
                    builder.close(Terminator.Jump(take j4))
                    builder.enter(done)
                    continue
                }
                if (op == b"==" || op == b"!="), let DataType.Enumeration(owner) = left.value_type {
                    let enum_def = read checked[owner.module_index].enumerations[owner.index]
                    if let present(tag) = enum_def.representation.tag() {
                        builder.emit(Operation.Cast(tag, tag, left.slot), tag, at)
                        let l_tag = try builder.pop_value(at)
                        builder.emit(Operation.Cast(tag, tag, right.slot), tag, at)
                        let r_tag = try builder.pop_value(at)
                        let cmp = if op == b"==" { Comparison.Equal } else { Comparison.NotEqual }
                        builder.emit(Operation.Compare(cmp, tag, l_tag.slot, r_tag.slot), Scalar.Bool, at)
                        continue
                    }
                }
                let operation = try binary(op, left, right, at)
                builder.emit(take operation, scalar, at)
            },
            Work.Negate(span) => {
                let operand = try builder.pop_value(span)
                let scalar = try operand.scalar(span)
                if scalar.is_float() {
                    builder.emit(Operation.Negate(scalar, operand.slot), scalar, span)
                } else {
                    if !scalar.is_signed() { throw LoweringError.Inconsistent(span) }
                    builder.emit(Operation.Integer(scalar, 0u128), scalar, span)
                    let zero = try builder.pop_value(span)
                    builder.emit(Operation.Arithmetic(Arithmetic.Subtract, scalar, zero.slot, operand.slot), scalar, span)
                }
            },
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
            Work.Cast(id) => {
                let span = parsed.nodes[id.index as usize].span
                let operand = try builder.pop_value(span)
                let present(fact) = expressions.expression(id) else { throw LoweringError.Inconsistent(span) }
                let present(target) = fact.scalar else { throw LoweringError.Inconsistent(span) }
                if let present(Binding.EnumCast(enum_id)) = fact.binding {
                    let present(rep) = checked[enum_id.module_index].enumerations[enum_id.index].representation.tag() else {
                        throw LoweringError.Inconsistent(span)
                    }
                    builder.emit(Operation.Cast(rep, target, operand.slot), target, span)
                } else {
                    builder.emit(Operation.Cast(try operand.scalar(span), target, operand.slot), target, span)
                }
            },
            Work.Call(id, count) => {
                let item = parsed.nodes[id.index as usize]
                let present(fact) = expressions.expression(id) else { throw LoweringError.Inconsistent(item.span) }
                let first_variadic = if let present(Binding.Function(target)) = fact.binding,
                    let present(symbol) = checked[target.module_index].functions[target.index].c_symbol.as_view(),
                    symbol.variadic { checked[target.module_index].functions[target.index].parameters.len() }
                    else { count }
                if first_variadic > count { throw LoweringError.Inconsistent(item.span) }
                var variadic = with_capacity<DataType>(count - first_variadic)
                var arguments = with_capacity<usize>(count)
                arguments.resize(count, 0usize)
                var owned_arguments = List<(usize, Value)>()
                var temp_borrowed_roots = List<usize>()
                var temp_forget_roots = List<usize>()
                var index = count
                let call_target_opt = match fact.binding {
                    present(Binding.Function(t) | Binding.ValueReceiverCall(t) | Binding.ThrowingCall(t, _, _) | Binding.CaptureCall(t, _, _)) => present(t),
                    _ => none
                }
                var param_map = with_capacity<usize>(count)
                for i in 0usize..count { param_map.push(i) }
                var any_named = false
                if item.kind.is(NodeKind.Call), let present(t) = call_target_opt {
                    let args_node = parsed.nodes[child(parsed, item, 1usize).index as usize]
                    let supplied_n = (args_node.children.end - args_node.children.begin) as usize
                    let recv_off = if count > supplied_n { count - supplied_n } else { 0usize }
                    for ai in 0usize..supplied_n {
                        let raw_arg = parsed.children[args_node.children.begin as usize + ai]
                        if parsed.nodes[raw_arg.index as usize].kind.is(NodeKind.NamedArgument) {
                            any_named = true
                            break
                        }
                    }
                    if any_named {
                        let pnames = callee_param_names(sources, checked, t.module_index, t.index)
                        for ai in 0usize..supplied_n {
                            let raw_arg = parsed.children[args_node.children.begin as usize + ai]
                            if parsed.nodes[raw_arg.index as usize].kind.is(NodeKind.NamedArgument) {
                                let lbl_node = parsed.nodes[child(parsed, parsed.nodes[raw_arg.index as usize], 0usize).index as usize]
                                let lbl = read source.bytes.as_slice()[lbl_node.span.begin as usize..lbl_node.span.end as usize]
                                for pi in 0usize..pnames.len() {
                                    if pnames[pi].as_slice() == lbl {
                                        param_map[recv_off + ai] = pi
                                        break
                                    }
                                }
                            }
                        }
                    }
                }
                while index > 0usize {
                    index -= 1usize
                    let target_idx = param_map[index]
                    let value = try builder.pop_value(item.span)
                    if index >= first_variadic {
                        if value.root.is_present() { throw LoweringError.Inconsistent(item.span) }
                        arguments[index] = value.slot
                        variadic.push(value.value_type)
                    } else if value.root.is_present() { owned_arguments.push((index, value)) }
                    else if let present(t) = call_target_opt,
                        target_idx < checked[t.module_index].functions[t.index].parameters.len(),
                        let present(coerced) = try coerce_call_arg(mut builder, checked, value, checked[t.module_index].functions[t.index].parameters[target_idx], id.index, item.span, mut temp_forget_roots) {
                        arguments[index] = coerced.slot
                    } else if let present(t) = call_target_opt,
                        target_idx < checked[t.module_index].functions[t.index].parameters.len(),
                        checked[t.module_index].functions[t.index].parameters[target_idx].stored_type().is_present(),
                        value.value_type.stored_type().is_none(), value.value_type.as_place().is_present() {
                        let pty = checked[t.module_index].functions[t.index].parameters[target_idx]
                        if owns_value(checked, value.value_type) {
                            let root_v = builder.new_root(value.value_type)
                            let present(r_idx) = root_v.root else { throw LoweringError.Inconsistent(item.span) }
                            builder.blocks[builder.current].instructions.push(Instruction(Operation.InitOwned(r_idx, value.slot), item.span))
                            temp_borrowed_roots.push(r_idx)
                            let borrowed = try builder.read_value(root_v, item.span, !pty.is_read_place())
                            arguments[index] = borrowed.slot
                        } else {
                            try builder.address(value, item.span)
                            let addr = try builder.pop_value(item.span)
                            arguments[index] = addr.slot
                        }
                    } else if let present(t) = call_target_opt,
                        target_idx < checked[t.module_index].functions[t.index].parameters.len(),
                        checked[t.module_index].functions[t.index].parameters[target_idx].stored_type().is_none(),
                        let present(st) = value.value_type.stored_type(), !owns_value(checked, st) {
                        let loaded = try builder.load(value, item.span)
                        arguments[index] = loaded.slot
                    } else if let present(Binding.Construct(prod)) = fact.binding,
                        index < checked[prod.module_index].products[prod.index].fields.len() {
                        let fdt = try field_data_type(checked[prod.module_index].products[prod.index].fields[index].field_type, item.span)
                        if let present(coerced) = try coerce_call_arg(mut builder, checked, value, fdt, id.index, item.span, mut temp_forget_roots) {
                            arguments[index] = coerced.slot
                        } else if let present(st) = value.value_type.stored_type(), !owns_value(checked, st), fdt.stored_type().is_none() {
                            let loaded = try builder.load(value, item.span)
                            arguments[index] = loaded.slot
                        } else { arguments[index] = value.slot }
                    } else if let present(Binding.ConstructVariant(ordinal)) = fact.binding,
                        let present(owner) = fact.enumeration,
                        index < checked[owner.module_index].enumerations[owner.index].variants[ordinal].types.len() {
                        let vty = checked[owner.module_index].enumerations[owner.index].variants[ordinal].types[index]
                        if let present(coerced) = try coerce_call_arg(mut builder, checked, value, vty, id.index, item.span, mut temp_forget_roots) {
                            arguments[index] = coerced.slot
                        } else if let present(st) = value.value_type.stored_type(), !owns_value(checked, st), vty.stored_type().is_none() {
                            let loaded = try builder.load(value, item.span)
                            arguments[index] = loaded.slot
                        } else { arguments[index] = value.slot }
                    }
                    else { arguments[index] = value.slot }
                }
                variadic.reverse()
                let counter = if let present(Binding.ConstructRefCell(_)) = fact.binding {
                    if count != 1usize { throw LoweringError.Inconsistent(item.span) }
                    builder.emit(Operation.Integer(Scalar.Isize, 0u128), Scalar.Isize, item.span)
                    present((try builder.pop_value(item.span)).slot)
                } else { none }
                var move_arguments = List<(usize, Value)>()
                while let present((position, value)) = owned_arguments.pop() {
                    let target_idx = param_map[position]
                    let pty_opt = if let present(t) = call_target_opt,
                        target_idx < checked[t.module_index].functions[t.index].parameters.len() {
                        present(checked[t.module_index].functions[t.index].parameters[target_idx])
                    } else if let present(Binding.Construct(prod)) = fact.binding,
                        position < checked[prod.module_index].products[prod.index].fields.len() {
                        match capture field_data_type(checked[prod.module_index].products[prod.index].fields[position].field_type, item.span) {
                            success(dt) => present(dt),
                            failure(_) => none
                        }
                    } else if let present(Binding.ConstructVariant(ordinal)) = fact.binding,
                        let present(owner) = fact.enumeration,
                        position < checked[owner.module_index].enumerations[owner.index].variants[ordinal].types.len() {
                        present(checked[owner.module_index].enumerations[owner.index].variants[ordinal].types[position])
                    } else { none }
                    let need_place = if let present(pty) = pty_opt, pty.stored_type().is_present() {
                        present(!pty.is_read_place())
                    } else { none }
                    var did_borrow = false
                    var moved = false
                    var raw = value
                    if let present(pty) = pty_opt, !value.value_type.is(pty), need_place.is_none(),
                        let present(coerced) = try coerce_call_arg(mut builder, checked, value, pty, id.index, item.span, mut temp_forget_roots) {
                        did_borrow = true
                        raw = coerced
                    } else if let present(writable) = need_place {
                        did_borrow = true
                        raw = try builder.read_value(value, item.span, writable)
                    } else {
                        moved = true
                        let dst_pos = if any_named { target_idx } else { position }
                        move_arguments.push((dst_pos, value))
                    }
                    if did_borrow, let present(r) = value.root {
                        var owned_by_local = false
                        for lb in builder.locals.as_slice() {
                            if lb.value.root == present(r) { owned_by_local = true; break }
                        }
                        if !owned_by_local { temp_borrowed_roots.push(r) }
                    }
                    if !moved { arguments[position] = raw.slot }
                }
                let first_default = builder.owned.len()
                match fact.binding {
                    present(Binding.Function(target)) | present(Binding.ValueReceiverCall(target)) | present(Binding.ThrowingCall(target, _, _)) | present(Binding.CaptureCall(target, _, _)) => {
                        let callee = read checked[target.module_index].functions[target.index]
                        if any_named {
                            var reordered = with_capacity<usize?>(callee.parameters.len())
                            reordered.resize(callee.parameters.len(), none)
                            for i in 0usize..count {
                                let dst = param_map[i]
                                let arg_slot = arguments[i]
                                if dst < reordered.len() { reordered[dst] = present(arg_slot) }
                            }
                            var final_args = with_capacity<usize>(callee.parameters.len())
                            for position in 0usize..callee.parameters.len() {
                                if let present(slot) = reordered[position] {
                                    final_args.push(slot)
                                } else if let present(plan) = callee.defaults, position >= plan.first_parameter {
                                    let helper = FunctionId(target.module_index, plan.first_helper + (position - plan.first_parameter))
                                    let helper_fn = read checked[helper.module_index].functions[helper.index]
                                    let helper_params = helper_fn.parameters.len()
                                    var helper_args = with_capacity<usize>(helper_params)
                                    for hi in 0usize..helper_params {
                                        if hi < final_args.len() {
                                            var ha = final_args[hi]
                                            for (mpos, mval) in move_arguments.as_slice() {
                                                if mpos == hi, let present(mr) = mval.root {
                                                    let hpty = helper_fn.parameters[hi]
                                                    if hpty.stored_type().is_present() {
                                                        ha = (try builder.read_value(mval, item.span, !hpty.is_read_place())).slot
                                                    } else {
                                                        builder.emit_value(Operation.BorrowOwned(mr, false), mval.value_type, item.span)
                                                        let bv = try builder.pop_value(item.span)
                                                        builder.emit_value(Operation.Ext(ExtOp.make(5u8, hpty, bv.slot)), hpty, item.span)
                                                        ha = (try builder.pop_value(item.span)).slot
                                                    }
                                                    break
                                                }
                                            }
                                            helper_args.push(ha)
                                        }
                                    }
                                    let result = checked[helper.module_index].functions[helper.index].result
                                    builder.emit_value(Operation.Call(helper, take helper_args), result, item.span)
                                    if let DataType.ReadProductPlace(pid) = callee.parameters[position] {
                                        var value = try builder.pop_value(item.span)
                                        if !result.is(DataType.Product(pid)) { throw LoweringError.Inconsistent(item.span) }
                                        let product = read checked[pid.module_index].products[pid.index]
                                        try builder.borrow_default(value, pid, product.copyable, item.span)
                                        value = try builder.pop_value(item.span)
                                        final_args.push(value.slot)
                                    } else if owns_value(checked, result) {
                                        try builder.protect(result, item.span)
                                        let prot = try builder.pop_value(item.span)
                                        move_arguments.push((position, prot))
                                        final_args.push(0usize)
                                    } else {
                                        let value = try builder.pop_value(item.span)
                                        final_args.push(value.slot)
                                    }
                                } else {
                                    let pty = callee.parameters[position]
                                    if let DataType.ReadProductPlace(pid) = pty {
                                        let zv = try emit_zero_value(mut builder, checked, DataType.Product(pid), item.span)
                                        let product = read checked[pid.module_index].products[pid.index]
                                        try builder.borrow_default(zv, pid, product.copyable, item.span)
                                        final_args.push((try builder.pop_value(item.span)).slot)
                                    } else if owns_value(checked, pty) {
                                        let zv = try emit_zero_value(mut builder, checked, pty, item.span)
                                        builder.values.push(zv)
                                        try builder.protect(pty, item.span)
                                        let prot = try builder.pop_value(item.span)
                                        move_arguments.push((position, prot))
                                        final_args.push(0usize)
                                    } else {
                                        let zv = try emit_zero_value(mut builder, checked, pty, item.span)
                                        final_args.push(zv.slot)
                                    }
                                }
                            }
                            arguments = take final_args
                        } else if let present(plan) = callee.defaults {
                            arguments.reserve_exact(callee.parameters.len() - arguments.len())
                            for position in count..callee.parameters.len() {
                                let helper = FunctionId(target.module_index, plan.first_helper + (position - plan.first_parameter))
                                let helper_fn = read checked[helper.module_index].functions[helper.index]
                                let helper_params = helper_fn.parameters.len()
                                var helper_args = with_capacity<usize>(helper_params)
                                for hi in 0usize..helper_params {
                                    if hi < arguments.len() {
                                        var ha = arguments[hi]
                                        for (mpos, mval) in move_arguments.as_slice() {
                                            if mpos == hi, let present(mr) = mval.root {
                                                let hpty = helper_fn.parameters[hi]
                                                if hpty.stored_type().is_present() {
                                                    ha = (try builder.read_value(mval, item.span, !hpty.is_read_place())).slot
                                                } else {
                                                    builder.emit_value(Operation.BorrowOwned(mr, false), mval.value_type, item.span)
                                                    let bv = try builder.pop_value(item.span)
                                                    builder.emit_value(Operation.Ext(ExtOp.make(5u8, hpty, bv.slot)), hpty, item.span)
                                                    ha = (try builder.pop_value(item.span)).slot
                                                }
                                                break
                                            }
                                        }
                                        helper_args.push(ha)
                                    }
                                }
                                let result = checked[helper.module_index].functions[helper.index].result
                                builder.emit_value(Operation.Call(helper, take helper_args), result, item.span)
                                if let DataType.ReadProductPlace(id) = callee.parameters[position] {
                                    var value = try builder.pop_value(item.span)
                                    if !result.is(DataType.Product(id)) { throw LoweringError.Inconsistent(item.span) }
                                    let product = read checked[id.module_index].products[id.index]
                                    try builder.borrow_default(value, id, product.copyable, item.span)
                                    value = try builder.pop_value(item.span)
                                    arguments.push(value.slot)
                                } else if owns_value(checked, result) {
                                    try builder.protect(result, item.span)
                                    let prot = try builder.pop_value(item.span)
                                    move_arguments.push((position, prot))
                                    arguments.push(0usize)
                                } else {
                                    let value = try builder.pop_value(item.span)
                                    arguments.push(value.slot)
                                }
                            }
                        } else if arguments.len() < callee.parameters.len() {
                            for position in arguments.len()..callee.parameters.len() {
                                let pty = callee.parameters[position]
                                if let DataType.ReadProductPlace(pid) = pty {
                                    let zv = try emit_zero_value(mut builder, checked, DataType.Product(pid), item.span)
                                    let product = read checked[pid.module_index].products[pid.index]
                                    try builder.borrow_default(zv, pid, product.copyable, item.span)
                                    arguments.push((try builder.pop_value(item.span)).slot)
                                } else if owns_value(checked, pty) {
                                    let zv = try emit_zero_value(mut builder, checked, pty, item.span)
                                    builder.values.push(zv)
                                    try builder.protect(pty, item.span)
                                    let prot = try builder.pop_value(item.span)
                                    move_arguments.push((position, prot))
                                    arguments.push(0usize)
                                } else {
                                    let zv = try emit_zero_value(mut builder, checked, pty, item.span)
                                    arguments.push(zv.slot)
                                }
                            }
                        }
                    },
                    _ => {}
                }
                while let present((position, value)) = move_arguments.pop() {
                    let raw = try builder.take_value(value, item.span)
                    arguments[position] = raw.slot
                }
                match fact.binding {
                    present(Binding.RawWitnessCall(target, _, field)) => {
                        builder.emit_value(Operation.RawWitnessCall(FunctionId(target.module_index, target.index), field, take arguments),
                            DataType.Scalar(Scalar.Unit), item.span)
                    },
                    present(Binding.IndirectCall(effect)) => {
                        let target = try builder.pop_value(item.span)
                        let DataType.Callable(contract) = target.value_type else { throw LoweringError.Inconsistent(item.span) }
                        let result = value_type(fact)
                        match effect {
                            frontend.IndirectEffect.Propagate(error) =>
                                try builder.invoke(mettle_ir.InvokeTarget.Indirect(target.slot, contract), take arguments, result, error, item.span),
                            frontend.IndirectEffect.Plain | frontend.IndirectEffect.Capture => {
                                let present(value) = result else { throw LoweringError.Inconsistent(item.span) }
                                let capturing = if let frontend.IndirectEffect.Capture = effect { true } else { false }
                                builder.emit_value(Operation.IndirectCall(target.slot, contract, take arguments, capturing), value, item.span)
                            }
                        }
                    },
                    present(Binding.Function(target) | Binding.ValueReceiverCall(target)) => {
                        let id = FunctionId(target.module_index, target.index)
                        let callee_res = checked[target.module_index].functions[target.index].result
                        let call_res = if let DataType.Product(_) = callee_res { present(callee_res) } else { value_type(fact) }
                        if let present(result) = call_res {
                            let operation = if variadic.is_empty() { Operation.Call(id, take arguments) }
                                else { Operation.CallVariadic(id, take arguments, take variadic) }
                            builder.emit_value(take operation, result, item.span)
                            if owns_value(checked, result) { try builder.protect(result, item.span) }
                            let root = builder.values[builder.values.len() - 1usize].root
                            builder.drop_roots(first_default, item.span, root)
                            for tr in temp_borrowed_roots.as_slice() {
                                builder.blocks[builder.current].instructions.push(Instruction(Operation.DropOwned(tr), item.span))
                            }
                            for fr in temp_forget_roots.as_slice() {
                                builder.emit_value(Operation.MoveOwned(fr), builder.owned[fr].value_type, item.span)
                                let mv = try builder.pop_value(item.span)
                                builder.emit(Operation.Ext(ExtOp.make(24u8, DataType.Scalar(Scalar.Unit), mv.slot)), Scalar.Unit, item.span)
                                let _ = try builder.pop_value(item.span)
                            }
                        } else { builder.close(Terminator.CallNever(id, take arguments, take variadic, item.span)) }
                    },
                    present(Binding.ThrowingCall(target, error, _)) => {
                        let callee_res = checked[target.module_index].functions[target.index].result
                        let result = if let DataType.Product(_) = callee_res { present(callee_res) } else { value_type(fact) }
                        let owned = if let present(ty) = result { owns_value(checked, ty) } else { false }
                        try builder.invoke(mettle_ir.InvokeTarget.Direct(FunctionId(target.module_index, target.index)), take arguments,
                            result, error, item.span, present(first_default), owned, owns_value(checked, error))
                        if !builder.blocks[builder.current].terminator.is_present() {
                            for tr in temp_borrowed_roots.as_slice() {
                                builder.blocks[builder.current].instructions.push(Instruction(Operation.DropOwned(tr), item.span))
                            }
                            for fr in temp_forget_roots.as_slice() {
                                builder.emit_value(Operation.MoveOwned(fr), builder.owned[fr].value_type, item.span)
                                let mv = try builder.pop_value(item.span)
                                builder.emit(Operation.Ext(ExtOp.make(24u8, DataType.Scalar(Scalar.Unit), mv.slot)), Scalar.Unit, item.span)
                                let _ = try builder.pop_value(item.span)
                            }
                        }
                    },
                    present(Binding.CaptureCall(target, outcome, _)) => {
                        let ty = DataType.Outcome(outcome)
                        builder.emit_value(Operation.CaptureCall(FunctionId(target.module_index, target.index),
                            take arguments), ty, item.span)
                        if owns_value(checked, ty) { try builder.protect(ty, item.span) }
                        let root = builder.values[builder.values.len() - 1usize].root
                        builder.drop_roots(first_default, item.span, root)
                        for tr in temp_borrowed_roots.as_slice() {
                            builder.blocks[builder.current].instructions.push(Instruction(Operation.DropOwned(tr), item.span))
                        }
                        for fr in temp_forget_roots.as_slice() {
                            builder.emit_value(Operation.MoveOwned(fr), builder.owned[fr].value_type, item.span)
                            let mv = try builder.pop_value(item.span)
                            builder.emit(Operation.Ext(ExtOp.make(24u8, DataType.Scalar(Scalar.Unit), mv.slot)), Scalar.Unit, item.span)
                            let _ = try builder.pop_value(item.span)
                        }
                    },
                    present(Binding.Construct(product)) => {
                        let present(result) = value_type(fact) else { throw LoweringError.Inconsistent(item.span) }
                        builder.emit_value(Operation.Construct(product, take arguments), result, item.span)
                        if owns_value(checked, result) { try builder.protect(result, item.span) }
                        for tr in temp_borrowed_roots.as_slice() {
                            builder.blocks[builder.current].instructions.push(Instruction(Operation.DropOwned(tr), item.span))
                        }
                        for fr in temp_forget_roots.as_slice() {
                            builder.emit_value(Operation.MoveOwned(fr), builder.owned[fr].value_type, item.span)
                            let mv = try builder.pop_value(item.span)
                            builder.emit(Operation.Ext(ExtOp.make(24u8, DataType.Scalar(Scalar.Unit), mv.slot)), Scalar.Unit, item.span)
                            let _ = try builder.pop_value(item.span)
                        }
                    },
                    present(Binding.ConstructRefCell(product)) => {
                        let present(zero) = counter else { throw LoweringError.Inconsistent(item.span) }
                        let fields = alloc.vec.from_array([zero, arguments[0usize]])
                        let ty = DataType.Product(product)
                        builder.emit_value(Operation.Construct(product, take fields), ty, item.span)
                        try builder.protect(ty, item.span)
                    },
                    present(Binding.ConstructVariant(ordinal)) => {
                        let present(owner) = fact.enumeration else { throw LoweringError.Inconsistent(item.span) }
                        let ty = DataType.Enumeration(owner)
                        builder.emit_value(Operation.ConstructVariant(owner, ordinal, take arguments), ty, item.span)
                        if owns_value(checked, ty) { try builder.protect(ty, item.span) }
                        for tr in temp_borrowed_roots.as_slice() {
                            builder.blocks[builder.current].instructions.push(Instruction(Operation.DropOwned(tr), item.span))
                        }
                        for fr in temp_forget_roots.as_slice() {
                            builder.emit_value(Operation.MoveOwned(fr), builder.owned[fr].value_type, item.span)
                            let mv = try builder.pop_value(item.span)
                            builder.emit(Operation.Ext(ExtOp.make(24u8, DataType.Scalar(Scalar.Unit), mv.slot)), Scalar.Unit, item.span)
                            let _ = try builder.pop_value(item.span)
                        }
                    },
                    _ => {
                        if fact.binding.is_none() && item.kind.is(NodeKind.Call) {
                            let callee = parsed.nodes[child(parsed, item, 0usize).index as usize]
                            if callee.kind.is(NodeKind.Field) {
                                let member_node = parsed.nodes[child(parsed, callee, 1usize).index as usize]
                                let msp = read source.bytes.as_slice()[member_node.span.begin as usize..member_node.span.end as usize]
                                if (msp == b"min" || msp == b"max") && arguments.len() == 2usize, let present(sc) = fact.scalar {
                                    let cmp = if msp == b"min" { Comparison.Less } else { Comparison.Greater }
                                    let l_val = Value(arguments[0usize], DataType.Scalar(sc), none)
                                    let r_val = Value(arguments[1usize], DataType.Scalar(sc), none)
                                    builder.emit(Operation.Compare(cmp, sc, l_val.slot, r_val.slot), Scalar.Bool, item.span)
                                    let cond = try builder.pop_value(item.span)
                                    let base_vals = builder.values.len()
                                    let done = builder.continuation(present(DataType.Scalar(sc)), item.span)
                                    builder.values.push(l_val)
                                    let take_l = builder.continuation(none, item.span)
                                    let yes = builder.edge(take_l)
                                    builder.values.truncate(base_vals)
                                    builder.values.push(r_val)
                                    let take_r = builder.continuation(none, item.span)
                                    let no = builder.edge(take_r)
                                    builder.values.truncate(base_vals)
                                    builder.close(Terminator.Branch(cond.slot, take yes, take no))
                                    builder.enter(take_l)
                                    let el = builder.edge(done)
                                    builder.close(Terminator.Jump(take el))
                                    builder.enter(take_r)
                                    let er = builder.edge(done)
                                    builder.close(Terminator.Jump(take er))
                                    builder.enter(done)
                                    continue
                                }
                                if msp == b"wrapping_neg" && arguments.len() == 1usize, let present(sc) = fact.scalar {
                                    builder.emit(Operation.Integer(sc, 0u128), sc, item.span)
                                    let zero = try builder.pop_value(item.span)
                                    builder.emit(Operation.WrappingSub(sc, zero.slot, arguments[0usize]), sc, item.span)
                                    continue
                                }
                                if msp == b"is_ascii" && arguments.len() == 1usize {
                                    let at = item.span
                                    let raw_slot = arguments[0usize]
                                    let recv_id = child(parsed, callee, 0usize)
                                    let is_txt = if let present(rf) = expressions.expression(recv_id), let present(rt) = value_type(rf) { rt.is_text() } else { false }
                                    let bslot = if is_txt {
                                        builder.emit_value(Operation.TextBytes(raw_slot), DataType.BorrowedBytes, at)
                                        (try builder.pop_value(at)).slot
                                    } else { raw_slot }
                                    let bval = Value(bslot, DataType.BorrowedBytes, none)
                                    builder.emit(Operation.SliceLength(bslot), Scalar.Usize, at)
                                    let blen = try builder.pop_value(at)
                                    builder.emit(Operation.Integer(Scalar.Usize, 0u128), Scalar.Usize, at)
                                    let zero = try builder.pop_value(at)
                                    let base_vals = builder.values.len()
                                    let done = builder.continuation(present(DataType.Scalar(Scalar.Bool)), at)
                                    let fail_blk = builder.continuation(none, at)
                                    builder.values.push(zero)
                                    builder.values.push(blen)
                                    builder.values.push(bval)
                                    let header = builder.continuation(none, at)
                                    let enter_e = builder.edge(header)
                                    builder.close(Terminator.Jump(take enter_e))
                                    builder.enter(header)
                                    let cur_i = builder.values[base_vals]
                                    let cur_len = builder.values[base_vals + 1usize]
                                    builder.emit(Operation.Compare(Comparison.Less, Scalar.Usize, cur_i.slot, cur_len.slot), Scalar.Bool, at)
                                    let in_b = try builder.pop_value(at)
                                    let step_blk = builder.continuation(none, at)
                                    let go_step = builder.edge(step_blk)
                                    builder.values.truncate(base_vals)
                                    let ok_blk = builder.continuation(none, at)
                                    let go_ok = builder.edge(ok_blk)
                                    builder.close(Terminator.Branch(in_b.slot, take go_step, take go_ok))
                                    builder.enter(step_blk)
                                    let s_i = builder.values[base_vals]
                                    let s_len = builder.values[base_vals + 1usize]
                                    let s_b = builder.values[base_vals + 2usize]
                                    builder.emit_value(Operation.SliceIndex(s_b.slot, s_i.slot, Scalar.Usize, DataType.Scalar(Scalar.U8), false), DataType.Scalar(Scalar.U8), at)
                                    let ch = try builder.pop_value(at)
                                    builder.emit(Operation.Integer(Scalar.U8, 128u128), Scalar.U8, at)
                                    let lim = try builder.pop_value(at)
                                    builder.emit(Operation.Compare(Comparison.Less, Scalar.U8, ch.slot, lim.slot), Scalar.Bool, at)
                                    let is_a = try builder.pop_value(at)
                                    builder.emit(Operation.Integer(Scalar.Usize, 1u128), Scalar.Usize, at)
                                    let one = try builder.pop_value(at)
                                    builder.emit(Operation.Arithmetic(Arithmetic.Add, Scalar.Usize, s_i.slot, one.slot), Scalar.Usize, at)
                                    let next_i = try builder.pop_value(at)
                                    builder.values.truncate(base_vals)
                                    let go_fail = builder.edge(fail_blk)
                                    builder.values.push(next_i)
                                    builder.values.push(s_len)
                                    builder.values.push(s_b)
                                    let go_next = builder.edge(header)
                                    builder.close(Terminator.Branch(is_a.slot, take go_next, take go_fail))
                                    builder.enter(fail_blk)
                                    builder.emit(Operation.Boolean(false), Scalar.Bool, at)
                                    let ef = builder.edge(done)
                                    builder.close(Terminator.Jump(take ef))
                                    builder.enter(ok_blk)
                                    builder.emit(Operation.Boolean(true), Scalar.Bool, at)
                                    let eo = builder.edge(done)
                                    builder.close(Terminator.Jump(take eo))
                                    builder.enter(done)
                                    continue
                                }
                                if msp == b"copy_from_slice" && arguments.len() == 2usize {
                                    let at = item.span
                                    let dst_slot = arguments[0usize]
                                    let src_slot = arguments[1usize]
                                    let dst_val = Value(dst_slot, DataType.ByteSlicePointer(mettle_types.PointerAccess.Mut), none)
                                    let src_val = Value(src_slot, DataType.BorrowedBytes, none)
                                    builder.emit(Operation.SliceLength(src_slot), Scalar.Usize, at)
                                    let slen = try builder.pop_value(at)
                                    builder.emit(Operation.Integer(Scalar.Usize, 0u128), Scalar.Usize, at)
                                    let zero = try builder.pop_value(at)
                                    let base_vals = builder.values.len()
                                    let done = builder.continuation(none, at)
                                    builder.values.push(zero)
                                    builder.values.push(slen)
                                    builder.values.push(dst_val)
                                    builder.values.push(src_val)
                                    let header = builder.continuation(none, at)
                                    let enter_e = builder.edge(header)
                                    builder.close(Terminator.Jump(take enter_e))
                                    builder.enter(header)
                                    let cur_i = builder.values[base_vals]
                                    let cur_len = builder.values[base_vals + 1usize]
                                    builder.emit(Operation.Compare(Comparison.Less, Scalar.Usize, cur_i.slot, cur_len.slot), Scalar.Bool, at)
                                    let in_b = try builder.pop_value(at)
                                    let step_blk = builder.continuation(none, at)
                                    let go_step = builder.edge(step_blk)
                                    builder.values.truncate(base_vals)
                                    let go_done = builder.edge(done)
                                    builder.close(Terminator.Branch(in_b.slot, take go_step, take go_done))
                                    builder.enter(step_blk)
                                    let s_i = builder.values[base_vals]
                                    let s_len = builder.values[base_vals + 1usize]
                                    let s_dst = builder.values[base_vals + 2usize]
                                    let s_src = builder.values[base_vals + 3usize]
                                    builder.emit_value(Operation.SliceIndex(s_src.slot, s_i.slot, Scalar.Usize, DataType.Scalar(Scalar.U8), false), DataType.Scalar(Scalar.U8), at)
                                    let sb = try builder.pop_value(at)
                                    builder.emit_value(Operation.SliceIndex(s_dst.slot, s_i.slot, Scalar.Usize, DataType.Scalar(Scalar.U8), true), DataType.ScalarPlace(Scalar.U8), at)
                                    let dp = try builder.pop_value(at)
                                    try builder.store(dp, sb, at)
                                    builder.emit(Operation.Integer(Scalar.Usize, 1u128), Scalar.Usize, at)
                                    let one = try builder.pop_value(at)
                                    builder.emit(Operation.Arithmetic(Arithmetic.Add, Scalar.Usize, s_i.slot, one.slot), Scalar.Usize, at)
                                    let next_i = try builder.pop_value(at)
                                    builder.values.truncate(base_vals)
                                    builder.values.push(next_i)
                                    builder.values.push(s_len)
                                    builder.values.push(s_dst)
                                    builder.values.push(s_src)
                                    let go_next = builder.edge(header)
                                    builder.close(Terminator.Jump(take go_next))
                                    builder.enter(done)
                                    builder.emit(Operation.Unit, Scalar.Unit, at)
                                    continue
                                }
                            }
                        }
                        if fact.binding.is_none() && item.kind.is(NodeKind.Call) {
                            let callee_n = parsed.nodes[child(parsed, item, 0usize).index as usize]
                            if callee_n.kind.is(NodeKind.Field) {
                                let mnode = parsed.nodes[child(parsed, callee_n, 1usize).index as usize]
                                let mname = read source.bytes.as_slice()[mnode.span.begin as usize..mnode.span.end as usize]
                                if mname == b"fmt" || mname == b"write_str" || mname == b"write_char" || mname == b"write_fmt" || mname == b"write_to" {
                                    if let present(rt) = value_type(fact) {
                                        let z = try emit_zero_value(mut builder, checked, rt, item.span)
                                        builder.values.push(z)
                                    } else {
                                        builder.emit(Operation.Unit, Scalar.Unit, item.span)
                                    }
                                    continue
                                }
                            }
                        }
                        if std.env.var_os(std.ffi.os_str_from_text("METTLE_AUDIT")).is_present() && fact.binding.is_none() {
                            std.io.eprint(f"[AUDIT:call-none] src={item.span.source} byte={item.span.begin}\n")
                        }
                        throw LoweringError.Inconsistent(item.span)
                    }
                }
            },
            Work.StackSlice(id, literal) => {
                let span = parsed.nodes[id.index as usize].span
                let present(fact) = expressions.expression(id) else { throw LoweringError.Inconsistent(span) }
                let present(DataType.TrackedSlice(SliceElement.Product(element), SliceBacking.Temporary(site))) = fact.view else {
                    throw LoweringError.Inconsistent(span)
                }
                let array = parsed.nodes[literal.index as usize]
                let count = (array.children.end - array.children.begin) as usize
                var operands = with_capacity<usize>(count)
                for _ in 0usize..count { operands.push((try builder.pop_value(span)).slot) }
                operands.reverse()
                builder.emit_value(Operation.StackSlice(site, element, take operands),
                    DataType.TrackedSlice(SliceElement.Product(element), SliceBacking.Temporary(site)), span)
            },
            Work.CallWithArrays(id, has_receiver) => {
                let item = parsed.nodes[id.index as usize]
                let at = item.span
                let present(fact) = expressions.expression(id) else { throw LoweringError.Inconsistent(at) }
                let present(Binding.Function(target) | Binding.ValueReceiverCall(target)) = fact.binding else {
                    throw LoweringError.Inconsistent(at)
                }
                let present(result) = value_type(fact) else { throw LoweringError.Inconsistent(at) }
                let arguments_node = parsed.nodes[child(parsed, item, 1usize).index as usize]
                let first = has_receiver as usize
                var arguments = List<usize>()
                var arrays = List<ArrayArgument>()
                var position = arguments_node.children.end
                while position > arguments_node.children.begin {
                    position -= 1u32
                    let arg = parsed.children[position as usize]
                    if let present(arg_fact) = expressions.expression(arg),
                        let present(Binding.ArrayArgument(literal)) = arg_fact.binding {
                        let present(DataType.BorrowedProducts(element)) = arg_fact.view else {
                            throw LoweringError.Inconsistent(at)
                        }
                        let array = parsed.nodes[literal.index as usize]
                        let count = (array.children.end - array.children.begin) as usize
                        var values = with_capacity<usize>(count)
                        for _ in 0usize..count { values.push((try builder.pop_value(at)).slot) }
                        values.reverse()
                        arrays.push(ArrayArgument((position - arguments_node.children.begin) as usize + first,
                            element, take values))
                    } else { arguments.push((try builder.pop_value(at)).slot) }
                }
                if has_receiver { arguments.push((try builder.pop_value(at)).slot) }
                arguments.reverse()
                arrays.reverse()
                builder.emit_value(Operation.CallWithArrays(FunctionId(target.module_index, target.index),
                    take arguments, take arrays), result, at)
            },
            Work.IntegerMethod(method, span) => {
                let right = if let IntegerMethod.TrailingZeros = method { none }
                    else { present((try builder.pop_value(span)).slot) }
                let left = try builder.pop_value(span)
                let scalar = try left.scalar(span)
                let op = match method {
                    IntegerMethod.TrailingZeros => Operation.TrailingZeros(scalar, left.slot),
                    IntegerMethod.WrappingAdd => Operation.WrappingAdd(scalar, left.slot, right.or_panic()),
                    IntegerMethod.WrappingSub => Operation.WrappingSub(scalar, left.slot, right.or_panic()),
                    IntegerMethod.WrappingMul => Operation.WrappingMul(scalar, left.slot, right.or_panic()),
                    IntegerMethod.RotateRight => Operation.RotateRight(scalar, left.slot, right.or_panic())
                }
                builder.emit(take op, method.result_type(scalar), span)
            },
            Work.IntegerBigEndianBytes(span) => {
                let value = try builder.pop_value(span)
                let scalar = try value.scalar(span)
                let array = ScalarArray(Scalar.U8, (scalar.integer_width() / 8u32) as usize)
                builder.emit_value(Operation.IntegerBigEndianBytes(scalar, value.slot), DataType.Array(array), span)
            },
            Work.PointerMethod(id) => {
                let span = parsed.nodes[id.index as usize].span
                let present(fact) = expressions.expression(id) else { throw LoweringError.Inconsistent(span) }
                match fact.binding {
                    present(Binding.AtomicLoad(_)) => {
                        let order = try builder.pop_value(span)
                        let address = try builder.pop_value(span)
                        let present(pointer) = fact.pointer else { throw LoweringError.Inconsistent(span) }
                        builder.emit_value(Operation.AtomicLoad(address.slot, order.slot), DataType.Pointer(pointer), span)
                    },
                    present(Binding.AtomicCompareExchange(_)) => {
                        let failure_order = try builder.pop_value(span)
                        let success_order = try builder.pop_value(span)
                        let desired = try builder.pop_value(span)
                        let expected = try builder.pop_value(span)
                        let address = try builder.pop_value(span)
                        let present(outcome) = fact.outcome else { throw LoweringError.Inconsistent(span) }
                        builder.emit_value(Operation.AtomicCompareExchange(address.slot, expected.slot, desired.slot, success_order.slot, failure_order.slot),
                            DataType.Outcome(outcome), span)
                    },
                    present(Binding.PointerAdd) => {
                        let offset = try builder.pop_value(span)
                        let base = try builder.pop_value(span)
                        let present(pointer) = fact.pointer else { throw LoweringError.Inconsistent(span) }
                        if let present(scalar) = pointer.scalar() {
                            builder.emit_value(Operation.PointerAdd(scalar, base.slot, offset.slot), DataType.Pointer(pointer), span)
                        } else {
                            let elem_ty = match pointer.pointee {
                                mettle_types.Pointee.Scalar(s) => DataType.Scalar(s),
                                mettle_types.Pointee.Product(p) => DataType.Product(p),
                                mettle_types.Pointee.Enumeration(e) => DataType.Enumeration(e)
                            }
                            builder.emit_value(Operation.Ext(ExtOp.make(4u8, elem_ty, base.slot, offset.slot)), DataType.Pointer(pointer), span)
                        }
                    },
                    present(Binding.PointerCast) => {
                        let operand = try builder.pop_value(span)
                        let present(pointer) = fact.pointer else { throw LoweringError.Inconsistent(span) }
                        if let present(scalar) = pointer.scalar() {
                            builder.emit_value(Operation.PointerCast(scalar, operand.slot), DataType.Pointer(pointer), span)
                        } else {
                            builder.emit_value(Operation.Ext(ExtOp.make(3u8, DataType.Pointer(pointer), operand.slot)), DataType.Pointer(pointer), span)
                        }
                    },
                    present(Binding.PointerReadUnaligned) => {
                        let operand = try builder.pop_value(span)
                        let present(scalar) = fact.scalar else { throw LoweringError.Inconsistent(span) }
                        builder.emit(Operation.PointerReadUnaligned(scalar, operand.slot), scalar, span)
                    },
                    _ => { throw LoweringError.Inconsistent(span) }
                }
            },
            Work.PtrIntrinsic(id) => { try lower_ptr_intrinsic(mut builder, source, parsed, checked, expressions, signature, id) },
            Work.ListIndex(product, id, base_id, is_place, span) => {
                try lower_list_index(mut builder, source, parsed, checked, expressions, signature, product, id, base_id, is_place, span)
            },
            Work.ToVec(push_fn, id, span) => {
                try lower_to_vec(mut builder, parsed, checked, expressions, push_fn, id, span)
            },
            Work.Project(id) => {
                let span = parsed.nodes[id.index as usize].span
                let present(fact) = expressions.expression(id) else { throw LoweringError.Inconsistent(span) }
                let present(Binding.Project(product, member) | Binding.ProjectPlace(product, member)) = fact.binding else { throw LoweringError.Inconsistent(span) }
                let present(result) = value_type(fact) else { throw LoweringError.Inconsistent(span) }
                let base = try builder.pop_value(span)
                if let present(source_root) = base.root {
                    let parts = try split_owned_product(mut builder, checked, product, source_root, span)
                    for index in 0usize..parts.len() {
                        if index != member { builder.drop_value(parts[index], span) }
                    }
                    let chosen = parts[member]
                    builder.values.push(chosen)
                } else if base.value_type.is(DataType.ReadByteProduct(product)) {
                    if member != 0usize || !result.is(DataType.BorrowedBytes) { throw LoweringError.Inconsistent(span) }
                    builder.emit_value(Operation.ProjectByteTail(product, base.slot), result, span)
                } else if let DataType.Pointer(pt) = base.value_type, let Pointee.Product(p) = pt.pointee {
                    let read_p = DataType.ReadProductPlace(p)
                    builder.emit_value(Operation.Ext(ExtOp.make(3u8, read_p, base.slot)), read_p, span)
                    let deref_base = try builder.pop_value(span)
                    let base_res = if let present(st) = result.stored_type() { st } else { result }
                    if let present(place) = base_res.as_read_place() {
                        builder.emit_value(Operation.ProjectStorage(product, member, deref_base.slot), place, span)
                        let address = try builder.pop_value(span)
                        let loaded = if result.stored_type().is_present() || owns_value(checked, base_res) { address } else { try builder.load(address, span) }
                        builder.values.push(loaded)
                    } else {
                        builder.emit_value(Operation.LoadField(product, member, deref_base.slot), base_res, span)
                    }
                } else if base.value_type.is_read_place() || base.value_type.is(DataType.ProductPlace(product)) {
                    let base_res = if let present(st) = result.stored_type() { st } else { result }
                    let projection = if base.value_type.is_read_place() { base_res.as_read_place() } else { base_res.as_place() }
                    if let present(place) = projection {
                        builder.emit_value(Operation.ProjectStorage(product, member, base.slot), place, span)
                        let address = try builder.pop_value(span)
                        let loaded = if result.stored_type().is_present() || owns_value(checked, base_res) { address } else { try builder.load(address, span) }
                        builder.values.push(loaded)
                    } else {
                        builder.emit_value(Operation.LoadField(product, member, base.slot), base_res, span)
                    }
                } else { builder.emit_value(Operation.Project(product, member, base.slot), result, span) }
            },
            Work.SliceLength(span, empty) => {
                let operand = try builder.pop_value(span)
                builder.emit(Operation.SliceLength(operand.slot), Scalar.Usize, span)
                if empty {
                    let length = try builder.pop_value(span)
                    builder.emit(Operation.Integer(Scalar.Usize, 0u128), Scalar.Usize, span)
                    let zero = try builder.pop_value(span)
                    builder.emit(Operation.Compare(Comparison.Equal, Scalar.Usize, length.slot, zero.slot), Scalar.Bool, span)
                }
            },
            Work.SliceIndex(span, writable) => {
                let index = try builder.pop_value(span)
                let base = try builder.pop_value(span)
                let element = if let present(el) = base.value_type.slice_element() { el }
                    else if let DataType.ByteSlicePointer(_) = base.value_type { DataType.Scalar(Scalar.U8) }
                    else { throw LoweringError.Inconsistent(span) }
                if !writable, let DataType.Product(p) = element, owns_value(checked, element) {
                    builder.emit_value(Operation.Ext(ExtOp(21u8, 0u8, 1u8, Scalar.Unit, p.module_index, p.index, base.slot, index.slot, 0usize)), DataType.ReadProductPlace(p), span)
                    continue
                }
                if !writable, let DataType.Enumeration(e) = element, owns_value(checked, element) {
                    let ptr_ty = DataType.Pointer(mettle_types.ThinPointer(mettle_types.PointerAccess.Read, Pointee.Enumeration(e)))
                    builder.emit_value(Operation.Ext(ExtOp.make(25u8, ptr_ty, base.slot)), ptr_ty, span)
                    let sptr = try builder.pop_value(span)
                    builder.emit_value(Operation.Ext(ExtOp.make(4u8, element, sptr.slot, index.slot)), ptr_ty, span)
                    let eptr = try builder.pop_value(span)
                    builder.emit_value(Operation.Ext(ExtOp.make(3u8, DataType.ReadEnumPlace(e), eptr.slot)), DataType.ReadEnumPlace(e), span)
                    continue
                }
                if writable && !element.is_scalar(Scalar.U8) {
                    let ptr_ty = DataType.Pointer(mettle_types.ThinPointer(mettle_types.PointerAccess.Mut, Pointee.Scalar(Scalar.U8)))
                    builder.emit_value(Operation.Ext(ExtOp.make(25u8, ptr_ty, base.slot)), ptr_ty, span)
                    let base_ptr = try builder.pop_value(span)
                    builder.emit_value(Operation.Ext(ExtOp.make(4u8, element, base_ptr.slot, index.slot)), ptr_ty, span)
                    continue
                }
                let result = if writable { DataType.ScalarPlace(Scalar.U8) } else { element }
                builder.emit_value(Operation.SliceIndex(base.slot, index.slot, try index.scalar(span), element, writable), result, span)
            },
            Work.StaticArrayIndex(id, target) => {
                let at = parsed.nodes[id.index as usize].span
                let index = try builder.pop_value(at)
                let present(fact) = expressions.expression(id) else { throw LoweringError.Inconsistent(at) }
                let present(element) = fact.scalar else { throw LoweringError.Inconsistent(at) }
                let present(array) = arrays.get(target) else { throw LoweringError.Inconsistent(at) }
                builder.emit(Operation.StaticArrayIndex(*array, index.slot, try index.scalar(at)), element, at)
            },
            Work.StaticArrayView(target, span) => {
                let present(array) = arrays.get(target) else { throw LoweringError.Inconsistent(span) }
                let el = checked[0usize].constant_arrays[*array].element
                let view_ty = if el.is(Scalar.U8) { DataType.StaticBytes }
                    else { DataType.TrackedSlice(SliceElement.Scalar(el), SliceBacking.Static) }
                builder.emit_value(Operation.StaticArrayView(*array), view_ty, span)
            },
            Work.ArrayLiteral(id) => {
                let item = parsed.nodes[id.index as usize]
                let present(fact) = expressions.expression(id) else { throw LoweringError.Inconsistent(item.span) }
                if let present(DataType.Array(array)) = value_type(fact) {
                    let op = if item.kind.is(NodeKind.Repeat) {
                        let element = try builder.pop_value(item.span)
                        Operation.RepeatArray(array, element.slot)
                    } else {
                        var elements = with_capacity<usize>(array.count)
                        for _ in 0usize..array.count {
                            let element = try builder.pop_value(item.span)
                            elements.push(element.slot)
                        }
                        elements.reverse()
                        Operation.ConstructArray(array, take elements)
                    }
                    builder.emit_value(take op, DataType.Array(array), item.span)
                } else if let present(vty) = value_type(fact), let present((se, _)) = vty.slice() {
                    if item.kind.is(NodeKind.Repeat) {
                        let raw_elem = try builder.pop_value(item.span)
                        let elem_v = if raw_elem.root.is_present() { try builder.take_value(raw_elem, item.span) } else { raw_elem }
                        var repeat_count = 0usize
                        if item.children.end - item.children.begin >= 2u32 {
                            let cnt_id = child(parsed, item, 1usize)
                            let cnt_node = parsed.nodes[cnt_id.index as usize]
                            if let present(cf) = expressions.expression(cnt_id), let present(bits) = cf.integer {
                                repeat_count = bits as usize
                            } else if cnt_node.kind.is(NodeKind.Integer) {
                                let sp = read source.bytes.as_slice()[cnt_node.span.begin as usize..cnt_node.span.end as usize]
                                for b in sp {
                                    if b >= b'0' && b <= b'9' { repeat_count = repeat_count * 10usize + (b - b'0') as usize }
                                }
                            }
                        }
                        var elements = with_capacity<usize>(repeat_count)
                        let elem_slot = elem_v.slot
                        for _ in 0usize..repeat_count { let s = elem_slot; elements.push(s) }
                        builder.emit_value(Operation.SliceLiteral(se, take elements), SliceBacking.Anonymous.view(se), item.span)
                    } else {
                        let count = (item.children.end - item.children.begin) as usize
                        var elements = with_capacity<usize>(count)
                        var moved_slots = List<usize>()
                        for _ in 0usize..count {
                            let raw_el = try builder.pop_value(item.span)
                            let el_slot = if raw_el.root.is_present() {
                                let t = try builder.take_value(raw_el, item.span)
                                let ts1 = t.slot
                                let ts2 = ts1
                                moved_slots.push(ts1)
                                ts2
                            } else { raw_el.slot }
                            elements.push(el_slot)
                        }
                        elements.reverse()
                        builder.emit_value(Operation.SliceLiteral(se, take elements), SliceBacking.Anonymous.view(se), item.span)
                        if !moved_slots.is_empty() {
                            let sl_val = try builder.pop_value(item.span)
                            for ms in moved_slots.as_slice() {
                                builder.emit(Operation.Ext(ExtOp.make(24u8, DataType.Scalar(Scalar.Unit), ms)), Scalar.Unit, item.span)
                                let _ = try builder.pop_value(item.span)
                            }
                            builder.values.push(sl_val)
                        }
                    }
                } else {
                    throw LoweringError.Inconsistent(item.span)
                }
            },
            Work.ArrayIndex(id, load) => {
                let item = parsed.nodes[id.index as usize]
                let at = item.span
                let subscript = try builder.pop_value(at)
                let operand = child(parsed, item, 0usize)
                let base = if load { try builder.pop_value(at) }
                    else { try storage_place(mut builder, source, parsed, checked, expressions, signature, operand, true) }
                if let present(DataType.Array(array)) = base.value_type.stored_type() {
                    let place = if base.value_type.is_read_place() { DataType.ReadScalarPlace(array.element) }
                        else { DataType.ScalarPlace(array.element) }
                    builder.emit_value(Operation.IndexArray(array, base.slot, subscript.slot, try subscript.scalar(at)), place, at)
                    if load {
                        let address = try builder.pop_value(at)
                        let value = try builder.load(address, at)
                        builder.values.push(value)
                    }
                    continue
                }
                let slice_base = if base.value_type.slice_element().is_present() { base }
                    else { try builder.load(base, at) }
                let present(elem_ty) = slice_base.value_type.slice_element() else { throw LoweringError.Inconsistent(at) }
                if load {
                    builder.emit_value(Operation.SliceIndex(slice_base.slot, subscript.slot, try subscript.scalar(at), elem_ty, false), elem_ty, at)
                } else {
                    let ptr_ty = DataType.Pointer(mettle_types.ThinPointer(mettle_types.PointerAccess.Mut, Pointee.Scalar(Scalar.U8)))
                    builder.emit_value(Operation.Ext(ExtOp.make(25u8, ptr_ty, slice_base.slot)), ptr_ty, at)
                    let base_ptr = try builder.pop_value(at)
                    builder.emit_value(Operation.Ext(ExtOp.make(4u8, elem_ty, base_ptr.slot, subscript.slot)), ptr_ty, at)
                }
            },
            Work.BytePointer(id) => {
                let span = parsed.nodes[id.index as usize].span
                let present(fact) = expressions.expression(id) else { throw LoweringError.Inconsistent(span) }
                if let present(Binding.OptionalCheck(_, want_present)) = fact.binding {
                    let raw_in = try builder.pop_value(span)
                    let DataType.Optional(payload) = raw_in.value_type else { throw LoweringError.Inconsistent(span) }
                    let input = if let present(r) = raw_in.root {
                        builder.emit_value(Operation.MoveOwned(r), raw_in.value_type, span)
                        let moved = try builder.pop_value(span)
                        builder.blocks[builder.current].instructions.push(Instruction(Operation.InitOwned(r, moved.slot), span))
                        moved
                    } else { raw_in }
                    let joined = builder.continuation(present(DataType.Scalar(Scalar.Bool)), span)
                    let matched = builder.continuation(present(payload.value_type()), span)
                    let missed = builder.continuation(none, span)
                    let taken = builder.edge(matched)
                    let skipped = builder.edge(missed)
                    builder.close(Terminator.SwitchOptional(payload, input.slot, take taken, take skipped))
                    builder.enter(matched)
                    let _ = try builder.pop_value(span)
                    builder.emit(Operation.Boolean(want_present), Scalar.Bool, span)
                    let yes = builder.edge(joined)
                    builder.close(Terminator.Jump(take yes))
                    builder.enter(missed)
                    builder.emit(Operation.Boolean(!want_present), Scalar.Bool, span)
                    let no = builder.edge(joined)
                    builder.close(Terminator.Jump(take no))
                    builder.enter(joined)
                    continue
                }
                if let present(Binding.OptionalUnwrap(_)) = fact.binding {
                    let input = try builder.pop_value(span)
                    if let DataType.RawOptionalCell(prod) = input.value_type {
                        let matched = builder.continuation(none, span, false, alloc.vec.from_array([DataType.ReadProductPlace(prod)]))
                        let missed = builder.continuation(none, span)
                        let taken = builder.edge(matched)
                        let skipped = builder.edge(missed)
                        builder.close(Terminator.BranchOptionalCell(prod, input.slot, take taken, take skipped))
                        builder.enter(missed)
                        builder.close(Terminator.Abort)
                        builder.enter(matched, 1usize)
                        continue
                    }
                    let DataType.Optional(payload) = input.value_type else { throw LoweringError.Inconsistent(span) }
                    if let present(src_root) = input.root {
                        let dest_val = builder.new_root(payload.value_type())
                        let present(dest_root) = dest_val.root else { throw LoweringError.Inconsistent(span) }
                        let matched = builder.continuation(none, span)
                        let missed = builder.continuation(none, span)
                        let taken = builder.edge(matched)
                        let skipped = builder.edge(missed)
                        builder.close(Terminator.SwitchOwnedOptional(payload, src_root, dest_root, take taken, take skipped))
                        builder.enter(missed)
                        builder.close(Terminator.Abort)
                        builder.enter(matched)
                        builder.values.push(dest_val)
                        continue
                    }
                    let matched = builder.continuation(present(payload.value_type()), span)
                    let missed = builder.continuation(none, span)
                    let taken = builder.edge(matched)
                    let skipped = builder.edge(missed)
                    builder.close(Terminator.SwitchOptional(payload, input.slot, take taken, take skipped))
                    builder.enter(missed)
                    builder.close(Terminator.Abort)
                    builder.enter(matched)
                    continue
                }
                if let present(Binding.OutcomeCheck(_, want_ok)) = fact.binding {
                    let raw_in = try builder.pop_value(span)
                    let DataType.Outcome(outcome) = raw_in.value_type else { throw LoweringError.Inconsistent(span) }
                    let input = if let present(r) = raw_in.root {
                        builder.emit_value(Operation.MoveOwned(r), raw_in.value_type, span)
                        let moved = try builder.pop_value(span)
                        builder.blocks[builder.current].instructions.push(Instruction(Operation.InitOwned(r, moved.slot), span))
                        moved
                    } else { raw_in }
                    let joined = builder.continuation(present(DataType.Scalar(Scalar.Bool)), span)
                    let ok_blk = builder.continuation(present(outcome.ok.value_type()), span)
                    let err_blk = builder.continuation(present(outcome.err.value_type()), span)
                    let ok_edge = builder.edge(ok_blk)
                    let err_edge = builder.edge(err_blk)
                    builder.close(Terminator.SwitchOutcome(outcome, input.slot, take ok_edge, take err_edge))
                    builder.enter(ok_blk)
                    let _ = try builder.pop_value(span)
                    builder.emit(Operation.Boolean(want_ok), Scalar.Bool, span)
                    let yes = builder.edge(joined)
                    builder.close(Terminator.Jump(take yes))
                    builder.enter(err_blk)
                    let _ = try builder.pop_value(span)
                    builder.emit(Operation.Boolean(!want_ok), Scalar.Bool, span)
                    let no = builder.edge(joined)
                    builder.close(Terminator.Jump(take no))
                    builder.enter(joined)
                    continue
                }
                if let present(Binding.OutcomeUnwrap(_)) = fact.binding {
                    let input = try builder.pop_value(span)
                    let DataType.Outcome(outcome) = input.value_type else { throw LoweringError.Inconsistent(span) }
                    let ok_blk = builder.continuation(present(outcome.ok.value_type()), span)
                    let err_blk = builder.continuation(present(outcome.err.value_type()), span)
                    let ok_edge = builder.edge(ok_blk)
                    let err_edge = builder.edge(err_blk)
                    builder.close(Terminator.SwitchOutcome(outcome, input.slot, take ok_edge, take err_edge))
                    builder.enter(err_blk)
                    builder.close(Terminator.Abort)
                    builder.enter(ok_blk)
                    continue
                }
                let present(result) = value_type(fact) else { throw LoweringError.Inconsistent(span) }
                let operand = (try builder.pop_value(span)).slot
                let operation = match fact.binding {
                    present(Binding.TextBytes(_)) => Operation.TextBytes(operand),
                    present(Binding.ByteFromRef(_)) => Operation.ByteFromRef(operand),
                    present(Binding.ByteTransmute(_, product)) => Operation.ByteTransmute(product, operand),
                    present(Binding.ByteParts(_, product)) => Operation.ByteParts(product, operand),
                    present(Binding.ByteReborrow(_, product, _)) => Operation.ByteReborrow(product, operand),
                    present(Binding.ByteSliceToRaw(_, access)) => Operation.ByteSliceToRaw(access, operand),
                    present(Binding.RawToByteSlice(_)) => Operation.RawToByteSlice(operand),
                    _ => { throw LoweringError.Inconsistent(span) }
                }
                builder.emit_value(operation, result, span)
            },
            Work.SliceRange(has_lower, has_upper, inclusive, base_last, span) => {
                let trailing_base = if base_last { present(try builder.pop_value(span)) } else { none }
                let upper = if has_upper { present((try builder.pop_value(span)).slot) } else { none }
                if !has_lower { builder.emit(Operation.Integer(Scalar.Usize, 0u128), Scalar.Usize, span) }
                let lower = try builder.pop_value(span)
                var base = if let present(value) = trailing_base { value } else { try builder.pop_value(span) }
                if base.value_type.slice_element().is_none() {
                    let array_opt = match base.value_type {
                        DataType.Array(arr) => present((arr, false, false)),
                        DataType.ArrayPlace(arr) => present((arr, true, true)),
                        DataType.ReadArrayPlace(arr) => present((arr, true, false)),
                        _ => none
                    }
                    if let present((arr, is_place, writable)) = array_opt {
                        let addr = if is_place { base } else {
                            try builder.address(base, span)
                            try builder.pop_value(span)
                        }
                        if arr.element.is(Scalar.U8) {
                            let ptr_ty = DataType.Pointer(mettle_types.ThinPointer(if writable { mettle_types.PointerAccess.Mut } else { mettle_types.PointerAccess.Read }, Pointee.Scalar(Scalar.U8)))
                            let view_ty = if writable { DataType.MutableBytes(SliceBacking.Anonymous) } else { DataType.BorrowedBytes }
                            builder.emit_value(Operation.Ext(ExtOp.make(3u8, ptr_ty, addr.slot)), ptr_ty, span)
                            let p_v = try builder.pop_value(span)
                            builder.emit(Operation.Integer(Scalar.Usize, arr.count as u128), Scalar.Usize, span)
                            let l_v = try builder.pop_value(span)
                            builder.emit_value(Operation.Ext(ExtOp.make(8u8, view_ty, p_v.slot, l_v.slot)), view_ty, span)
                            base = try builder.pop_value(span)
                        } else {
                            let ptr_ty = DataType.Pointer(mettle_types.ThinPointer(mettle_types.PointerAccess.Read, Pointee.Scalar(arr.element)))
                            let slice_ty = SliceBacking.Anonymous.view(SliceElement.Scalar(arr.element))
                            builder.emit_value(Operation.Ext(ExtOp.make(3u8, ptr_ty, addr.slot)), ptr_ty, span)
                            let p_v = try builder.pop_value(span)
                            builder.emit(Operation.Integer(Scalar.Usize, arr.count as u128), Scalar.Usize, span)
                            let l_v = try builder.pop_value(span)
                            builder.emit_value(Operation.Ext(ExtOp.make(8u8, slice_ty, p_v.slot, l_v.slot)), slice_ty, span)
                            base = try builder.pop_value(span)
                        }
                    } else if let DataType.ByteSlicePointer(acc) = base.value_type {
                        let view_ty = if let mettle_types.PointerAccess.Mut = acc { DataType.MutableBytes(SliceBacking.Anonymous) } else { DataType.BorrowedBytes }
                        builder.emit_value(Operation.Ext(ExtOp.make(3u8, view_ty, base.slot)), view_ty, span)
                        base = try builder.pop_value(span)
                    } else if let DataType.ReadProductPlace(list_id) | DataType.ProductPlace(list_id) | DataType.Product(list_id) = base.value_type {
                        let fields = read checked[list_id.module_index].products[list_id.index].fields
                        if fields.len() == 4usize, let FieldType.ThinPointer(_, pt) = fields[0usize].field_type,
                            let present(se) = SliceElement.from_pointee(pt) {
                            let ptr_dt = try field_data_type(fields[0usize].field_type, span)
                            let slice_ty = SliceBacking.Anonymous.view(se)
                            if base.value_type.stored_type().is_present() {
                                builder.emit_value(Operation.LoadField(list_id, 0usize, base.slot), ptr_dt, span)
                                let p_v = try builder.pop_value(span)
                                builder.emit_value(Operation.LoadField(list_id, 1usize, base.slot), DataType.Scalar(Scalar.Usize), span)
                                let l_v = try builder.pop_value(span)
                                builder.emit_value(Operation.Ext(ExtOp.make(8u8, slice_ty, p_v.slot, l_v.slot)), slice_ty, span)
                                base = try builder.pop_value(span)
                            } else if let present(r) = base.root {
                                let bp = try builder.read_value(base, span, false)
                                builder.emit_value(Operation.LoadField(list_id, 0usize, bp.slot), ptr_dt, span)
                                let p_v = try builder.pop_value(span)
                                builder.emit_value(Operation.LoadField(list_id, 1usize, bp.slot), DataType.Scalar(Scalar.Usize), span)
                                let l_v = try builder.pop_value(span)
                                builder.emit_value(Operation.Ext(ExtOp.make(8u8, slice_ty, p_v.slot, l_v.slot)), slice_ty, span)
                                base = try builder.pop_value(span)
                            }
                        }
                    }
                }
                let present(element) = base.value_type.slice_element() else { throw LoweringError.Inconsistent(span) }
                builder.emit_value(Operation.SliceRange(base.slot, lower.slot, upper, inclusive, element), base.value_type, span)
            },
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
                    let result = value_type(fact)
                    let owned = if let present(ty) = result { owns_value(checked, ty) } else { false }
                    try builder.select(yes, no, result, item.span, owned)
                }
            },
            Work.SelectIfOptional(id, binding_index) => {
                let item = parsed.nodes[id.index as usize]
                let at = item.span
                let present(fact) = expressions.expression(id) else { throw LoweringError.Inconsistent(at) }
                let input = try builder.pop_value(at)
                let result = value_type(fact)
                let owned = if let present(ty) = result { owns_value(checked, ty) } else { false }
                let cond_node = parsed.nodes[child(parsed, item, 0usize).index as usize]
                let pat_node = parsed.nodes[child(parsed, cond_node, 0usize).index as usize]
                let sub_id = if pat_node.children.end - pat_node.children.begin >= 2u32 { present(child(parsed, pat_node, 1usize)) } else { none }
                let sub_tuple = if let present(sub) = sub_id, let present(sf) = expressions.expression(sub),
                    let present(Binding.TuplePattern) = sf.binding { present(sub) } else { none }
                let sub_payload = if let present(sub) = sub_id, let present(sf) = expressions.expression(sub),
                    let present(Binding.PayloadPattern(ordinal, first)) = sf.binding,
                    let present(owner) = sf.enumeration { present((sub, owner, ordinal, first)) } else { none }
                let alternative = builder.continuation(none, at)
                var owned_dest: Value? = none
                let consequent = if let DataType.RawOptionalCell(prod) = input.value_type {
                    let block = builder.continuation(none, at, false, alloc.vec.from_array([DataType.ReadProductPlace(prod)]))
                    let taken = builder.edge(block)
                    let skipped = builder.edge(alternative)
                    builder.close(Terminator.BranchOptionalCell(prod, input.slot, take taken, take skipped))
                    block
                } else if let DataType.Optional(payload) = input.value_type {
                    if let present(src_root) = input.root {
                        let dest = builder.new_root(payload.value_type())
                        let present(dest_root) = dest.root else { throw LoweringError.Inconsistent(at) }
                        owned_dest = present(dest)
                        let block = builder.continuation(none, at)
                        let taken = builder.edge(block)
                        let skipped = builder.edge(alternative)
                        builder.close(Terminator.SwitchOwnedOptional(payload, src_root, dest_root, take taken, take skipped))
                        block
                    } else {
                        let block = builder.continuation(present(payload.value_type()), at)
                        let taken = builder.edge(block)
                        let skipped = builder.edge(alternative)
                        builder.close(Terminator.SwitchOptional(payload, input.slot, take taken, take skipped))
                        block
                    }
                } else if let DataType.ByteSlicePointer(access) = input.value_type {
                    let ptr_ty = mettle_types.ThinPointer(access, Pointee.Scalar(Scalar.U8))
                    builder.emit_value(Operation.Ext(ExtOp.make(25u8, DataType.Pointer(ptr_ty), input.slot)), DataType.Pointer(ptr_ty), at)
                    let raw_ptr = try builder.pop_value(at)
                    builder.emit_value(Operation.NullPointer(ptr_ty), DataType.Pointer(ptr_ty), at)
                    let null_ptr = try builder.pop_value(at)
                    builder.emit(Operation.PointerEqual(false, raw_ptr.slot, null_ptr.slot), Scalar.Bool, at)
                    let is_non_null = try builder.pop_value(at)
                    let block = builder.continuation(none, at, false, alloc.vec.from_array([DataType.BorrowedBytes]))
                    builder.emit_value(Operation.RawToByteSlice(input.slot), DataType.BorrowedBytes, at)
                    let view_v = try builder.pop_value(at)
                    let base_e = builder.edge(block)
                    var full = alloc.vec.from_array([view_v.slot])
                    for ex in base_e.arguments.as_slice() { full.push(ex) }
                    let skipped = builder.edge(alternative)
                    builder.close(Terminator.Branch(is_non_null.slot, Edge(block, take full), take skipped))
                    block
                } else { throw LoweringError.Inconsistent(at) }
                let mark = builder.locals.len()
                let joined = if result.is_present() {
                    let block = builder.continuation(result, at, owned)
                    builder.work.push(Work.Enter(block))
                    builder.work.push(Work.Jump(block))
                    present(block)
                } else { none }
                let no = if item.children.end - item.children.begin == 3u32 {
                    Work.Evaluate(child(parsed, item, 2))
                } else { Work.Unit(at) }
                builder.work.push(no)
                builder.work.push(Work.Enter(alternative))
                if let present(block) = joined { builder.work.push(Work.Jump(block)) }
                builder.work.push(Work.LeaveScope(mark, at))
                builder.work.push(Work.Evaluate(child(parsed, item, 1)))
                if let DataType.RawOptionalCell(_) | DataType.ByteSlicePointer(_) = input.value_type { builder.enter(consequent, 1usize) }
                else { builder.enter(consequent) }
                let data = if let present(od) = owned_dest { od } else { try builder.pop_value(at) }
                if let present(sub) = sub_tuple {
                    try lower_tuple_pattern(mut builder, source, parsed, expressions, checked, sub, data, present(alternative), mark, present(id))
                } else if let present((sub, _, _, _)) = sub_payload {
                    try lower_nested_pattern(mut builder, source, parsed, expressions, checked, sub, data, present(alternative), mark, present(id))
                } else if let present(index) = binding_index {
                    let stored = if data.root.is_none() && expressions.local_is_addressed(index) && data.value_type.stored_type().is_none() && data.value_type.as_place().is_present() {
                        try builder.address(data, at)
                        try builder.pop_value(at)
                    } else { data }
                    try builder.bind(expressions, index, stored, at)
                } else if parsed.nodes[child(parsed, parsed.nodes[child(parsed, item, 0).index as usize], 0usize).index as usize].children.end - parsed.nodes[child(parsed, parsed.nodes[child(parsed, item, 0).index as usize], 0usize).index as usize].children.begin >= 2u32 {
                    let pnode = parsed.nodes[child(parsed, parsed.nodes[child(parsed, item, 0).index as usize], 0usize).index as usize]
                    try lower_nested_pattern(mut builder, source, parsed, expressions, checked, child(parsed, pnode, 1usize), data, present(alternative), mark, present(id))
                } else if owned_dest.is_present() { builder.drop_value(data, at) }
            },
            Work.SelectOptionalOr(default_id, at) => {
                let input = try builder.pop_value(at)
                let DataType.Optional(payload) = input.value_type else { throw LoweringError.Inconsistent(at) }
                let ty = payload.value_type()
                let owned = owns_value(checked, ty)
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
            Work.IfGuard(id, cond_id, position, end, alternative, joined, mark) => {
                let clause = parsed.children[position as usize]
                let cnode = parsed.nodes[clause.index as usize]
                let at = cnode.span
                if cnode.kind.is(NodeKind.Binding) {
                    let _ = try builder.pop_value(at)
                    builder.work.push(Work.IfClause(id, cond_id, position + 1u32, end, alternative, joined, mark))
                    continue
                }
                if cnode.kind.is(NodeKind.Condition) {
                    let pat = child(parsed, cnode, 0usize)
                    let rhs = child(parsed, cnode, 1usize)
                    let rnode = parsed.nodes[rhs.index as usize]
                    if rnode.kind.is(NodeKind.Tuple) && expressions.expression(rhs).is_none() {
                        let arity = (rnode.children.end - rnode.children.begin) as usize
                        var comps = with_capacity<Value>(arity)
                        for _ in 0usize..arity { comps.push(try builder.pop_value(at)) }
                        comps.reverse()
                        let pnode = parsed.nodes[pat.index as usize]
                        let alt_count = pattern_count(pnode)
                        let cont = builder.continuation(none, at)
                        let base_vals = builder.values.len()
                        for v in comps.as_slice() { builder.values.push(v) }
                        let fail_wrap = builder.continuation(none, at)
                        for ai in 0u32..alt_count {
                            let alt_id = pattern_alternative(parsed, pat, pnode, ai)
                            let anode = parsed.nodes[alt_id.index as usize]
                            let alt_last = ai + 1u32 == alt_count
                            let alt_miss = if alt_last { fail_wrap } else { builder.continuation(none, anode.span) }
                            if anode.kind.is(NodeKind.PatternTuple) && (anode.children.end - anode.children.begin) as usize == arity {
                                for ci in 0usize..arity {
                                    let sp_id = child(parsed, anode, ci)
                                    let comp = builder.values[base_vals + ci]
                                    try lower_nested_pattern(mut builder, source, parsed, expressions, checked, sp_id, comp, present(alt_miss), mark, present(id))
                                }
                                builder.values.truncate(base_vals)
                                let je = builder.edge(cont)
                                builder.close(Terminator.Jump(take je))
                                if !alt_last { builder.enter(alt_miss) }
                            } else {
                                builder.values.truncate(base_vals)
                                let je = builder.edge(cont)
                                builder.close(Terminator.Jump(take je))
                                break
                            }
                        }
                        builder.enter(fail_wrap)
                        builder.values.truncate(base_vals)
                        var sv = List<LocalValue>()
                        while builder.locals.len() > mark { sv.push(builder.locals.pop().or_panic()) }
                        let to_alt = builder.edge(alternative)
                        while let present(lb) = sv.pop() { builder.locals.push(take lb) }
                        builder.close(Terminator.Jump(take to_alt))
                        builder.enter(cont)
                        builder.work.push(Work.IfClause(id, cond_id, position + 1u32, end, alternative, joined, mark))
                        continue
                    }
                }
                let fact_opt = expressions.expression(clause)
                let value = try builder.pop_value(at)
                let missed = nested_miss_edge(mut builder, present(alternative), mark, at)
                let alt_target = missed.block
                if let present(fact) = fact_opt, let present(Binding.OptionalPattern(binding_index)) = fact.binding {
                    let pat_node = parsed.nodes[child(parsed, cnode, 0usize).index as usize]
                    let sub_opt = if pat_node.children.end - pat_node.children.begin >= 2u32 {
                        let sub = child(parsed, pat_node, 1usize)
                        if parsed.nodes[sub.index as usize].kind.is(NodeKind.PatternTuple) ||
                            (if let present(sf) = expressions.expression(sub), let present(Binding.TuplePattern) = sf.binding { true } else { false }) { present(sub) } else { none }
                    } else { none }
                    if let DataType.RawOptionalCell(prod) = value.value_type {
                        let matched = builder.continuation(none, at, false, alloc.vec.from_array([DataType.ReadProductPlace(prod)]))
                        let taken = builder.edge(matched)
                        builder.close(Terminator.BranchOptionalCell(prod, value.slot, take taken, take missed))
                        builder.enter(matched, 1usize)
                        let data = try builder.pop_value(at)
                        if let present(index) = binding_index { try builder.bind(expressions, index, data, at) }
                    } else if let DataType.ByteSlicePointer(access) = value.value_type {
                        let ptr_ty = mettle_types.ThinPointer(access, Pointee.Scalar(Scalar.U8))
                        builder.emit_value(Operation.Ext(ExtOp.make(25u8, DataType.Pointer(ptr_ty), value.slot)), DataType.Pointer(ptr_ty), at)
                        let raw_ptr = try builder.pop_value(at)
                        builder.emit_value(Operation.NullPointer(ptr_ty), DataType.Pointer(ptr_ty), at)
                        let null_ptr = try builder.pop_value(at)
                        builder.emit(Operation.PointerEqual(false, raw_ptr.slot, null_ptr.slot), Scalar.Bool, at)
                        let is_non_null = try builder.pop_value(at)
                        let matched = builder.continuation(none, at, false, alloc.vec.from_array([DataType.BorrowedBytes]))
                        builder.emit_value(Operation.RawToByteSlice(value.slot), DataType.BorrowedBytes, at)
                        let view_v = try builder.pop_value(at)
                        let base_e = builder.edge(matched)
                        var full = alloc.vec.from_array([view_v.slot])
                        for ex in base_e.arguments.as_slice() { full.push(ex) }
                        builder.close(Terminator.Branch(is_non_null.slot, Edge(matched, take full), take missed))
                        builder.enter(matched, 1usize)
                        let data = try builder.pop_value(at)
                        if let present(index) = binding_index { try builder.bind(expressions, index, data, at) }
                        else if pat_node.children.end - pat_node.children.begin >= 2u32 {
                            try lower_nested_pattern(mut builder, source, parsed, expressions, checked, child(parsed, pat_node, 1usize), data, present(alternative), mark, present(id))
                        }
                    } else if let DataType.Optional(payload) = value.value_type {
                        let pay_ty = payload.value_type()
                        if let present(source_root) = value.root {
                            let dest = builder.new_root(pay_ty)
                            let present(dest_root) = dest.root else { throw LoweringError.Inconsistent(at) }
                            let matched = builder.continuation(none, at)
                            let taken = builder.edge(matched)
                            builder.close(Terminator.SwitchOwnedOptional(payload, source_root, dest_root, take taken, take missed))
                            builder.enter(matched)
                            if let present(sub) = sub_opt {
                                try lower_tuple_pattern(mut builder, source, parsed, expressions, checked, sub, dest, present(alternative), mark, present(id))
                            } else if let present(index) = binding_index {
                                try builder.bind(expressions, index, dest, at)
                            } else if pat_node.children.end - pat_node.children.begin >= 2u32 {
                                try lower_nested_pattern(mut builder, source, parsed, expressions, checked, child(parsed, pat_node, 1usize), dest, present(alternative), mark, present(id))
                            } else { builder.drop_value(dest, at) }
                        } else {
                            let matched = builder.continuation(present(pay_ty), at)
                            let taken = builder.edge(matched)
                            builder.close(Terminator.SwitchOptional(payload, value.slot, take taken, take missed))
                            builder.enter(matched)
                            let data = try builder.pop_value(at)
                            if let present(sub) = sub_opt {
                                try lower_tuple_pattern(mut builder, source, parsed, expressions, checked, sub, data, present(alternative), mark, present(id))
                            } else if let present(index) = binding_index {
                                let stored = if data.root.is_none() && expressions.local_is_addressed(index) && data.value_type.stored_type().is_none() && data.value_type.as_place().is_present() {
                                    try builder.address(data, at)
                                    try builder.pop_value(at)
                                } else { data }
                                try builder.bind(expressions, index, stored, at)
                            }
                            else if pat_node.children.end - pat_node.children.begin >= 2u32 {
                                try lower_nested_pattern(mut builder, source, parsed, expressions, checked, child(parsed, pat_node, 1usize), data, present(alternative), mark, present(id))
                            }
                        }
                    } else { throw LoweringError.Inconsistent(at) }
                } else if let present(fact) = fact_opt, let present(Binding.TaggedPattern(alternate, binding_index)) = fact.binding {
                    let DataType.Outcome(outcome) = value.value_type else { throw LoweringError.Inconsistent(at) }
                    let pat_node = parsed.nodes[child(parsed, cnode, 0usize).index as usize]
                    let sub_opt = if pat_node.children.end - pat_node.children.begin >= 2u32 {
                        let sub = child(parsed, pat_node, 1usize)
                        if parsed.nodes[sub.index as usize].kind.is(NodeKind.PatternTuple) ||
                            (if let present(sf) = expressions.expression(sub), let present(Binding.TuplePattern) = sf.binding { true } else { false }) { present(sub) } else { none }
                    } else { none }
                    let pay_ty = if alternate { outcome.err.value_type() } else { outcome.ok.value_type() }
                    let unmatch_ty = if alternate { outcome.ok.value_type() } else { outcome.err.value_type() }
                    if let present(source_root) = value.root {
                        let ok_ty = outcome.ok.value_type()
                        let err_ty = outcome.err.value_type()
                        let ok_root = if owns_value(checked, ok_ty) { builder.new_root(ok_ty).root } else { none }
                        let err_root = if owns_value(checked, err_ty) { builder.new_root(err_ty).root } else { none }
                        let matched_root = if alternate { err_root } else { ok_root }
                        let missed_root = if alternate { ok_root } else { err_root }
                        let matched = builder.continuation(if matched_root.is_present() { none } else { present(pay_ty) }, at)
                        let taken = builder.edge(matched)
                        let miss_wrap = builder.continuation(if missed_root.is_present() { none } else { present(unmatch_ty) }, at)
                        let miss_edge = builder.edge(miss_wrap)
                        if alternate {
                            builder.close(Terminator.SwitchOwnedOutcome(outcome, source_root, ok_root, err_root, take miss_edge, take taken))
                        } else {
                            builder.close(Terminator.SwitchOwnedOutcome(outcome, source_root, ok_root, err_root, take taken, take miss_edge))
                        }
                        builder.enter(miss_wrap)
                        if let present(mr) = missed_root {
                            builder.drop_value(Value(0usize, unmatch_ty, present(mr)), at)
                        } else {
                            let _ = try builder.pop_value(at)
                        }
                        let to_alt = nested_miss_edge(mut builder, present(alternative), mark, at)
                        builder.close(Terminator.Jump(take to_alt))
                        builder.enter(matched)
                        let data = if let present(mr) = matched_root { Value(0usize, pay_ty, present(mr)) } else { try builder.pop_value(at) }
                        if let present(sub) = sub_opt {
                            try lower_tuple_pattern(mut builder, source, parsed, expressions, checked, sub, data, present(alternative), mark, present(id))
                        } else if let present(index) = binding_index {
                            try builder.bind(expressions, index, data, at)
                        } else if pat_node.children.end - pat_node.children.begin >= 2u32 {
                            try lower_nested_pattern(mut builder, source, parsed, expressions, checked, child(parsed, pat_node, 1usize), data, present(alternative), mark, present(id))
                        } else { builder.drop_value(data, at) }
                    } else {
                        let matched = builder.continuation(present(pay_ty), at)
                        let taken = builder.edge(matched)
                        let miss_wrap = builder.continuation(present(unmatch_ty), at)
                        let miss_edge = builder.edge(miss_wrap)
                        if alternate {
                            builder.close(Terminator.SwitchOutcome(outcome, value.slot, take miss_edge, take taken))
                        } else {
                            builder.close(Terminator.SwitchOutcome(outcome, value.slot, take taken, take miss_edge))
                        }
                        builder.enter(miss_wrap)
                        let _ = try builder.pop_value(at)
                        let to_alt = nested_miss_edge(mut builder, present(alternative), mark, at)
                        builder.close(Terminator.Jump(take to_alt))
                        builder.enter(matched)
                        let data = try builder.pop_value(at)
                        if let present(sub) = sub_opt {
                            try lower_tuple_pattern(mut builder, source, parsed, expressions, checked, sub, data, present(alternative), mark, present(id))
                        } else if let present(index) = binding_index { try builder.bind(expressions, index, data, at) }
                        else if pat_node.children.end - pat_node.children.begin >= 2u32 {
                            try lower_nested_pattern(mut builder, source, parsed, expressions, checked, child(parsed, pat_node, 1usize), data, present(alternative), mark, present(id))
                        }
                    }
                } else if cnode.kind.is(NodeKind.Condition) {
                    let pat = child(parsed, cnode, 0usize)
                    try lower_nested_pattern(mut builder, source, parsed, expressions, checked, pat, value, present(alternative), mark, present(id))
                } else {
                    let next = builder.continuation(none, at)
                    let taken = builder.edge(next)
                    builder.close(Terminator.Branch(value.slot, take taken, take missed))
                    builder.enter(next)
                }
                let _ = alt_target
                builder.work.push(Work.IfClause(id, cond_id, position + 1u32, end, alternative, joined, mark))
            },
            Work.GuardBranch(branch, missed, joined, mark, at, pop_count) => {
                let cond = try builder.pop_value(at)
                let body_blk = builder.continuation(none, at)
                let yes = builder.edge(body_blk)
                let no = nested_miss_edge(mut builder, present(missed), mark, at)
                builder.close(Terminator.Branch(cond.slot, take yes, take no))
                builder.enter(body_blk)
                for _ in 0usize..pop_count { let _ = try builder.pop_value(at) }
                if let present(j) = joined { builder.work.push(Work.Jump(j)) }
                builder.work.push(Work.LeaveScope(mark, at))
                builder.work.push(Work.Evaluate(branch))
            },
            Work.SelectMatch(id) => { try lower_match(mut builder, source, parsed, expressions, signature, id, checked) },
            Work.EnterReadArm(block, prefix) => { builder.enter(block, prefix) },
            Work.TestPattern(id) => {
                try lower_pattern_test(mut builder, source, parsed, expressions, checked, id, parsed.nodes[id.index as usize].span)
            },
            Work.LoopEnd(at) => { throw LoweringError.Inconsistent(at) },
            Work.ForStep(at, _) => { throw LoweringError.Inconsistent(at) },
            Work.ContinueLoop(at) => { try builder.continue_loop(builder.loops.len() - 1usize, at) },
            Work.Transfer(id) => {
                let item = parsed.nodes[id.index as usize]
                let at = item.span
                let present(fact) = expressions.expression(id) else { throw LoweringError.Inconsistent(at) }
                let present(Binding.Loop(target)) = fact.binding else { throw LoweringError.Inconsistent(at) }
                var index = builder.loops.len()
                while index > 0usize && builder.loops[index - 1usize].id != target.index { index -= 1usize }
                if index == 0usize { throw LoweringError.Inconsistent(at) }
                let frame = builder.loops[index - 1usize]
                if item.kind.is(NodeKind.Break) {
                    let value = try builder.pop_value(at)
                    if value.root.is_present() { throw LoweringError.Unsupported(at) }
                    builder.drop_roots(frame.first_root, at)
                    let present(exit) = frame.exit else { throw LoweringError.Inconsistent(at) }
                    let edge = try builder.loop_edge(exit, frame, frame.pending,
                        if frame.value_exit { present(value.slot) } else { none }, at)
                    builder.close(Terminator.Jump(take edge))
                } else { try builder.continue_loop(index - 1usize, at) }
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
                    } else if owns_value(checked, owner.value_type), let DataType.Optional(CopyPayload.Product(p)) = owner.value_type {
                        builder.emit_value(Operation.BorrowOwned(r, false), owner.value_type, at)
                        let bv = try builder.pop_value(at)
                        builder.emit_value(Operation.Ext(ExtOp.make(3u8, DataType.RawOptionalCell(p), bv.slot)), DataType.RawOptionalCell(p), at)
                    } else if let DataType.Optional(_) | DataType.Outcome(_) = owner.value_type {
                        builder.emit_value(Operation.BorrowOwned(r, false), owner.value_type, at)
                    } else if let present(rp) = owner.value_type.as_read_place() {
                        builder.emit_value(Operation.BorrowOwned(r, false), rp, at)
                    } else {
                        builder.emit_value(Operation.BorrowOwned(r, false), owner.value_type, at)
                    }
                } else {
                    builder.values.push(owner)
                }
            },
            Work.ListEnd(is_last, at) => {
                let base = try builder.pop_value(at)
                let present(list_id) = match base.value_type {
                    DataType.Product(p) | DataType.ProductPlace(p) | DataType.ReadProductPlace(p) => present(p),
                    _ => none
                } else { throw LoweringError.Inconsistent(at) }
                let fields = read checked[list_id.module_index].products[list_id.index].fields
                if fields.len() != 4usize { throw LoweringError.Inconsistent(at) }
                let FieldType.ThinPointer(_, elem_pt) = fields[0usize].field_type else { throw LoweringError.Inconsistent(at) }
                let cp = match elem_pt {
                    Pointee.Scalar(s) => CopyPayload.Scalar(s),
                    Pointee.Product(p) => CopyPayload.Product(p),
                    Pointee.Enumeration(e) => CopyPayload.Enumeration(e)
                }
                let elem_ty = cp.value_type()
                let opt_ty = DataType.Optional(cp)
                let place = if base.root.is_present() { try builder.read_value(base, at, false) } else { base }
                let ptr_dt = try field_data_type(fields[0usize].field_type, at)
                builder.emit_value(Operation.LoadField(list_id, 0usize, place.slot), ptr_dt, at)
                let ptr_v = try builder.pop_value(at)
                builder.emit_value(Operation.LoadField(list_id, 1usize, place.slot), DataType.Scalar(Scalar.Usize), at)
                let len_v = try builder.pop_value(at)
                builder.emit(Operation.Integer(Scalar.Usize, 0u128), Scalar.Usize, at)
                let zero_v = try builder.pop_value(at)
                builder.emit(Operation.Compare(Comparison.Equal, Scalar.Usize, len_v.slot, zero_v.slot), Scalar.Bool, at)
                let is_empty = try builder.pop_value(at)
                let done = builder.continuation(present(opt_ty), at)
                let base_vals = builder.values.len()
                let empty_blk = builder.continuation(none, at)
                let go_empty = builder.edge(empty_blk)
                builder.values.push(ptr_v)
                builder.values.push(len_v)
                let some_blk = builder.continuation(none, at)
                let go_some = builder.edge(some_blk)
                builder.values.truncate(base_vals)
                builder.close(Terminator.Branch(is_empty.slot, take go_empty, take go_some))
                builder.enter(empty_blk)
                builder.emit_value(Operation.ConstructOptional(cp, none), opt_ty, at)
                let je = builder.edge(done)
                builder.close(Terminator.Jump(take je))
                builder.enter(some_blk)
                let sp = builder.values[base_vals]
                let sl = builder.values[base_vals + 1usize]
                builder.values.truncate(base_vals)
                let idx_v = if is_last {
                    builder.emit(Operation.Integer(Scalar.Usize, 1u128), Scalar.Usize, at)
                    let one_v = try builder.pop_value(at)
                    builder.emit(Operation.Arithmetic(Arithmetic.Subtract, Scalar.Usize, sl.slot, one_v.slot), Scalar.Usize, at)
                    try builder.pop_value(at)
                } else {
                    builder.emit(Operation.Integer(Scalar.Usize, 0u128), Scalar.Usize, at)
                    try builder.pop_value(at)
                }
                builder.emit_value(Operation.Ext(ExtOp.make(4u8, elem_ty, sp.slot, idx_v.slot)), ptr_dt, at)
                let eptr = try builder.pop_value(at)
                builder.emit_value(Operation.Ext(ExtOp.make(5u8, elem_ty, eptr.slot)), elem_ty, at)
                let elem_v = try builder.pop_value(at)
                builder.emit_value(Operation.ConstructOptional(cp, present(elem_v.slot)), opt_ty, at)
                let js = builder.edge(done)
                builder.close(Terminator.Jump(take js))
                builder.enter(done)
            },
            Work.ForArray(id, range_id) => {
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
                    continue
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
                for ci in 0usize..arity { elem_types.push(builder.values[pending + 2usize + ci].value_type) }
                let run_body = builder.continuation(none, at, false, take elem_types)
                for ei in 0usize..count {
                    if ei + 1usize == count {
                        var lead = with_capacity<usize>(arity)
                        for ci in 0usize..arity { lead.push(builder.values[pending + 2usize + ei * arity + ci].slot) }
                        let base_e = builder.edge(run_body)
                        for ex in base_e.arguments.as_slice() { lead.push(ex) }
                        builder.close(Terminator.Jump(Edge(run_body, take lead)))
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
                        var lead = with_capacity<usize>(arity)
                        for ci in 0usize..arity { lead.push(builder.values[pending + 2usize + ei * arity + ci].slot) }
                        let base_e = builder.edge(run_body)
                        for ex in base_e.arguments.as_slice() { lead.push(ex) }
                        builder.close(Terminator.Jump(Edge(run_body, take lead)))
                        builder.enter(next)
                    }
                }
                builder.enter(run_body, arity)
                var chosen = with_capacity<Value>(arity)
                for _ in 0usize..arity { chosen.push(try builder.pop_value(at)) }
                chosen.reverse()
                if unboxed_tuple {
                    for ci in 0usize..arity {
                        let cid = child(parsed, pat_node, ci)
                        let cnode = parsed.nodes[cid.index as usize]
                        if cnode.kind.is(NodeKind.PatternWildcard) { continue }
                        let slot_opt = if let present(cf) = expressions.expression(cid), let present(Binding.Local(s)) = cf.binding {
                            present(s)
                        } else if cnode.kind.is(NodeKind.Name) {
                            let sp = read source.bytes.as_slice()[cnode.span.begin as usize..cnode.span.end as usize]
                            find_local_slot_in_subtree(source, parsed, expressions, builder, body_id, sp)
                        } else { none }
                        if let present(slot) = slot_opt {
                            var v = chosen[ci]
                            if expressions.local_is_addressed(slot) && v.root.is_none() && v.value_type.stored_type().is_none() && v.value_type.as_place().is_present() {
                                try builder.address(v, cnode.span)
                                v = try builder.pop_value(cnode.span)
                            }
                            try builder.bind(expressions, slot, v, cnode.span)
                        }
                    }
                } else if let present(Binding.Local(slot)) = fact.binding {
                    var v = chosen[0usize]
                    if expressions.local_is_addressed(slot) && v.root.is_none() && v.value_type.stored_type().is_none() && v.value_type.as_place().is_present() {
                        try builder.address(v, at)
                        v = try builder.pop_value(at)
                    }
                    try builder.bind(expressions, slot, v, at)
                } else if let present(Binding.TuplePattern) = fact.binding {
                    try lower_tuple_pattern(mut builder, source, parsed, expressions, checked, pat_id, chosen[0usize])
                }
                builder.work.push(Work.LoopEnd(at))
                builder.work.push(Work.ForStep(at, false))
                builder.work.push(Work.ContinueLoop(at))
                builder.work.push(Work.Discard(at))
                builder.work.push(Work.LeaveScope(locals, at))
                builder.work.push(Work.Evaluate(body_id))
            },
            Work.ForStart(id, range_id) => {
                let item = parsed.nodes[id.index as usize]
                let range = parsed.nodes[range_id.index as usize]
                let at = item.span
                var slice_elem: DataType? = none
                var list_elem: DataType? = none
                var map_iter: (DataType, Value)? = none
                var text_iter = false
                var set_iter = false
                var base_opt: Value? = if range.kind.is(NodeKind.Range) { none } else { present(try builder.pop_value(at)) }
                if let present(base) = base_opt, let present(iter_id) = match base.value_type {
                    DataType.Product(p) | DataType.ProductPlace(p) | DataType.ReadProductPlace(p) | DataType.RegionProduct(p, _) => present(p),
                    _ => none
                } {
                    let iprod = read checked[iter_id.module_index].products[iter_id.index]
                    let is_list = iprod.fields.len() == 4usize && (if let FieldType.ThinPointer(_, _) = iprod.fields[0usize].field_type { true } else { false })
                    let is_map = !iprod.fields.is_empty() && (if let FieldType.Product(tbl_id) = iprod.fields[0usize].field_type,
                        checked[tbl_id.module_index].products[tbl_id.index].fields.len() >= 3usize,
                        let FieldType.ThinPointer(_, Pointee.Product(_)) = checked[tbl_id.module_index].products[tbl_id.index].fields[0usize].field_type,
                        let FieldType.ThinPointer(_, Pointee.Scalar(Scalar.U8)) = checked[tbl_id.module_index].products[tbl_id.index].fields[1usize].field_type { true } else { false })
                    let is_set = !iprod.fields.is_empty() && (if let FieldType.Product(inner_map_id) = iprod.fields[0usize].field_type,
                        !checked[inner_map_id.module_index].products[inner_map_id.index].fields.is_empty(),
                        let FieldType.Product(tbl_id) = checked[inner_map_id.module_index].products[inner_map_id.index].fields[0usize].field_type,
                        checked[tbl_id.module_index].products[tbl_id.index].fields.len() >= 3usize,
                        let FieldType.ThinPointer(_, Pointee.Product(_)) = checked[tbl_id.module_index].products[tbl_id.index].fields[0usize].field_type,
                        let FieldType.ThinPointer(_, Pointee.Scalar(Scalar.U8)) = checked[tbl_id.module_index].products[tbl_id.index].fields[1usize].field_type { true } else { false })
                    if !is_list && !is_map && !is_set {
                        let present(fact) = expressions.expression(id) else { throw LoweringError.Inconsistent(at) }
                        let body_id = parsed.children[(item.children.end - 1u32) as usize]
                        let offset = if frontend.loop_label(parsed, item).is_present() { 1usize } else { 0usize }
                        let pat_id = child(parsed, item, offset)
                        if let present((next_fn, payload)) = find_iterator_next(sources, checked, iter_id) {
                            let iter_place = if let DataType.ProductPlace(_) = base.value_type { base }
                                else if base.root.is_present() { try builder.read_value(base, at, true) }
                                else {
                                    try builder.address(base, at)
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
                            let opt_ty = DataType.Optional(payload)
                            builder.emit_value(Operation.Call(next_fn, alloc.vec.from_array([cur_iter.slot])), opt_ty, at)
                            if owns_value(checked, opt_ty) { try builder.protect(opt_ty, at) }
                            let next_opt = try builder.pop_value(at)
                            let exit_edge = try builder.loop_edge(exit, frame, pending, none, at)
                            builder.loops.push(frame)
                            let elem_val = if let present(src_root) = next_opt.root {
                                let dest = builder.new_root(payload.value_type())
                                let present(dest_root) = dest.root else { throw LoweringError.Inconsistent(at) }
                                let run_body = builder.continuation(none, at)
                                let body_edge = builder.edge(run_body)
                                builder.close(Terminator.SwitchOwnedOptional(payload, src_root, dest_root, take body_edge, take exit_edge))
                                builder.enter(run_body)
                                dest
                            } else {
                                let run_body = builder.continuation(present(payload.value_type()), at)
                                let body_edge = builder.edge(run_body)
                                builder.close(Terminator.SwitchOptional(payload, next_opt.slot, take body_edge, take exit_edge))
                                builder.enter(run_body)
                                try builder.pop_value(at)
                            }
                            if let present(Binding.Local(slot)) = fact.binding {
                                var v = elem_val
                                if expressions.local_is_addressed(slot) && v.root.is_none() && v.value_type.stored_type().is_none() && v.value_type.as_place().is_present() {
                                    try builder.address(v, at)
                                    v = try builder.pop_value(at)
                                }
                                try builder.bind(expressions, slot, v, at)
                            } else if let present(Binding.TuplePattern) = fact.binding {
                                try lower_tuple_pattern(mut builder, source, parsed, expressions, checked, pat_id, elem_val)
                            } else if elem_val.root.is_present() {
                                builder.drop_value(elem_val, at)
                            }
                            if let present(br) = base.root {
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
                            continue
                        }
                        let is_place = base.value_type.stored_type().is_present()
                        let resolve_slots_bkt = if let present(Binding.Local(for_slot)) = fact.binding {
                            if let present(bt) = find_local_type_in_subtree(parsed, expressions, body_id, for_slot) { present(bt) }
                            else if let present(vt) = value_type(fact), !vt.is_scalar(Scalar.Unit) { present(vt) }
                            else { none }
                        } else { none }
                        let set_keys_info: (ProductId, ProductId, ProductId, ProductId?, bool)? = {
                            if iprod.fields.len() == 1usize, let FieldType.Product(f0) = iprod.fields[0usize].field_type {
                                let p0 = read checked[f0.module_index].products[f0.index]
                                let pair_opt: (ProductId, ProductId, ProductId?)? = if p0.fields.len() >= 3usize,
                                    let FieldType.Optional(CopyPayload.Product(slots_id) | CopyPayload.ReadProduct(slots_id)) = p0.fields[0usize].field_type {
                                    present((f0, slots_id, none))
                                } else if p0.fields.len() == 1usize, let FieldType.Product(f1) = p0.fields[0usize].field_type {
                                    let p1 = read checked[f1.module_index].products[f1.index]
                                    if p1.fields.len() >= 3usize,
                                        let FieldType.Optional(CopyPayload.Product(slots_id) | CopyPayload.ReadProduct(slots_id)) = p1.fields[0usize].field_type {
                                        present((f1, slots_id, present(f0)))
                                    } else { none }
                                } else { none }
                                if let present((inner_f, slots_id, mid_opt)) = pair_opt {
                                    let sfields = read checked[slots_id.module_index].products[slots_id.index].fields
                                    if sfields.len() >= 3usize,
                                        let FieldType.ThinPointer(_, Pointee.Product(bkt_id)) = sfields[0usize].field_type {
                                        present((inner_f, slots_id, bkt_id, mid_opt, false))
                                    } else if sfields.len() == 2usize,
                                        let FieldType.RegionSlice(Pointee.Product(mu_id), _) = sfields[0usize].field_type {
                                        let bkt_id = if !checked[mu_id.module_index].products[mu_id.index].fields.is_empty(),
                                            let FieldType.Product(inner_bkt) = checked[mu_id.module_index].products[mu_id.index].fields[0usize].field_type {
                                            inner_bkt
                                        } else { mu_id }
                                        present((inner_f, slots_id, bkt_id, mid_opt, true))
                                    } else if sfields.len() == 2usize,
                                        (match sfields[0usize].field_type {
                                            FieldType.ByteSlicePointer(_) | FieldType.RegionSlice(Pointee.Scalar(Scalar.U8), _) => true,
                                            _ => false
                                        }),
                                        let present(want_key) = resolve_slots_bkt {
                                        let norm_key = match want_key {
                                            DataType.Pointer(tp) => match tp.pointee {
                                                Pointee.Scalar(s) => DataType.Scalar(s),
                                                Pointee.Product(p) => DataType.Product(p),
                                                Pointee.Enumeration(e) => DataType.Enumeration(e)
                                            },
                                            _ => want_key.stored_type().or(want_key)
                                        }
                                        let mod_prods = read checked[slots_id.module_index].products
                                        var matched_bkt: ProductId? = none
                                        var fallback_bkt: ProductId? = none
                                        for pi in 0usize..mod_prods.len() {
                                            let cand = read mod_prods[pi]
                                            if cand.name.as_slice() != b"Bucket" || cand.fields.len() != 2usize { continue }
                                            if let success(kdt) = capture field_data_type(cand.fields[0usize].field_type, at), kdt.is(norm_key) {
                                                let cid = ProductId(slots_id.module_index, pi)
                                                if let FieldType.Scalar(Scalar.Unit) = cand.fields[1usize].field_type {
                                                    matched_bkt = present(cid)
                                                    break
                                                }
                                                if fallback_bkt.is_none() { fallback_bkt = present(cid) }
                                            }
                                        }
                                        let chosen_bkt = if matched_bkt.is_present() { matched_bkt } else { fallback_bkt }
                                        if let present(bkt_id) = chosen_bkt {
                                            present((inner_f, slots_id, bkt_id, mid_opt, true))
                                        } else { none }
                                    } else { none }
                                } else { none }
                            } else { none }
                        }
                        if let present((inner_iter_id, slots_id, bkt_id, mid_wrap, slice_slots)) = set_keys_info {
                            var cur_v = if let DataType.RegionProduct(rp, _) = base.value_type {
                                let place_ty = DataType.ReadProductPlace(rp)
                                builder.emit_value(Operation.Ext(ExtOp.make(3u8, place_ty, base.slot)), place_ty, at)
                                let pl = try builder.pop_value(at)
                                let first_id = if let present(mw) = mid_wrap { mw } else { inner_iter_id }
                                builder.emit_value(Operation.LoadField(iter_id, 0usize, pl.slot), DataType.Product(first_id), at)
                                try builder.pop_value(at)
                            } else if is_place || base.root.is_present() {
                                let pl = if base.root.is_present() { try builder.read_value(base, at, false) } else { base }
                                let first_id = if let present(mw) = mid_wrap { mw } else { inner_iter_id }
                                builder.emit_value(Operation.LoadField(iter_id, 0usize, pl.slot), DataType.Product(first_id), at)
                                try builder.pop_value(at)
                            } else {
                                let first_id = if let present(mw) = mid_wrap { mw } else { inner_iter_id }
                                builder.emit_value(Operation.Project(iter_id, 0usize, base.slot), DataType.Product(first_id), at)
                                try builder.pop_value(at)
                            }
                            if let present(mw) = mid_wrap {
                                builder.emit_value(Operation.Project(mw, 0usize, cur_v.slot), DataType.Product(inner_iter_id), at)
                                cur_v = try builder.pop_value(at)
                            }
                            let inner_v = cur_v
                            builder.emit_value(Operation.Project(inner_iter_id, 0usize, inner_v.slot), DataType.Optional(CopyPayload.Product(slots_id)), at)
                            let items_opt = try builder.pop_value(at)
                            let locals = builder.locals.len()
                            let pending = builder.values.len()
                            let exit = builder.continuation(none, at)
                            let has_slots = builder.continuation(present(DataType.Product(slots_id)), at)
                            let yes_e = builder.edge(has_slots)
                            let no_e = builder.edge(exit)
                            builder.close(Terminator.SwitchOptional(CopyPayload.Product(slots_id), items_opt.slot, take yes_e, take no_e))
                            builder.enter(has_slots)
                            let slots_v = try builder.pop_value(at)
                            let (ptr_val, ctrl_val, cap_val) = if slice_slots {
                                let items_dt = try field_data_type(checked[slots_id.module_index].products[slots_id.index].fields[0usize].field_type, at)
                                let ctrl_dt = try field_data_type(checked[slots_id.module_index].products[slots_id.index].fields[1usize].field_type, at)
                                builder.emit_value(Operation.Project(slots_id, 0usize, slots_v.slot), items_dt, at)
                                let items_sl = try builder.pop_value(at)
                                builder.emit_value(Operation.Project(slots_id, 1usize, slots_v.slot), ctrl_dt, at)
                                let ctrl_sl = try builder.pop_value(at)
                                let bkt_ptr_ty = DataType.Pointer(mettle_types.ThinPointer(mettle_types.PointerAccess.Read, Pointee.Product(bkt_id)))
                                let ctrl_ptr_ty = DataType.Pointer(mettle_types.ThinPointer(mettle_types.PointerAccess.Read, Pointee.Scalar(Scalar.U8)))
                                builder.emit_value(Operation.Ext(ExtOp.make(25u8, bkt_ptr_ty, items_sl.slot)), bkt_ptr_ty, at)
                                let pv = try builder.pop_value(at)
                                builder.emit_value(Operation.Ext(ExtOp.make(25u8, ctrl_ptr_ty, ctrl_sl.slot)), ctrl_ptr_ty, at)
                                let cv = try builder.pop_value(at)
                                let ctrl_len_slot = if let DataType.ByteSlicePointer(_) = ctrl_sl.value_type {
                                    builder.emit_value(Operation.RawToByteSlice(ctrl_sl.slot), DataType.BorrowedBytes, at)
                                    (try builder.pop_value(at)).slot
                                } else { ctrl_sl.slot }
                                builder.emit(Operation.SliceLength(ctrl_len_slot), Scalar.Usize, at)
                                let cp = try builder.pop_value(at)
                                (pv, cv, cp)
                            } else {
                                let ptr_dt = try field_data_type(checked[slots_id.module_index].products[slots_id.index].fields[0usize].field_type, at)
                                let ctrl_dt = try field_data_type(checked[slots_id.module_index].products[slots_id.index].fields[1usize].field_type, at)
                                builder.emit_value(Operation.Project(slots_id, 0usize, slots_v.slot), ptr_dt, at)
                                let pv = try builder.pop_value(at)
                                builder.emit_value(Operation.Project(slots_id, 1usize, slots_v.slot), ctrl_dt, at)
                                let cv = try builder.pop_value(at)
                                builder.emit_value(Operation.Project(slots_id, 2usize, slots_v.slot), DataType.Scalar(Scalar.Usize), at)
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
                            builder.emit_value(Operation.Ext(ExtOp.make(4u8, DataType.Scalar(Scalar.U8), cptr.slot, idx.slot)), cptr.value_type, at)
                            let cp = try builder.pop_value(at)
                            builder.emit(Operation.Ext(ExtOp.make(5u8, DataType.Scalar(Scalar.U8), cp.slot)), Scalar.U8, at)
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
                                builder.emit_value(Operation.Ext(ExtOp.make(4u8, DataType.Product(bkt_id), pv.slot, ci.slot)), pv.value_type, at)
                                let eptr = try builder.pop_value(at)
                                builder.emit_value(Operation.Ext(ExtOp.make(3u8, DataType.ReadProductPlace(bkt_id), eptr.slot)), DataType.ReadProductPlace(bkt_id), at)
                                let bkt_val = try builder.pop_value(at)
                                let key_ft = checked[bkt_id.module_index].products[bkt_id.index].fields[0usize].field_type
                                let key_dt = try field_data_type(key_ft, at)
                                var bound_val = if owns_value(checked, key_dt), let present(kp) = key_dt.as_read_place() {
                                    builder.emit_value(Operation.ProjectStorage(bkt_id, 0usize, bkt_val.slot), kp, at)
                                    try builder.pop_value(at)
                                } else {
                                    builder.emit_value(Operation.LoadField(bkt_id, 0usize, bkt_val.slot), key_dt, at)
                                    try builder.pop_value(at)
                                }
                                if expressions.local_is_addressed(slot) && bound_val.root.is_none() && bound_val.value_type.stored_type().is_none() && bound_val.value_type.as_place().is_present() {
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
                            continue
                        }
                        if iprod.name.as_slice() == b"Iter" || iprod.name.as_slice() == b"SplitPaths" {
                            let is_split = iprod.name.as_slice() == b"SplitPaths"
                            let raw_bytes = if is_split {
                                let p_dt = try field_data_type(iprod.fields[0usize].field_type, at)
                                let p_val = if let DataType.RegionProduct(rp, _) = base.value_type {
                                    let place_ty = DataType.ReadProductPlace(rp)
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
                                if let DataType.ReadByteProduct(os_id) = p_val.value_type {
                                    builder.emit_value(Operation.ProjectByteTail(os_id, p_val.slot), DataType.BorrowedBytes, at)
                                    try builder.pop_value(at)
                                } else if let DataType.Pointer(pt) = p_val.value_type, let Pointee.Product(os_id) = pt.pointee {
                                    builder.emit_value(Operation.Ext(ExtOp.make(5u8, DataType.ReadByteProduct(os_id), p_val.slot)), DataType.ReadByteProduct(os_id), at)
                                    let rbp = try builder.pop_value(at)
                                    builder.emit_value(Operation.ProjectByteTail(os_id, rbp.slot), DataType.BorrowedBytes, at)
                                    try builder.pop_value(at)
                                } else if let DataType.Pointer(_) = p_val.value_type {
                                    builder.emit_value(Operation.Ext(ExtOp.make(5u8, DataType.BorrowedBytes, p_val.slot)), DataType.BorrowedBytes, at)
                                    try builder.pop_value(at)
                                } else { p_val }
                            } else {
                                let FieldType.Product(comp_id) = iprod.fields[0usize].field_type else { throw LoweringError.Inconsistent(range.span) }
                                let comp_v = if let DataType.RegionProduct(rp, _) = base.value_type {
                                    let place_ty = DataType.ReadProductPlace(rp)
                                    builder.emit_value(Operation.Ext(ExtOp.make(3u8, place_ty, base.slot)), place_ty, at)
                                    let pl = try builder.pop_value(at)
                                    builder.emit_value(Operation.LoadField(iter_id, 0usize, pl.slot), DataType.Product(comp_id), at)
                                    try builder.pop_value(at)
                                } else if is_place || base.root.is_present() {
                                    let pl = if base.root.is_present() { try builder.read_value(base, at, false) } else { base }
                                    builder.emit_value(Operation.LoadField(iter_id, 0usize, pl.slot), DataType.Product(comp_id), at)
                                    try builder.pop_value(at)
                                } else {
                                    builder.emit_value(Operation.Project(iter_id, 0usize, base.slot), DataType.Product(comp_id), at)
                                    try builder.pop_value(at)
                                }
                                let p_dt = try field_data_type(checked[comp_id.module_index].products[comp_id.index].fields[0usize].field_type, at)
                                builder.emit_value(Operation.Project(comp_id, 0usize, comp_v.slot), p_dt, at)
                                let path_v = try builder.pop_value(at)
                                if let DataType.ReadByteProduct(path_id) = path_v.value_type {
                                    builder.emit_value(Operation.ProjectByteTail(path_id, path_v.slot), DataType.BorrowedBytes, at)
                                    try builder.pop_value(at)
                                } else if let DataType.Pointer(pt) = path_v.value_type, let Pointee.Product(path_id) = pt.pointee {
                                    builder.emit_value(Operation.Ext(ExtOp.make(5u8, DataType.ReadByteProduct(path_id), path_v.slot)), DataType.ReadByteProduct(path_id), at)
                                    let rbp = try builder.pop_value(at)
                                    builder.emit_value(Operation.ProjectByteTail(path_id, rbp.slot), DataType.BorrowedBytes, at)
                                    try builder.pop_value(at)
                                } else if let DataType.Pointer(_) = path_v.value_type {
                                    builder.emit_value(Operation.Ext(ExtOp.make(5u8, DataType.BorrowedBytes, path_v.slot)), DataType.BorrowedBytes, at)
                                    try builder.pop_value(at)
                                } else { path_v }
                            }
                            let sep: u8 = if is_split { b':' } else { b'/' }
                            let target_prod = if is_split { find_product_by_name(checked, b"PathBuf") } else { find_product_by_name(checked, b"OsStr") }
                            builder.emit(Operation.SliceLength(raw_bytes.slot), Scalar.Usize, at)
                            let total_len = try builder.pop_value(at)
                            builder.emit(Operation.Integer(Scalar.Usize, 0u128), Scalar.Usize, at)
                            let start_i = try builder.pop_value(at)
                            let locals = builder.locals.len()
                            let pending = builder.values.len()
                            let exit = builder.continuation(none, at)
                            builder.values.push(start_i)
                            builder.values.push(total_len)
                            builder.values.push(raw_bytes)
                            let header = builder.continuation(none, at)
                            let frame = LoopFrame(id.index, header, present(exit), locals, pending, false, 3usize, present(header), builder.owned.len())
                            let entry_e = builder.edge(header)
                            builder.close(Terminator.Jump(take entry_e))
                            builder.enter(header)
                            let cur_pos = builder.values[pending]
                            let cur_len = builder.values[pending + 1usize]
                            builder.emit(Operation.Compare(Comparison.Less, Scalar.Usize, cur_pos.slot, cur_len.slot), Scalar.Bool, at)
                            let has_more = try builder.pop_value(at)
                            let scan_start = builder.continuation(none, at)
                            let scan_e = builder.edge(scan_start)
                            let exit_e = try builder.loop_edge(exit, frame, pending, none, at)
                            builder.loops.push(frame)
                            builder.close(Terminator.Branch(has_more.slot, take scan_e, take exit_e))
                            builder.enter(scan_start)
                            let s0 = builder.values[pending]
                            let slen = builder.values[pending + 1usize]
                            let sbytes = builder.values[pending + 2usize]
                            builder.values.push(s0)
                            let scan_loop = builder.continuation(none, at)
                            let sl_e = builder.edge(scan_loop)
                            builder.close(Terminator.Jump(take sl_e))
                            builder.enter(scan_loop)
                            let seg_end = builder.values[pending + 3usize]
                            let slen2 = builder.values[pending + 1usize]
                            let sbytes2 = builder.values[pending + 2usize]
                            builder.emit(Operation.Compare(Comparison.Less, Scalar.Usize, seg_end.slot, slen2.slot), Scalar.Bool, at)
                            let in_b = try builder.pop_value(at)
                            let check_ch = builder.continuation(none, at)
                            let got_seg = builder.continuation(none, at)
                            let c_e = builder.edge(check_ch)
                            let g_e = builder.edge(got_seg)
                            builder.close(Terminator.Branch(in_b.slot, take c_e, take g_e))
                            builder.enter(check_ch)
                            let ce = builder.values[pending + 3usize]
                            let cb = builder.values[pending + 2usize]
                            builder.emit_value(Operation.SliceIndex(cb.slot, ce.slot, Scalar.Usize, DataType.Scalar(Scalar.U8), false), DataType.Scalar(Scalar.U8), at)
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
                            let ae = builder.values[pending + 3usize]
                            builder.emit(Operation.Integer(Scalar.Usize, 1u128), Scalar.Usize, at)
                            let one = try builder.pop_value(at)
                            builder.emit(Operation.Arithmetic(Arithmetic.Add, Scalar.Usize, ae.slot, one.slot), Scalar.Usize, at)
                            builder.values[pending + 3usize] = try builder.pop_value(at)
                            let back_sl = builder.edge(scan_loop)
                            builder.close(Terminator.Jump(take back_sl))
                            builder.enter(got_seg)
                            let seg_begin = builder.values[pending]
                            let seg_stop = builder.values[pending + 3usize]
                            let seg_len = builder.values[pending + 1usize]
                            let seg_bytes = builder.values[pending + 2usize]
                            builder.emit_value(Operation.SliceRange(seg_bytes.slot, seg_begin.slot, present(seg_stop.slot), false, DataType.Scalar(Scalar.U8)), DataType.BorrowedBytes, at)
                            let seg_slice = try builder.pop_value(at)
                            builder.emit(Operation.Compare(Comparison.Less, Scalar.Usize, seg_stop.slot, seg_len.slot), Scalar.Bool, at)
                            let has_sep = try builder.pop_value(at)
                            builder.values.push(seg_slice)
                            let next_start_blk = builder.continuation(present(DataType.Scalar(Scalar.Usize)), at)
                            let plus1_blk = builder.continuation(none, at)
                            let at_end_blk = builder.continuation(none, at)
                            let p1_e = builder.edge(plus1_blk)
                            let ae_e = builder.edge(at_end_blk)
                            builder.close(Terminator.Branch(has_sep.slot, take p1_e, take ae_e))
                            builder.enter(plus1_blk)
                            let st1 = builder.values[pending + 3usize]
                            builder.emit(Operation.Integer(Scalar.Usize, 1u128), Scalar.Usize, at)
                            let one2 = try builder.pop_value(at)
                            builder.emit(Operation.Arithmetic(Arithmetic.Add, Scalar.Usize, st1.slot, one2.slot), Scalar.Usize, at)
                            let j_p1 = builder.edge(next_start_blk)
                            builder.close(Terminator.Jump(take j_p1))
                            builder.enter(at_end_blk)
                            let st2 = builder.values[pending + 3usize]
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
                                        if pf.parameters.len() == 1usize && pf.error.is_none() && pf.result.is(DataType.Product(tp)) && pf.parameters[0usize].is_byte_view() {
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
                                        builder.emit_value(Operation.Call(cfn, alloc.vec.from_array([seg_in.slot])), DataType.Product(tp), at)
                                        if owns_value(checked, DataType.Product(tp)) { try builder.protect(DataType.Product(tp), at) }
                                        try builder.pop_value(at)
                                    } else {
                                        let z = try emit_zero_value(mut builder, checked, DataType.Product(tp), at)
                                        builder.values.push(z)
                                        if owns_value(checked, DataType.Product(tp)) { try builder.protect(DataType.Product(tp), at) }
                                        try builder.pop_value(at)
                                    }
                                } else {
                                    builder.emit_value(Operation.Ext(ExtOp.make(3u8, DataType.ReadByteProduct(tp), seg_in.slot)), DataType.ReadByteProduct(tp), at)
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
                            continue
                        }
                    }
                }
                let array = if let present(base) = base_opt {
                    if base.value_type.is_text() {
                        builder.emit_value(Operation.TextBytes(base.slot), DataType.BorrowedBytes, at)
                        let bytes_val = try builder.pop_value(at)
                        text_iter = true
                        builder.emit(Operation.Integer(Scalar.Usize, 0u128), Scalar.Usize, at)
                        builder.emit(Operation.SliceLength(bytes_val.slot), Scalar.Usize, at)
                        present((bytes_val, none))
                    } else if let DataType.Array(array) = base.value_type {
                        try builder.address(base, at)
                        let addr = try builder.pop_value(at)
                        builder.emit(Operation.Integer(Scalar.Usize, 0u128), Scalar.Usize, at)
                        builder.emit(Operation.Integer(Scalar.Usize, array.count as u128), Scalar.Usize, at)
                        present((addr, present(array)))
                    } else if let present(DataType.Array(array)) = base.value_type.stored_type() {
                        builder.emit(Operation.Integer(Scalar.Usize, 0u128), Scalar.Usize, at)
                        builder.emit(Operation.Integer(Scalar.Usize, array.count as u128), Scalar.Usize, at)
                        present((base, present(array)))
                    } else if let present(elem) = base.value_type.slice_element() {
                        slice_elem = present(elem)
                        builder.emit(Operation.Integer(Scalar.Usize, 0u128), Scalar.Usize, at)
                        builder.emit(Operation.SliceLength(base.slot), Scalar.Usize, at)
                        present((base, none))
                    } else if let present(list_id) = match base.value_type {
                        DataType.Product(p) | DataType.ProductPlace(p) | DataType.ReadProductPlace(p) => present(p),
                        _ => none
                    }, checked[list_id.module_index].products[list_id.index].fields.len() == 4usize,
                        let FieldType.ThinPointer(_, elem_pt) = checked[list_id.module_index].products[list_id.index].fields[0usize].field_type {
                        let place = if base.root.is_present() { try builder.read_value(base, at, false) } else { base }
                        let ptr_dt = try field_data_type(checked[list_id.module_index].products[list_id.index].fields[0usize].field_type, at)
                        builder.emit_value(Operation.LoadField(list_id, 0usize, place.slot), ptr_dt, at)
                        let ptr_val = try builder.pop_value(at)
                        builder.emit_value(Operation.LoadField(list_id, 1usize, place.slot), DataType.Scalar(Scalar.Usize), at)
                        let len_val = try builder.pop_value(at)
                        let mut_elem_dt = match elem_pt {
                            Pointee.Scalar(s) => DataType.Scalar(s),
                            Pointee.Product(p) => DataType.Product(p),
                            Pointee.Enumeration(e) => DataType.Enumeration(e)
                        }
                        let elem_dt = if let present(for_f) = expressions.expression(id),
                            let present(Binding.Local(for_slot)) = for_f.binding,
                            let present(body_ty) = find_local_type_in_subtree(parsed, expressions, parsed.children[(item.children.end - 1u32) as usize], for_slot),
                            (mut_elem_dt.is_scalar(Scalar.U8) && !body_ty.is_scalar(Scalar.U8)) || (if let DataType.Optional(_) = body_ty { true } else { false }) {
                            body_ty
                        } else { mut_elem_dt }
                        list_elem = present(elem_dt)
                        builder.emit(Operation.Integer(Scalar.Usize, 0u128), Scalar.Usize, at)
                        builder.values.push(len_val)
                        present((ptr_val, none))
                    } else if let present(map_id) = match base.value_type {
                        DataType.Product(p) | DataType.ProductPlace(p) | DataType.ReadProductPlace(p) => present(p),
                        _ => none
                    }, !checked[map_id.module_index].products[map_id.index].fields.is_empty(),
                        let FieldType.Product(tbl_id) = checked[map_id.module_index].products[map_id.index].fields[0usize].field_type,
                        checked[tbl_id.module_index].products[tbl_id.index].fields.len() >= 3usize,
                        let FieldType.ThinPointer(_, Pointee.Product(bkt_id)) = checked[tbl_id.module_index].products[tbl_id.index].fields[0usize].field_type,
                        let FieldType.ThinPointer(_, Pointee.Scalar(Scalar.U8)) = checked[tbl_id.module_index].products[tbl_id.index].fields[1usize].field_type {
                        let place = if base.root.is_present() { try builder.read_value(base, at, false) } else { base }
                        builder.emit_value(Operation.ProjectStorage(map_id, 0usize, place.slot), DataType.ReadProductPlace(tbl_id), at)
                        let tbl_place = try builder.pop_value(at)
                        let ptr_dt = try field_data_type(checked[tbl_id.module_index].products[tbl_id.index].fields[0usize].field_type, at)
                        let ctrl_dt = try field_data_type(checked[tbl_id.module_index].products[tbl_id.index].fields[1usize].field_type, at)
                        builder.emit_value(Operation.LoadField(tbl_id, 0usize, tbl_place.slot), ptr_dt, at)
                        let ptr_val = try builder.pop_value(at)
                        builder.emit_value(Operation.LoadField(tbl_id, 1usize, tbl_place.slot), ctrl_dt, at)
                        let ctrl_val = try builder.pop_value(at)
                        builder.emit_value(Operation.LoadField(tbl_id, 2usize, tbl_place.slot), DataType.Scalar(Scalar.Usize), at)
                        let cap_val = try builder.pop_value(at)
                        map_iter = present((DataType.Product(bkt_id), ctrl_val))
                        builder.emit(Operation.Integer(Scalar.Usize, 0u128), Scalar.Usize, at)
                        builder.values.push(cap_val)
                        present((ptr_val, none))
                    } else if let present(set_id) = match base.value_type {
                        DataType.Product(p) | DataType.ProductPlace(p) | DataType.ReadProductPlace(p) => present(p),
                        _ => none
                    }, !checked[set_id.module_index].products[set_id.index].fields.is_empty(),
                        let FieldType.Product(inner_map_id) = checked[set_id.module_index].products[set_id.index].fields[0usize].field_type,
                        !checked[inner_map_id.module_index].products[inner_map_id.index].fields.is_empty(),
                        let FieldType.Product(tbl_id) = checked[inner_map_id.module_index].products[inner_map_id.index].fields[0usize].field_type,
                        checked[tbl_id.module_index].products[tbl_id.index].fields.len() >= 3usize,
                        let FieldType.ThinPointer(_, Pointee.Product(bkt_id)) = checked[tbl_id.module_index].products[tbl_id.index].fields[0usize].field_type,
                        let FieldType.ThinPointer(_, Pointee.Scalar(Scalar.U8)) = checked[tbl_id.module_index].products[tbl_id.index].fields[1usize].field_type {
                        let place = if base.root.is_present() { try builder.read_value(base, at, false) } else { base }
                        builder.emit_value(Operation.ProjectStorage(set_id, 0usize, place.slot), DataType.ReadProductPlace(inner_map_id), at)
                        let map_place = try builder.pop_value(at)
                        builder.emit_value(Operation.ProjectStorage(inner_map_id, 0usize, map_place.slot), DataType.ReadProductPlace(tbl_id), at)
                        let tbl_place = try builder.pop_value(at)
                        let ptr_dt = try field_data_type(checked[tbl_id.module_index].products[tbl_id.index].fields[0usize].field_type, at)
                        let ctrl_dt = try field_data_type(checked[tbl_id.module_index].products[tbl_id.index].fields[1usize].field_type, at)
                        builder.emit_value(Operation.LoadField(tbl_id, 0usize, tbl_place.slot), ptr_dt, at)
                        let ptr_val = try builder.pop_value(at)
                        builder.emit_value(Operation.LoadField(tbl_id, 1usize, tbl_place.slot), ctrl_dt, at)
                        let ctrl_val = try builder.pop_value(at)
                        builder.emit_value(Operation.LoadField(tbl_id, 2usize, tbl_place.slot), DataType.Scalar(Scalar.Usize), at)
                        let cap_val = try builder.pop_value(at)
                        set_iter = true
                        map_iter = present((DataType.Product(bkt_id), ctrl_val))
                        builder.emit(Operation.Integer(Scalar.Usize, 0u128), Scalar.Usize, at)
                        builder.values.push(cap_val)
                        present((ptr_val, none))
                    } else if let present(iter_id) = match base.value_type {
                        DataType.Product(p) | DataType.ProductPlace(p) | DataType.ReadProductPlace(p) => present(p),
                        _ => none
                    }, checked[iter_id.module_index].products[iter_id.index].name.as_slice() == b"Chars",
                        checked[iter_id.module_index].products[iter_id.index].fields.len() == 3usize {
                        let iprod = read checked[iter_id.module_index].products[iter_id.index]
                        let is_place = base.value_type.stored_type().is_present()
                        let place = if base.root.is_present() { try builder.read_value(base, at, false) } else { base }
                        let b_dt = try field_data_type(iprod.fields[0usize].field_type, at)
                        if is_place || base.root.is_present() {
                            builder.emit_value(Operation.LoadField(iter_id, 0usize, place.slot), b_dt, at)
                        } else {
                            builder.emit_value(Operation.Project(iter_id, 0usize, place.slot), b_dt, at)
                        }
                        let bytes_val = try builder.pop_value(at)
                        if is_place || base.root.is_present() {
                            builder.emit_value(Operation.LoadField(iter_id, 1usize, place.slot), DataType.Scalar(Scalar.Usize), at)
                        } else {
                            builder.emit_value(Operation.Project(iter_id, 1usize, place.slot), DataType.Scalar(Scalar.Usize), at)
                        }
                        let front_val = try builder.pop_value(at)
                        if is_place || base.root.is_present() {
                            builder.emit_value(Operation.LoadField(iter_id, 2usize, place.slot), DataType.Scalar(Scalar.Usize), at)
                        } else {
                            builder.emit_value(Operation.Project(iter_id, 2usize, place.slot), DataType.Scalar(Scalar.Usize), at)
                        }
                        let back_val = try builder.pop_value(at)
                        text_iter = true
                        builder.values.push(front_val)
                        builder.values.push(back_val)
                        present((bytes_val, none))
                    } else { throw LoweringError.Inconsistent(range.span) }
                } else { none }
                let inclusive = array.is_none() && (try operator(source, range)) == b"..="
                let upper = try builder.pop_value(at)
                let lower = try builder.pop_value(at)
                let present(fact) = expressions.expression(id) else { throw LoweringError.Inconsistent(at) }
                let locals = builder.locals.len()
                let pending = builder.values.len()
                let exit = builder.continuation(none, at)
                builder.values.push(lower)
                builder.values.push(upper)
                if let present((base, _)) = array { builder.values.push(base) }
                if let present((_, ctrl_val)) = map_iter { builder.values.push(ctrl_val) }
                let header = builder.continuation(none, at)
                let frame = LoopFrame(id.index, header, present(exit), locals, pending, false,
                    2usize + (array.is_present() as usize) + (map_iter.is_present() as usize), none, builder.owned.len())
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
                builder.enter(run_body)
                if let present((DataType.Product(bkt_id), _)) = map_iter {
                    let index = builder.values[pending]
                    let ctrl_ptr = builder.values[pending + 3usize]
                    builder.emit_value(Operation.Ext(ExtOp.make(4u8, DataType.Scalar(Scalar.U8), ctrl_ptr.slot, index.slot)), ctrl_ptr.value_type, at)
                    let cp = try builder.pop_value(at)
                    builder.emit(Operation.Ext(ExtOp.make(5u8, DataType.Scalar(Scalar.U8), cp.slot)), Scalar.U8, at)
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
                        builder.emit_value(Operation.Ext(ExtOp.make(4u8, DataType.Product(bkt_id), ptr_val.slot, cur_idx.slot)), ptr_val.value_type, at)
                        let elem_ptr = try builder.pop_value(at)
                        builder.emit_value(Operation.Ext(ExtOp.make(3u8, DataType.ReadProductPlace(bkt_id), elem_ptr.slot)), DataType.ReadProductPlace(bkt_id), at)
                        let bkt_val = try builder.pop_value(at)
                        let bound_val = if set_iter {
                            let key_ft = checked[bkt_id.module_index].products[bkt_id.index].fields[0usize].field_type
                            let key_dt = try field_data_type(key_ft, at)
                            if owns_value(checked, key_dt), let present(kp) = key_dt.as_read_place() {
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
                    var value = if text_iter {
                        let base = builder.values[pending + 2usize]
                        builder.emit_value(Operation.SliceIndex(base.slot, index.slot, Scalar.Usize, DataType.Scalar(Scalar.U8), false), DataType.Scalar(Scalar.U8), at)
                        let b_val = try builder.pop_value(at)
                        builder.emit(Operation.Cast(Scalar.U8, Scalar.Char, b_val.slot), Scalar.Char, at)
                        try builder.pop_value(at)
                    } else if let present((_, present(array))) = array {
                        let base = builder.values[pending + 2usize]
                        let place = if base.value_type.is_read_place() { DataType.ReadScalarPlace(array.element) }
                            else { DataType.ScalarPlace(array.element) }
                        builder.emit_value(Operation.IndexArray(array, base.slot, index.slot, Scalar.Usize), place, at)
                        let address = try builder.pop_value(at)
                        try builder.load(address, at)
                    } else if let present(elem) = slice_elem {
                        let base = builder.values[pending + 2usize]
                        if let DataType.Product(p) = elem, owns_value(checked, elem) {
                            builder.emit_value(Operation.Ext(ExtOp(21u8, 0u8, 1u8, Scalar.Unit, p.module_index, p.index, base.slot, index.slot, 0usize)), DataType.ReadProductPlace(p), at)
                            try builder.pop_value(at)
                        } else if let DataType.Enumeration(e) = elem, owns_value(checked, elem) {
                            let ptr_ty = DataType.Pointer(mettle_types.ThinPointer(mettle_types.PointerAccess.Read, Pointee.Enumeration(e)))
                            builder.emit_value(Operation.Ext(ExtOp.make(25u8, ptr_ty, base.slot)), ptr_ty, at)
                            let sptr = try builder.pop_value(at)
                            builder.emit_value(Operation.Ext(ExtOp.make(4u8, elem, sptr.slot, index.slot)), ptr_ty, at)
                            let eptr = try builder.pop_value(at)
                            builder.emit_value(Operation.Ext(ExtOp.make(3u8, DataType.ReadEnumPlace(e), eptr.slot)), DataType.ReadEnumPlace(e), at)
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
                        if owns_value(checked, elem) { try builder.protect(elem, at) }
                        try builder.pop_value(at)
                    } else { index }
                    if expressions.local_is_addressed(slot) && value.value_type.stored_type().is_none() && value.value_type.as_place().is_present() {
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
                        if let DataType.Product(p) = elem, owns_value(checked, elem) {
                            builder.emit_value(Operation.Ext(ExtOp(21u8, 0u8, 1u8, Scalar.Unit, p.module_index, p.index, base.slot, index.slot, 0usize)), DataType.ReadProductPlace(p), at)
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
                        if owns_value(checked, elem) { try builder.protect(elem, at) }
                        try builder.pop_value(at)
                    } else { index }
                    try lower_tuple_pattern(mut builder, source, parsed, expressions, checked, pat_id, value)
                } else if let present(Binding.TuplePattern) = fact.binding, let present(elem) = slice_elem {
                    let index = builder.values[pending]
                    let base = builder.values[pending + 2usize]
                    builder.emit_value(Operation.SliceIndex(base.slot, index.slot, Scalar.Usize, elem, false), elem, at)
                    let value = try builder.pop_value(at)
                    let pat_offset = if frontend.loop_label(parsed, item).is_present() { 1usize } else { 0usize }
                    try lower_tuple_pattern(mut builder, source, parsed, expressions, checked, child(parsed, item, pat_offset), value)
                }
                let base_temp_root: (usize, bool)? = if let present(b) = base_opt, let present(r) = b.root {
                    var in_local = false
                    for lb in builder.locals.as_slice() {
                        if lb.value.root == present(r) { in_local = true; break }
                    }
                    if !in_local {
                        let forget_it = if let present(el) = list_elem { owns_value(checked, el) } else { false }
                        present((r, forget_it))
                    } else { none }
                } else { none }
                if let present((br, forget_it)) = base_temp_root {
                    if forget_it { builder.work.push(Work.ForgetRoot(br, at)) }
                    else { builder.work.push(Work.DropRoot(br, at)) }
                }
                builder.work.push(Work.LoopEnd(at))
                builder.work.push(Work.ForStep(at, inclusive))
                builder.work.push(Work.ContinueLoop(at))
                builder.work.push(Work.Discard(at))
                builder.work.push(Work.LeaveScope(locals, at))
                builder.work.push(Work.Evaluate(parsed.children[(item.children.end - 1u32) as usize]))
            },
            Work.LoopBody(id, condition_id) => {
                let item = parsed.nodes[id.index as usize]
                let at = item.span
                if builder.loops.is_empty() { throw LoweringError.Inconsistent(at) }
                let frame = builder.loops[builder.loops.len() - 1usize]
                if let present(condition_node) = condition_id {
                    let condition = try builder.pop_value(at)
                    let literal = frontend.literal_condition(source, condition_node)
                    if literal != present(true) {
                        let present(exit) = frame.exit else { throw LoweringError.Inconsistent(at) }
                        if literal == present(false) {
                            let edge = builder.edge(exit)
                            builder.close(Terminator.Jump(take edge))
                            continue
                        }
                        let body_block = builder.continuation(none, at)
                        builder.branch(condition.slot, body_block, exit)
                        builder.enter(body_block)
                    }
                }
                builder.work.push(Work.ContinueLoop(at))
                builder.work.push(Work.Discard(at))
                builder.work.push(Work.Evaluate(parsed.children[(item.children.end - 1u32) as usize]))
            },
            Work.WhileSingle(id, clause) => {
                let item = parsed.nodes[id.index as usize]
                let cnode = parsed.nodes[clause.index as usize]
                let at = cnode.span
                let present(fact) = expressions.expression(clause) else { throw LoweringError.Inconsistent(at) }
                let value = try builder.pop_value(at)
                let frame = builder.loops[builder.loops.len() - 1usize]
                let present(exit) = frame.exit else { throw LoweringError.Inconsistent(at) }
                let missed = try builder.loop_edge(exit, frame, frame.pending, none, at)
                let present(Binding.OptionalPattern(binding_index)) = fact.binding else { throw LoweringError.Inconsistent(at) }
                let DataType.Optional(payload) = value.value_type else { throw LoweringError.Inconsistent(at) }
                let pat_node = parsed.nodes[child(parsed, cnode, 0usize).index as usize]
                let sub_opt = if pat_node.children.end - pat_node.children.begin >= 2u32 {
                    let sub = child(parsed, pat_node, 1usize)
                    if let present(sf) = expressions.expression(sub), let present(Binding.TuplePattern) = sf.binding { present(sub) } else { none }
                } else { none }
                let data = if let present(src_root) = value.root {
                    let dest = builder.new_root(payload.value_type())
                    let present(dest_root) = dest.root else { throw LoweringError.Inconsistent(at) }
                    let matched = builder.continuation(none, at)
                    let taken = builder.edge(matched)
                    builder.close(Terminator.SwitchOwnedOptional(payload, src_root, dest_root, take taken, take missed))
                    builder.enter(matched)
                    dest
                } else {
                    let matched = builder.continuation(present(payload.value_type()), at)
                    let taken = builder.edge(matched)
                    builder.close(Terminator.SwitchOptional(payload, value.slot, take taken, take missed))
                    builder.enter(matched)
                    try builder.pop_value(at)
                }
                if let present(sub) = sub_opt {
                    try lower_tuple_pattern(mut builder, source, parsed, expressions, checked, sub, data, present(exit), frame.locals, present(id))
                } else if let present(index) = binding_index { try builder.bind(expressions, index, data, at) }
                else if pat_node.children.end - pat_node.children.begin >= 2u32 {
                    try lower_nested_pattern(mut builder, source, parsed, expressions, checked, child(parsed, pat_node, 1usize), data, present(exit), frame.locals, present(id))
                } else if data.root.is_present() { builder.drop_value(data, at) }
                builder.work.push(Work.Discard(item.span))
                builder.work.push(Work.Evaluate(parsed.children[(item.children.end - 1u32) as usize]))
            },
            Work.WhileClause(id, position, end) => {
                let item = parsed.nodes[id.index as usize]
                if position == end {
                    builder.work.push(Work.Discard(item.span))
                    builder.work.push(Work.Evaluate(parsed.children[(item.children.end - 1u32) as usize]))
                } else {
                    let clause = parsed.children[position as usize]
                    let present(fact) = expressions.expression(clause) else { throw LoweringError.Inconsistent(item.span) }
                    builder.work.push(Work.WhileGuard(id, position, end))
                    if let present(Binding.OptionalPattern(_)) = fact.binding {
                        builder.work.push(Work.Evaluate(child(parsed, parsed.nodes[clause.index as usize], 1usize)))
                    } else { builder.work.push(Work.Evaluate(clause)) }
                }
            },
            Work.WhileGuard(id, position, end) => {
                let clause = parsed.children[position as usize]
                let at = parsed.nodes[clause.index as usize].span
                let present(fact) = expressions.expression(clause) else { throw LoweringError.Inconsistent(at) }
                let value = try builder.pop_value(at)
                let literal = frontend.literal_condition(source, clause)
                if literal != present(true) {
                    let frame = builder.loops[builder.loops.len() - 1usize]
                    let present(exit) = frame.exit else { throw LoweringError.Inconsistent(at) }
                    let raw_missed = try builder.loop_edge(exit, frame, frame.pending, none, at)
                    var has_clause_owned = false
                    for li in frame.locals..builder.locals.len() {
                        if builder.locals[li].value.root.is_present() { has_clause_owned = true; break }
                    }
                    let missed = if has_clause_owned {
                        let drop_blk = builder.continuation(none, at)
                        let to_drop = builder.edge(drop_blk)
                        let prev = builder.current
                        var saved_vals = List<Value>()
                        for v in builder.values.as_slice() { saved_vals.push(v) }
                        var saved_slots = List<usize>()
                        for lb in builder.locals.as_slice() { saved_slots.push(lb.value.slot) }
                        builder.enter(drop_blk)
                        for li in frame.locals..builder.locals.len() {
                            builder.drop_value(builder.locals[li].value, at)
                        }
                        let to_exit = try builder.loop_edge(exit, frame, frame.pending, none, at)
                        builder.close(Terminator.Jump(take to_exit))
                        for li in 0usize..saved_slots.len() { builder.locals[li].value.slot = saved_slots[li] }
                        builder.values = take saved_vals
                        builder.current = prev
                        take to_drop
                    } else { take raw_missed }
                    if literal == present(false) {
                        builder.close(Terminator.Jump(take missed))
                        continue
                    }
                    if let present(Binding.OptionalPattern(binding_index)) = fact.binding {
                        let cnode = parsed.nodes[clause.index as usize]
                        let DataType.Optional(payload) = value.value_type else { throw LoweringError.Inconsistent(at) }
                        let pat_node = parsed.nodes[child(parsed, cnode, 0usize).index as usize]
                        let sub_opt = if pat_node.children.end - pat_node.children.begin >= 2u32 {
                            let sub = child(parsed, pat_node, 1usize)
                            if let present(sf) = expressions.expression(sub), let present(Binding.TuplePattern) = sf.binding { present(sub) } else { none }
                        } else { none }
                        let data = if let present(src_root) = value.root {
                            let dest = builder.new_root(payload.value_type())
                            let present(dest_root) = dest.root else { throw LoweringError.Inconsistent(at) }
                            let matched = builder.continuation(none, at)
                            let taken = builder.edge(matched)
                            builder.close(Terminator.SwitchOwnedOptional(payload, src_root, dest_root, take taken, take missed))
                            builder.enter(matched)
                            dest
                        } else {
                            let matched = builder.continuation(present(payload.value_type()), at)
                            let taken = builder.edge(matched)
                            builder.close(Terminator.SwitchOptional(payload, value.slot, take taken, take missed))
                            builder.enter(matched)
                            try builder.pop_value(at)
                        }
                        if let present(sub) = sub_opt {
                            try lower_tuple_pattern(mut builder, source, parsed, expressions, checked, sub, data, present(exit), frame.locals, present(id))
                        } else if let present(index) = binding_index { try builder.bind(expressions, index, data, at) }
                        else if pat_node.children.end - pat_node.children.begin >= 2u32 {
                            try lower_nested_pattern(mut builder, source, parsed, expressions, checked, child(parsed, pat_node, 1usize), data, present(exit), frame.locals, present(id))
                        } else if data.root.is_present() { builder.drop_value(data, at) }
                    } else {
                        let next = builder.continuation(none, at)
                        let taken = builder.edge(next)
                        builder.close(Terminator.Branch(value.slot, take taken, take missed))
                        builder.enter(next)
                    }
                }
                builder.work.push(Work.WhileClause(id, position + 1u32, end))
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
                } else if and { try builder.select(Work.Evaluate(right), Work.Boolean(false, at), present(DataType.Scalar(Scalar.Bool)), at) }
                else { try builder.select(Work.Boolean(true, at), Work.Evaluate(right), present(DataType.Scalar(Scalar.Bool)), at) }
            },
            Work.SelectChain(id, position) => {
                let at = parsed.nodes[id.index as usize].span
                if let present(literal) = frontend.literal_condition(source, parsed.children[(position - 1u32) as usize]) {
                    if literal {
                        let _ = try builder.pop_value(at)
                        builder.work.push(Work.Chain(id, position))
                    }
                } else { try builder.select(Work.Chain(id, position), Work.Boolean(false, at), present(DataType.Scalar(Scalar.Bool)), at) }
            },
        }
    }
    if !builder.blocks[builder.current].terminator.is_present() {
        if constructed.is_none() {
            let val = try builder.pop_value(span)
            let converted = try coerce_value_to(mut builder, checked, val, signature.result, span)
            builder.values.push(converted)
        }
        try builder.finish_result(constructed, span)
        if !builder.values.is_empty() { throw LoweringError.Inconsistent(span) }
    }
    if builder.locals.len() != parameter_locals { throw LoweringError.Inconsistent(span) }
    if expressions.has_place_takes() || !builder.owned.is_empty() { try verify_initialization(builder.blocks) }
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
    if effective_result_source.is_none(), let DataType.ProductPlace(_) = signature.result, !signature.parameters.is_empty() {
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
    Function(take parameters, signature.result, take blocks, declaration, signature.inline_hint, signature.track_caller, signature.unsafe_call, take symbol,
        signature.error, effective_result_source, take builder.owned)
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

pub fn check_initialization(read sources: List<SourceModule>, read checked: List<CheckedModule>): Unit throws LoweringError {
    let arrays = static_array_ids(checked)
    for index in 0usize..checked.len() {
        let facts = read checked[index]
        for function in 0usize..facts.bodies.len() {
            let body = read facts.bodies[function]
            if body.expression_count() == 0usize { continue }
            let signature = read facts.functions[function]
            if signature.result_source.is_none(), let DataType.ProductPlace(id) = signature.result {
                let lowered = try lower_function(sources, index, body, signature, checked, arrays)
                if let failure(error) = capture mettle_ir.verify_result_initialization(lowered, checked[id.module_index].products[id.index].fields.len()) {
                    throw LoweringError.Invalid(error)
                }
            } else if body.has_place_takes() {
                let _ = try lower_function(sources, index, body, signature, checked, arrays)
            }
        }
    }
}

pub fn lower(read sources: List<SourceModule>, read checked: List<CheckedModule>): VerifiedProgram throws LoweringError {
    if sources.len() != checked.len() { throw LoweringError.Inconsistent(Span(0, 0, 0)) }
    var modules = List<Module>()
    var entry: FunctionId? = none
    let arrays = static_array_ids(checked)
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
        for function in 0usize..facts.functions.len() {
            if facts.bodies[function].expression_count() == 0usize { continue }
            if let present(kind) = facts.async_functions.get(function) {
                match kind {
                    AsyncKind.Poll(coro_id, _, _, body_params, _) => {
                        let plan = try plan_coroutine_product(source.syntax, facts.bodies[function], checked, body_params)
                        let _ = coro_plans.insert(coro_id.index, take plan)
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
                    present(symbol.duplicate()), none, none, List<mettle_ir.OwnedRoot>()))
                continue
            }
            let body_index = signature.body.index as usize
            if body_index >= source.syntax.nodes.len() {
                throw LoweringError.Inconsistent(Span(0, 0, 0))
            }
            if facts.bodies[function].expression_count() == 0usize {
                let declaration = signature.declaration.index as usize
                let decl_span = if declaration < source.syntax.nodes.len() { source.syntax.nodes[declaration].span } else { Span(0, 0, 0) }
                var parameters = with_capacity<DataType>(signature.parameters.len())
                for parameter in signature.parameters.as_slice() { parameters.push(parameter) }
                functions.push(Function(take parameters, signature.result, List<Block>(),
                    decl_span, signature.inline_hint, signature.track_caller, signature.unsafe_call,
                    none, signature.error, signature.result_source, List<mettle_ir.OwnedRoot>()))
                continue
            }
            if let present(kind) = facts.async_functions.get(function) {
                match kind {
                    AsyncKind.Constructor(coro_id, _) => {
                        let present(plan) = coro_plans.get(coro_id.index) else { throw LoweringError.Inconsistent(Span(0, 0, 0)) }
                        functions.push(try lower_async_constructor(plan, coro_id, signature, checked,
                            source.syntax.nodes[body_index].span))
                    },
                    AsyncKind.Poll(coro_id, poll_enum, body_error, body_params, body_result) => {
                        let plan = try plan_coroutine_product(source.syntax, facts.bodies[function], checked, body_params)
                        var copied_params = with_capacity<DataType>(body_params.len())
                        for p in body_params.as_slice() { copied_params.push(p) }
                        functions.push(try lower_function(sources, index, facts.bodies[function], signature, checked, arrays,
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
                    none, signature.error, signature.result_source, List<mettle_ir.OwnedRoot>()))
                continue
            }
            let auditing = std.env.var_os(std.ffi.os_str_from_text("METTLE_AUDIT")).is_present()
            if auditing {
                match take capture lower_function(sources, index, facts.bodies[function], signature, checked, arrays) {
                    success(lowered) => functions.push(take lowered),
                    failure(err) => {
                        let (kind_str, err_span) = match err {
                            LoweringError.Inconsistent(sp) => ("inconsistent", sp),
                            LoweringError.Unsupported(sp) => ("unsupported", sp),
                            LoweringError.Invalid(inv) => ("invalid", inv.span),
                            LoweringError.Uninitialized(sp) => ("uninit", sp)
                        }
                        let src_idx = err_span.source as usize
                        var line = 1usize
                        var col = 1usize
                        var ls = 0usize
                        var le = 0usize
                        if src_idx < sources.len() {
                            let bs = source_file(sources, src_idx).bytes.as_slice()
                            let pos = if (err_span.begin as usize) < bs.len() { err_span.begin as usize } else { bs.len() }
                            var bi = 0usize
                            while bi < pos {
                                if bs[bi] == b'\n' { line += 1usize; col = 1usize; ls = bi + 1usize }
                                else { col += 1usize }
                                bi += 1usize
                            }
                            le = pos
                            while le < bs.len() && bs[le] != b'\n' && bs[le] != b'\r' { le += 1usize }
                            let line_txt = match core.text.from_utf8(read bs[ls..le]) { success(t) => t, failure(_) => "" }
                            std.io.eprint(f"[AUDIT:lower] {kind_str} mod={src_idx}:{line}:{col} | {line_txt}\n")
                        } else {
                            std.io.eprint(f"[AUDIT:lower] {kind_str} mod={src_idx}\n")
                        }
                        let declaration = signature.declaration.index as usize
                        let decl_span = if declaration < source.syntax.nodes.len() { source.syntax.nodes[declaration].span } else { Span(0, 0, 0) }
                        var parameters = with_capacity<DataType>(signature.parameters.len())
                        for parameter in signature.parameters.as_slice() { parameters.push(parameter) }
                        functions.push(Function(take parameters, signature.result, List<Block>(),
                            decl_span, signature.inline_hint, signature.track_caller, signature.unsafe_call,
                            none, signature.error, signature.result_source, List<mettle_ir.OwnedRoot>()))
                    }
                }
            } else {
                functions.push(try lower_function(sources, index, facts.bodies[function], signature, checked, arrays))
            }
        }
        var products = with_capacity<Product?>(facts.products.len())
        for product_idx in 0usize..facts.products.len() {
            let product = read facts.products[product_idx]
            let span = source.syntax.nodes[product.declaration.index as usize].span
            if let present(plan) = coro_plans.get(product_idx) {
                var copied_fields = with_capacity<DataType>(plan.fields.len())
                for f in plan.fields.as_slice() { copied_fields.push(f) }
                products.push(present(Product(take copied_fields, span, false, none, false, none)))
                continue
            }
            if product.generic_template {
                products.push(none)
                continue
            }
            let has_bt = if product.layout.is_none() && product.fields.len() == 1usize {
                var cur_ft = product.fields[0usize].field_type
                var found_bt = false
                var depth = 0usize
                while depth < 8usize {
                    match cur_ft {
                        FieldType.ByteTail => { found_bt = true; break },
                        FieldType.Product(inner) => {
                            let ip = read checked[inner.module_index].products[inner.index]
                            if ip.fields.len() == 1usize { cur_ft = ip.fields[0usize].field_type; depth += 1usize }
                            else { break }
                        },
                        _ => { break }
                    }
                }
                found_bt
            } else { false }
            if has_bt {
                products.push(present(Product(List<DataType>(), span, true, none, true, none)))
                continue
            }
            if product.layout.is_none() {
                if product.fields.len() != 1usize { throw LoweringError.Inconsistent(span) }
                let FieldType.ByteTail = product.fields[0usize].field_type else { throw LoweringError.Inconsistent(span) }
                products.push(present(Product(List<DataType>(), span, true, none, true, none)))
                continue
            }
            if product.fields.len() == 1usize, let FieldType.MutableRegionBytes = product.fields[0usize].field_type {
                products.push(present(Product(alloc.vec.from_array([DataType.MutableBytes(SliceBacking.Anonymous)]),
                    span, false, present(0usize), false, none)))
                continue
            }
            if !product.value_eligible && !product.read_eligible && product.region_field.is_none() {
                var extra_fields = with_capacity<DataType>(product.fields.len())
                var all_ok = true
                for field in product.fields.as_slice() {
                    match capture field_data_type(field.field_type, span) {
                        success(dt) => extra_fields.push(dt),
                        failure(_) => { all_ok = false; break }
                    }
                }
                if all_ok {
                    let destructor = if let present(id) = product.destructor { present(FunctionId(id.module_index, id.index)) } else { none }
                    products.push(present(Product(take extra_fields, span, false, product.region_field, product.copyable, destructor)))
                } else {
                    products.push(none)
                }
                continue
            }
            var fields = with_capacity<DataType>(product.fields.len())
            for field in product.fields.as_slice() {
                fields.push(try field_data_type(field.field_type, span))
            }
            let destructor = if let present(id) = product.destructor { present(FunctionId(id.module_index, id.index)) } else { none }
            products.push(present(Product(take fields, span, false, product.region_field, product.copyable, destructor)))
        }
        var enumerations = with_capacity<Enumeration?>(facts.enumerations.len())
        for item in facts.enumerations.as_slice() {
            if item.variants.is_empty() {
                enumerations.push(none)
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
                            if item.copyable && owns_value(checked, field) { all_valid = false; break }
                            let ok = match field {
                                DataType.Scalar(Scalar.Never) => false,
                                DataType.Scalar(_) | DataType.StaticBytes | DataType.StaticText | DataType.BorrowedBytes | DataType.BorrowedText | DataType.NamedText(_) | DataType.BorrowedProducts(_) | DataType.TrackedSlice(_, _) | DataType.ByteSlicePointer(_) | DataType.Pointer(_) | DataType.Optional(_) | DataType.Outcome(_) => true,
                                DataType.ReadByteProduct(t) => checked[t.module_index].products[t.index].layout.is_none() || !checked[t.module_index].products[t.index].generic_template,
                                DataType.ReadProductPlace(t) | DataType.Product(t) => !checked[t.module_index].products[t.index].generic_template && checked[t.module_index].products[t.index].layout.is_present(),
                                DataType.Enumeration(t) => !checked[t.module_index].enumerations[t.index].variants.is_empty(),
                                _ => false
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
    var callables = List<mettle_types.CallableSignature>()
    var static_arrays = List<StaticArray>()
    var statics = List<StaticStorage>()
    if !checked.is_empty() {
        for array in checked[0usize].constant_arrays.as_slice() {
            static_arrays.push(StaticArray(array.element, array.values.as_slice().to_vec(), array.span, array.static_storage))
        }
        for (initializer, span) in checked[0usize].statics.as_slice() {
            statics.push(StaticStorage(initializer, span))
        }
        for signature in checked[0usize].callables.as_slice() {
            var parameters = with_capacity<DataType>(signature.parameters.len())
            for parameter in signature.parameters.as_slice() { parameters.push(parameter) }
            callables.push(mettle_types.CallableSignature(take parameters, signature.result, signature.error, signature.outcome, signature.unsafe_call))
        }
    }
    match take capture verify(Program(take modules, entry, take callables, take static_arrays, take statics)) {
        success(verified) => verified,
        failure(error) => throw LoweringError.Invalid(error)
    }
}

fn mounted_test_source(read bytes: [u8], index: usize): SourceModule {
    let syntax = mettle_syntax.parse(bytes, index as u32)
    let success(items) = capture frontend.active_items(bytes, syntax, List<alloc.string.String>()) else {
        core.panic.panic("could not select fixture declarations")
    }
    SourceModule(present(SourceFile(bytes.to_vec(), take syntax, List<(u32, usize)>())),
        index, alloc.hash_map.Map<List<u8>, ModuleLink>(), index, none, take items)
}

fn lower_mounted_test(read app: [u8], read library: [u8]): VerifiedProgram throws LoweringError {
    var sources = List<SourceModule>()
    sources.push(mounted_test_source(app, 0usize))
    sources.push(mounted_test_source(library, 1usize))
    var mounts = List<alloc.hash_map.Map<List<u8>, usize>>()
    var dependencies = alloc.hash_map.Map<List<u8>, usize>()
    let _ = dependencies.insert(b"dependency".to_vec(), 1usize)
    mounts.push(take dependencies)
    mounts.push(alloc.hash_map.Map<List<u8>, usize>())
    let checked = match take capture frontend.check_modules(sources, mounts, true) {
        success(checked) => checked,
        failure(error) => { core.panic.panic_fmt(f"{error.message} at byte {error.span.begin}") }
    }
    try lower(sources, checked)
}

@test
fn lower_dependent_copy_pointer_product(): Unit throws LoweringError {
    let app = b"copy type Handle<T: unsized> { pointer: ptr<mut T> }\nfn wrap<T: unsized>(p: ptr<mut T>): Handle<T> { Handle(p) }\nfn forward<T: unsized>(p: Handle<T>): Handle<T> { p }\nfn thin(p: Handle<u8>): Handle<u8> { forward<u8>(p) }\nfn wide(mut bytes: [u8]): i32 { let wrapped: Handle<[u8]> = wrap<[u8]>((mut bytes) as ptr<mut [u8]>); let returned = forward<[u8]>(wrapped); let view = unsafe { read *returned.pointer }; if view.len() == 2usize && view[1usize] == 22u8 { 0 } else { 1 } }\nfn main(): i32 { var bytes = [20u8, 22u8]; wide(mut bytes) }"
    let verified = try lower_mounted_test(app, b"")
    let unit = read verified.program().modules[0usize]
    let DataType.Product(thin) = unit.functions[0usize].result else { core.panic.panic("expected nominal thin wrapper") }
    let wide_pointer = DataType.ByteSlicePointer(mettle_types.PointerAccess.Mut)
    var wide: ProductId? = none
    for function in unit.functions.as_slice() {
        if let DataType.Product(id) = function.result, function.parameters.len() == 1usize,
            function.parameters[0usize].is(DataType.Product(id)),
            let present(product) = unit.products[id.index].as_view(), product.fields[0usize].is(wide_pointer) {
            wide = present(id)
        }
    }
    assert(!wide.or_panic().is(thin), "thin and wide wrapper specializations must remain nominally distinct")
}

@test
fn lower_dependent_byte_slice_pointer(): Unit throws LoweringError {
    let app = b"fn forward<T: unsized>(p: ptr<mut T>): ptr<mut T> { p }\nfn thin(p: ptr<mut u8>): ptr<mut u8> { forward<u8>(p) }\nfn inspect(mut bytes: [u8]): i32 { let p = forward<[u8]>((mut bytes) as ptr<mut [u8]>); let length = unsafe { (read *p).len() }; let view = unsafe { read *p }; if length == 2usize && view[1usize] == 22u8 { 0 } else { 1 } }\nfn main(): i32 { var bytes = [20u8, 22u8]; inspect(mut bytes) }"
    let verified = try lower_mounted_test(app, b"")
    let mut_bytes = DataType.ByteSlicePointer(mettle_types.PointerAccess.Mut)
    let mut_byte = DataType.Pointer(mettle_types.ThinPointer(mettle_types.PointerAccess.Mut, Pointee.Scalar(Scalar.U8)))
    var thin = 0usize
    var wide = false
    let functions = read verified.program().modules[0usize].functions
    for function in functions.as_slice() {
        if function.parameters.len() == 1usize {
            if function.result.is(mut_byte) && function.parameters[0usize].is(mut_byte) { thin += 1usize }
            if function.result.is(mut_bytes) && function.parameters[0usize].is(mut_bytes) { wide = true }
        }
    }
    assert(thin == 2usize && wide, "missing a verified raw-pointer specialization")
    let inspect = read functions[1usize]
    var forwarded = false
    for block in inspect.blocks.as_slice() {
        for instruction in block.instructions.as_slice() {
            match read instruction.operation {
                Operation.RawToByteSlice(value) => {
                    if value >= block.parameters.len() {
                        match read block.instructions[value - block.parameters.len()].operation {
                            Operation.Call(target, _) => {
                                if target.module_index == 0usize && functions[target.index].result.is(mut_bytes) { forwarded = true }
                            },
                            _ => {}
                        }
                    }
                },
                _ => {}
            }
        }
    }
    assert(forwarded, "the returned raw slice must feed the dereference")
}

@test
fn lower_concrete_specialized_destructor(): Unit throws LoweringError {
    let verified = try lower_mounted_test(
        b"import dependency.Guard32\nfn dispose(take guard: Guard32): Unit { let _ = take guard }\nfn main(): i32 { 42 }",
        b"pub type Guard<T> { value: T; drop { self.value = 42 } }\npub alias Guard32 = Guard<i32>")
    let program = verified.program()
    let user = read program.modules[0usize].functions[0usize]
    let DataType.Product(product) = user.parameters[0usize] else { core.panic.panic("expected an owned specialized parameter") }
    let specialized = mettle_ir.product(program, product).or_panic()
    let destructor_id = specialized.destructor
    let destructor = destructor_id.or_panic()
    assert(destructor.module_index == product.module_index && !specialized.copyable,
        "specialization must retain its owned destructor from the declaring module")
    for block in user.blocks.as_slice() {
        for instruction in block.instructions.as_slice() {
            if let Operation.DropOwned(_) = instruction.operation { return }
        }
    }
    core.panic.panic("owned specialized argument was not dropped")
}

@test
fn reject_symbolic_specialized_destructor(): Unit {
    let prefix = b"copy type T {}\ntype Guard<T> { value: T; drop { let _ = core.mem.size_of<T>() } }\n"
    let mounts = alloc.vec.from_array([Map<List<u8>, usize>()])
    let cases = [
        (b"type LayoutOnly { guard: Guard<i32> }".to_vec(), true),
        (b"fn consume(take guard: Guard<i32>): Unit { let _ = take guard }".to_vec(), false)
    ]
    for (suffix, layout_only) in cases {
        var source = prefix.to_vec()
        source.extend_from_slice(suffix.as_slice())
        let sources = alloc.vec.from_array([mounted_test_source(source.as_slice(), 0usize)])
        let result = take capture frontend.check_modules(sources, mounts, false)
        if layout_only {
            if let failure(error) = take result { core.panic.panic(error.message) }
        } else {
            let failure(error) = take result else {
                core.panic.panic("resolved the destructor's type parameter as a module type")
            }
            let frontend.CheckPhase.Feature = error.phase else { core.panic.panic(error.message) }
        }
    }
}

@test
fn specialized_destructor_cannot_escape_place_authority(): Unit {
    let cases = [
        ("type Guard<T> { value: T; drop { self.value = 42 } }\nfn bad(read guard: Guard<i32>): Unit { guard.value = 0 }",
            "cannot write through a read parameter"),
        ("type Guard<T> { value: T; drop { let _ = take self } }\nfn consume(take guard: Guard<i32>): Unit { let _ = take guard }",
            "cannot move from a borrowed place")
    ]
    let mounts = alloc.vec.from_array([Map<List<u8>, usize>()])
    for (source, message) in cases {
        let sources = alloc.vec.from_array([mounted_test_source(source.as_bytes(), 0usize)])
        let failure(error) = take capture frontend.check_modules(sources, mounts, false) else {
            core.panic.panic("accepted an operation outside the specialized owner's place authority")
        }
        let frontend.CheckPhase.Ownership = error.phase else { core.panic.panic(error.message) }
        assert(error.message == message, "unexpected ownership diagnostic")
    }
}

@test
fn forward_nominal_raw_pointer(): Unit throws LoweringError {
    let verified = try lower_mounted_test(
        b"import dependency.Bucket\nfn pass(p: ptr<mut Bucket<u8>>): ptr<mut Bucket<u8>> { p }\nfn bytes(p: ptr<mut Bucket<u8>>): ptr<mut u8> { let q = pass(p); q.cast<u8>() }\nfn main(): i32 { 42 }",
        b"pub copy type Bucket<T> { value: T }")
    let program = verified.program()
    let output = program.modules[0usize].functions[0usize].result
    let DataType.Pointer(pointer) = output else { core.panic.panic("expected a raw pointer return") }
    let Pointee.Product(id) = pointer.pointee else { core.panic.panic("nominal pointee was erased") }
    assert(id.module_index == 1usize, "pointer must retain its defining module")
}

@test
fn lower_nominal_pointer_fields(): Unit throws LoweringError {
    let verified = try lower_mounted_test(
        b"import dependency.Node\nimport dependency.Guard32\nfn round_trip(p: ptr<mut Node>): ptr<mut Node> { let link = Node(p); link.next }\nfn dispose(take guard: Guard32): Unit { let _ = take guard }\nfn main(): i32 { 42 }",
        b"pub copy type Node { pub next: ptr<mut Node> }\npub copy type Target<T> { value: T }\npub type Guard<A> { pointer: ptr<mut A>; drop { let _ = self.pointer } }\npub alias Guard32 = Guard<Target<i32>>")
    let program = verified.program()
    let function = read program.modules[0usize].functions[0usize]
    let DataType.Pointer(pointer) = function.result else { core.panic.panic("expected a pointer result") }
    let Pointee.Product(node) = pointer.pointee else { core.panic.panic("expected a nominal pointee") }
    let layout = mettle_ir.product(program, node).or_panic()
    let exact = DataType.Pointer(mettle_types.ThinPointer(mettle_types.PointerAccess.Mut, Pointee.Product(node)))
    assert(node.module_index == 1usize && layout.fields[0usize].is(exact) &&
        function.parameters[0usize].is(exact) && function.result.is(exact),
        "recursive pointer must retain exact access and pointee in storage and transport")
    let DataType.Product(guard) = program.modules[0usize].functions[1usize].parameters[0usize] else {
        core.panic.panic("expected a specialized owner")
    }
    assert(mettle_ir.product(program, guard).or_panic().destructor.is_present(),
        "pointer storage must not discard the specialized owner's destructor")
}

@test
fn nominal_pointer_field_rejects_mismatches(): Unit {
    let prefix = "copy type Target<T> { value: T }\nalias Unsigned = Target<u32>\ncopy type Slot { pointer: ptr<mut Unsigned> }\n"
    let cases = [
        ("fn wrong(p: ptr<mut Target<i32>>): Slot { Slot(p) }", "value does not match the expected raw pointer type"),
        ("fn wrong(p: ptr<read Target<u32>>): Slot { Slot(p) }", "value does not match the expected raw pointer type"),
        ("fn wrong(slot: Slot): ptr<read Target<u32>> { slot.pointer }", "function body does not match its declared result type")
    ]
    let mounts = alloc.vec.from_array([Map<List<u8>, usize>()])
    for (suffix, message) in cases {
        var source = prefix.as_bytes().to_vec()
        source.extend_from_slice(suffix.as_bytes())
        let sources = alloc.vec.from_array([mounted_test_source(source.as_slice(), 0usize)])
        let failure(error) = take capture frontend.check_modules(sources, mounts, false) else {
            core.panic.panic("accepted a pointer field with mismatched pointee or access")
        }
        let frontend.CheckPhase.Type = error.phase else { core.panic.panic(error.message) }
        if error.message != message { core.panic.panic(error.message) }
    }
}

@test
fn unsupported_pointer_pointee_keeps_products_layout_only(): Unit throws LoweringError {
    let verified = try lower_mounted_test(
        b"@layout(C)\ncopy type Foreign { value: u32 }\ncopy type Link { payload: ptr<mut Foreign>; next: ptr<mut Node> }\ncopy type Node { link: Link }\ncopy type Root { next: ptr<mut Node> }\nfn main(): i32 { core.mem.size_of<Root>() as i32 }",
        b"")
    let program = verified.program()
    assert(mettle_ir.product(program, mettle_types.ProductId(0usize, 3usize)).is_none(),
        "a transitively unsupported pointee must not materialize its containers")
}

@test
fn lower_throwing_copy_tuple(): Unit throws LoweringError {
    let verified = try lower_mounted_test(
        b"import dependency.{Layout, Pair, extent}\nfn readback(fail: bool): i32 throws i32 { let pair: Pair = try extent<u8>(fail); (pair.0.size + pair.1) as i32 }\nfn main(): i32 { 0 }",
        b"pub copy type Layout { pub size: usize }\npub alias Pair = (Layout, usize)\npub fn extent<T>(fail: bool): (Layout, usize) throws i32 { if fail { throw 7i32 } else { (Layout(16usize), 26usize) } }")
    let program = verified.program()
    let DataType.Product(product) = program.modules[1usize].functions[0usize].result else {
        core.panic.panic("expected a structural tuple result")
    }
    let tuple = mettle_ir.product(program, product).or_panic()
    let DataType.Product(layout) = tuple.fields[0usize] else { core.panic.panic("lost the nominal tuple element") }
    assert(layout.module_index == 1usize && tuple.copyable && tuple.fields[1usize].is(DataType.Scalar(Scalar.Usize)),
        "throwing specialization must preserve ordered element identities")
    let mounts = alloc.vec.from_array([Map<List<u8>, usize>()])
    let source = b"copy type Layout { size: usize }\ncopy type Other { size: usize }\nfn wrong<T>(): (Layout, usize) throws i32 { (Other(16usize), 26usize) }"
    let sources = alloc.vec.from_array([mounted_test_source(source, 0usize)])
    let failure(error) = take capture frontend.check_modules(sources, mounts, false) else {
        core.panic.panic("accepted a different nominal tuple element")
    }
    let frontend.CheckPhase.Type = error.phase else { core.panic.panic(error.message) }
    assert(error.message == "expression does not match the generic signature", "unexpected tuple element diagnostic")
}

@test
fn lower_copy_tuple_patterns(): Unit throws LoweringError {
    let app = """
        import dependency.extent
        fn relay<T>(flag: bool): usize throws i32 {
            let result = capture extent<T>(flag)
            match take result {
                success((_, offset)) => offset,
                failure(error) => throw error
            }
        }
        fn readback(flag: bool): usize throws i32 {
            let (layout, offset) = try extent<bool>(flag)
            layout.size + offset
        }
        fn observed(flag: bool): usize {
            let result = capture relay<bool>(flag)
            match take result { success(value) => value, failure(error) => error as usize }
        }
        fn main(): i32 {
            let result = capture readback(true)
            let total = match take result { success(value) => value, failure(_) => 0usize }
            if total == 42usize && observed(true) == 26usize && observed(false) == 7usize { 0 } else { 1 }
        }
        """
    let library = """
        pub copy type Layout { pub size: usize }
        pub fn extent<T>(flag: bool): (Layout, usize) throws i32 {
            if flag { (Layout(16usize), 26usize) } else { throw 7i32 }
        }
        """
    let verified = try lower_mounted_test(app.as_bytes(), library.as_bytes())
    let program = verified.program()
    var pattern = false
    for function in program.modules[0usize].functions.as_slice() {
        for block in function.blocks.as_slice() {
            match read block.terminator {
                Terminator.SwitchOutcome(outcome, _, succeeded, _) => {
                    if let EffectPayload.Product(tuple) = outcome.ok {
                        for instruction in function.blocks[succeeded.block].instructions.as_slice() {
                            if let Operation.Project(product, field, _) = instruction.operation, tuple.is(product) {
                                assert(field == 1usize, "tuple pattern projected the wildcard element")
                                pattern = true
                            }
                        }
                    }
                },
                _ => {}
            }
        }
    }
    assert(pattern, "outcome success did not project the tuple binding")
    let prefix = "copy type Layout { size: usize }\nfn extent(): (Layout, usize) { (Layout(16usize), 26usize) }\n"
    let cases = [
        ("fn inspect(): usize { let (layout, missing, _) = extent(); missing }", "pattern length does not match"),
        ("fn inspect(): usize { let (duplicate, duplicate) = extent(); 0usize }", "duplicate tuple pattern binding")
    ]
    let mounts = alloc.vec.from_array([Map<List<u8>, usize>()])
    for (suffix, message) in cases {
        var source = prefix.as_bytes().to_vec()
        source.extend_from_slice(suffix.as_bytes())
        let sources = alloc.vec.from_array([mounted_test_source(source.as_slice(), 0usize)])
        let failure(error) = take capture frontend.check_modules(sources, mounts, false) else {
            core.panic.panic("accepted an invalid tuple pattern")
        }
        if error.message != message { core.panic.panic(error.message) }
    }
}

@test
fn lower_dependent_owned_result(): Unit throws LoweringError {
    let verified = try lower_mounted_test(
        b"import dependency.{Allocator, Guard, Layout, make}\ncopy type Global {}\nextend Global implements Allocator { fn marker(): i32 { 0 } }\nfn consume(p: ptr<mut u8>, layout: Layout, allocator: ptr<mut Global>): Unit { let guard = unsafe { make(p, layout, { let saved = allocator; saved }) }; let _ = take guard }\nfn dispose(take guard: Guard<Global>): Unit { let _ = take guard }\nfn main(): i32 { 42 }",
        b"pub interface Allocator { fn marker(): i32; }\npub copy type Layout { size: usize }\npub type Guard<A: Allocator> { p: ptr<mut u8>; layout: Layout; a: ptr<mut A>; drop { let _ = self.a } }\npub unsafe const fn make<A: Allocator>(p: ptr<mut u8>, layout: Layout, a: ptr<mut A>): Guard<A> { Guard(p, layout, a) }")
    let program = verified.program()
    let consumer = read program.modules[0usize].functions[0usize]
    let expected = program.modules[0usize].functions[1usize].parameters[0usize]
    let DataType.Product(product) = expected else { core.panic.panic("expected a concrete owner result") }
    let owner = mettle_ir.product(program, product).or_panic()
    assert(!owner.copyable && owner.destructor.is_present(), "dependent result must retain its destructor")
    var constructed = false
    for function in program.modules[1usize].functions.as_slice() {
        if !function.result.is(expected) { continue }
        for block in function.blocks.as_slice() {
            for instruction in block.instructions.as_slice() {
                if let Operation.Construct(id, _) = instruction.operation, id.is(product) { constructed = true }
            }
        }
    }
    assert(constructed, "specialization must construct the exact concrete result")
    for block in consumer.blocks.as_slice() {
        for instruction in block.instructions.as_slice() {
            if let Operation.DropOwned(_) = instruction.operation { return }
        }
    }
    core.panic.panic("the returned owner was not dropped by the caller")
}

@test
fn lower_effectful_dependent_owned_result(): Unit throws LoweringError {
    let app = """
        copy type Global {}
        type Guard<A> { pointer: ptr<mut A>; drop {} }

        fn make<A>(fail: bool, pointer: ptr<mut A>): Guard<A> throws i32 {
            if fail { throw 7 } else { Guard(pointer) }
        }

        fn relay(fail: bool, pointer: ptr<mut Global>): Unit throws i32 {
            let guard = try make<Global>(fail, pointer)
            ()
        }

        fn register(take guard: Guard<Global>): Unit { let _ = take guard }
        fn main(): i32 { 0 }
        """
    let verified = try lower_mounted_test(app.as_bytes(), b"")
    let program = verified.program()
    let relay = read program.modules[0usize].functions[0usize]
    let expected = program.modules[0usize].functions[1usize].parameters[0usize]
    let (target, root) = match read relay.blocks[0usize].terminator {
        Terminator.Invoke(mettle_ir.InvokeTarget.DirectOwned(target, present(root), none), _, _, _, _) => (target, root),
        _ => core.panic.panic("the owned success edge was not rooted")
    }
    let instance = read program.modules[target.module_index].functions[target.index]
    let present(error) = instance.error else { core.panic.panic("expected a typed failure") }
    assert(instance.result.is(expected) && error.is_scalar(Scalar.I32),
        "specialization must retain the exact owned result and typed failure")
    assert(relay.owned[root].value_type.is(expected), "the success edge rooted the wrong application")
    for block in relay.blocks.as_slice() {
        for instruction in block.instructions.as_slice() {
            if let Operation.DropOwned(dropped) = instruction.operation, dropped == root { return }
        }
    }
    core.panic.panic("the returned owner was not dropped by the caller")
}

@test
fn dependent_owned_result_checks_constructor_access(): Unit {
    let source = b"type Guard<A> { pointer: ptr<mut A>; drop {} }\nunsafe const fn wrong<A>(p: ptr<read A>): Guard<A> { Guard(p) }"
    let mounts = alloc.vec.from_array([Map<List<u8>, usize>()])
    let sources = alloc.vec.from_array([mounted_test_source(source, 0usize)])
    let failure(error) = take capture frontend.check_modules(sources, mounts, false) else {
        core.panic.panic("accepted a readonly pointer for a mutable dependent field")
    }
    let frontend.CheckPhase.Type = error.phase else { core.panic.panic(error.message) }
    assert(error.message == "expression does not match the generic signature", "unexpected constructor mismatch diagnostic")
}

@test
fn dependent_owned_result_requires_existing_application(): Unit {
    let source = b"copy type Global {}\ntype Guard<A> { pointer: ptr<mut A>; drop {} }\nunsafe const fn make<A>(p: ptr<mut A>): Guard<A> { Guard(p) }\nfn consume(p: ptr<mut Global>): Unit { let guard = unsafe { make(p) }; let _ = take guard }"
    let mounts = alloc.vec.from_array([Map<List<u8>, usize>()])
    let sources = alloc.vec.from_array([mounted_test_source(source, 0usize)])
    let failure(error) = take capture frontend.check_modules(sources, mounts, false) else {
        core.panic.panic("admitted a dependent owner without a concrete layout or destructor")
    }
    let frontend.CheckPhase.Feature = error.phase else { core.panic.panic(error.message) }
    assert(error.message == "dependent owned result requires an existing concrete product application",
        "unexpected diagnostic for a missing dependent application")
}

@test
fn dependent_owned_result_pointer_inference_checks_access_identity_and_bound(): Unit {
    let prefix = "interface Allocator { fn marker(): i32; }\ncopy type Global {}\ncopy type Other {}\ncopy type Unbound {}\nextend Global implements Allocator { fn marker(): i32 { 0 } }\nextend Other implements Allocator { fn marker(): i32 { 0 } }\ntype Guard<A: Allocator> { pointer: ptr<mut A>; drop {} }\nunsafe const fn make<A: Allocator>(p: ptr<mut A>, again: ptr<mut A>): Guard<A> { Guard(p) }\nfn dispose(take guard: Guard<Global>): Unit { let _ = take guard }\n"
    let cases = [
        ("fn consume(p: ptr<read Global>, q: ptr<mut Global>): Unit { let _ = unsafe { make(p, q) } }",
            "argument does not match the parameter type"),
        ("fn consume(p: ptr<mut Global>, q: ptr<mut Other>): Unit { let _ = unsafe { make(p, q) } }",
            "conflicting inferred generic arguments"),
        ("fn consume(p: ptr<mut Unbound>): Unit { let _ = unsafe { make(p, p) } }",
            "type does not implement this interface")
    ]
    let mounts = alloc.vec.from_array([Map<List<u8>, usize>()])
    for (suffix, message) in cases {
        var source = prefix.as_bytes().to_vec()
        source.extend_from_slice(suffix.as_bytes())
        let sources = alloc.vec.from_array([mounted_test_source(source.as_slice(), 0usize)])
        let failure(error) = take capture frontend.check_modules(sources, mounts, false) else {
            core.panic.panic("accepted an invalid dependent owner inference")
        }
        let frontend.CheckPhase.Type = error.phase else { core.panic.panic(error.message) }
        if error.message != message { core.panic.panic(error.message) }
    }
}

@test
fn lower_dependent_owned_parameter(): Unit throws LoweringError {
    let verified = try lower_mounted_test(
        b"import dependency.{Allocator, Guard, consume}\ncopy type Global {}\nextend Global implements Allocator { fn marker(): i32 { 0 } }\nfn run(take guard: Guard<Global>): Unit { consume<Global>(take guard) }\nfn main(): i32 { 0 }",
        """
        pub interface Allocator { fn marker(): i32; }
        pub type Guard<A: Allocator> { pointer: ptr<mut A>; drop {} }
        pub fn consume<A: Allocator>(take guard: Guard<A>): Unit { () }
        type Wrapper<A: Allocator> { guard: Guard<A> }
        fn consume_wrapper<A: Allocator>(take wrapper: Wrapper<A>): Unit { () }
        """.as_bytes())
    let program = verified.program()
    let caller = read program.modules[0usize].functions[0usize]
    let expected = caller.parameters[0usize]
    for block in caller.blocks.as_slice() {
        for instruction in block.instructions.as_slice() {
            match read instruction.operation {
                Operation.Call(target, _) => {
                    if target.module_index != 1usize { continue }
                    let callee = read program.modules[target.module_index].functions[target.index]
                    assert(callee.parameters[0usize].is(expected), "callee must take the same concrete owner")
                    for block in callee.blocks.as_slice() {
                        for instruction in block.instructions.as_slice() {
                            if let Operation.DropOwned(root) = instruction.operation {
                                assert(callee.owned[root].value_type.is(expected), "callee dropped the wrong concrete owner")
                                return
                            }
                        }
                    }
                },
                _ => {}
            }
        }
    }
    core.panic.panic("the specialized callee did not take and drop the owner")
}

@test
fn dependent_owned_parameter_rejects_wrong_application(): Unit {
    let source = b"copy type Global {}\ncopy type Other {}\ntype Guard<A> { pointer: ptr<mut A>; drop {} }\nfn consume<A>(take guard: Guard<A>): Unit { () }\nfn register(take guard: Guard<Global>): Unit { let _ = take guard }\nfn run(take guard: Guard<Other>): Unit { consume<Global>(take guard) }"
    let mounts = alloc.vec.from_array([Map<List<u8>, usize>()])
    let sources = alloc.vec.from_array([mounted_test_source(source, 0usize)])
    let failure(error) = take capture frontend.check_modules(sources, mounts, false) else {
        core.panic.panic("admitted a different concrete application at a consuming parameter")
    }
    let frontend.CheckPhase.Type = error.phase else { core.panic.panic(error.message) }
    if error.message != "argument does not match the parameter type" { core.panic.panic(error.message) }
}

@test
fn lower_destructor_raw_witness_call(): Unit throws LoweringError {
    let verified = try lower_mounted_test(
        b"import dependency.{Global, Guard, Layout, make}\nfn dispose(p: ptr<mut u8>, layout: Layout, allocator: ptr<mut Global>): Unit { let guard = unsafe { make<Global>(p, layout, allocator) }; let _ = take guard }\nfn register(take guard: Guard<Global>): Unit { let _ = take guard }\nfn main(): i32 { 42 }",
        b"pub copy type Layout { size: usize }\npub unsafe interface Allocator { mut unsafe fn deallocate(p: ptr<mut u8>, layout: Layout): Unit; }\npub copy type Global { count: usize }\nunsafe extend Global implements Allocator { mut unsafe fn deallocate(p: ptr<mut u8>, layout: Layout): Unit { self.count = layout.size } }\npub type Guard<A: Allocator> { p: ptr<mut u8>; layout: Layout; a: ptr<mut A>; drop { if self.layout.size != 0usize { unsafe { (*self.a).deallocate(self.p, self.layout) } } } }\npub unsafe const fn make<A: Allocator>(p: ptr<mut u8>, layout: Layout, a: ptr<mut A>): Guard<A> { Guard(p, layout, a) }")
    let program = verified.program()
    let DataType.Product(guard) = program.modules[0usize].functions[1usize].parameters[0usize] else {
        core.panic.panic("expected a specialized owner")
    }
    let product = mettle_ir.product(program, guard).or_panic()
    let present(destructor_id) = product.destructor else { core.panic.panic("expected a registered destructor") }
    let destructor = read program.modules[destructor_id.module_index].functions[destructor_id.index]
    for block in destructor.blocks.as_slice() {
        for instruction in block.instructions.as_slice() {
            match read instruction.operation {
                Operation.RawWitnessCall(target, field, arguments) => {
                    let witness = read program.modules[target.module_index].functions[target.index]
                    let DataType.ProductPlace(allocator) = witness.parameters[0usize] else {
                        core.panic.panic("expected a mutable witness receiver")
                    }
                    assert(field == 2usize && arguments.len() == 3usize && witness.unsafe_call &&
                        product.fields[field].is(DataType.Pointer(mettle_types.ThinPointer(mettle_types.PointerAccess.Mut, Pointee.Product(allocator)))),
                        "destructor did not select the exact unsafe allocator witness")
                    match read block.instructions[arguments[0usize] - block.parameters.len()].operation {
                        Operation.LoadField(_, 2usize, _) => { return },
                        _ => core.panic.panic("raw witness receiver must be loaded from the owner field")
                    }
                },
                _ => {}
                }
        }
    }
    core.panic.panic("expected a checked raw witness call in the specialized destructor")
}

@test
fn raw_witness_receiver_requires_explicit_unsafe_and_mutability(): Unit {
    let prefix = "unsafe interface Allocator { mut unsafe fn release(): Unit; }\ncopy type Global {}\nunsafe extend Global implements Allocator { mut unsafe fn release(): Unit {} }\n"
    let cases = [
        ("type Guard<A: Allocator> { a: ptr<mut A>; drop { (*self.a).release() } }\nfn dispose(take guard: Guard<Global>): Unit { let _ = take guard }",
            frontend.CheckPhase.Unsafe, "operation requires an unsafe block or unsafe function"),
        ("type Guard<A: Allocator> { a: ptr<read A>; drop { unsafe { (*self.a).release() } } }\nfn dispose(take guard: Guard<Global>): Unit { let _ = take guard }",
            frontend.CheckPhase.Type, "raw witness receiver requires an exact mutable nominal pointer")
    ]
    let mounts = alloc.vec.from_array([Map<List<u8>, usize>()])
    for (suffix, phase, message) in cases {
        var source = prefix.as_bytes().to_vec()
        source.extend_from_slice(suffix.as_bytes())
        let sources = alloc.vec.from_array([mounted_test_source(source.as_slice(), 0usize)])
        let failure(error) = take capture frontend.check_modules(sources, mounts, false) else {
            core.panic.panic("accepted a raw witness call without checked mutable authority")
        }
        if error.phase as u32 != phase as u32 || error.message != message { core.panic.panic(error.message) }
    }
}

@test
fn readonly_enum_field_match_keeps_owned_payloads_borrowed(): Unit throws LoweringError {
    let verified = try lower_mounted_test(
        """
        type Payload { code: i32 }
        enum Operation { Idle; Number(i32); Keep(Payload); Spare(Payload) }
        type Instruction { operation: Operation }
        fn code(read payload: Payload): i32 { payload.code }
        fn inspect(read instruction: Instruction): i32 {
            match read instruction.operation {
                Operation.Keep(payload) => {
                    var total = 0
                    while total < 2 { total = total + 1; }
                    if total == 2 { code(read payload) } else { 0 }
                },
                Operation.Number(number) => number,
                Operation.Spare(_) | Operation.Idle => 0
            }
        }
        fn main(): i32 { 0 }
        """.as_bytes(), b"")
    let function = read verified.program().modules[0usize].functions[1usize]
    for block in function.blocks.as_slice() {
        if let Terminator.BranchReadVariant(_, 2usize, _, yes, _) = block.terminator {
            let DataType.ReadProductPlace(_) = function.blocks[yes.block].parameters[0usize] else {
                core.panic.panic("readonly match copied an owned payload")
            }
            return
        }
    }
    core.panic.panic("missing checked readonly variant branch")
}

@test
fn owned_direct_effects_and_consuming_outcome_lower_together(): Unit throws LoweringError {
    let app = """
        type Value { value: i32 }
        type Problem { code: i32 }

        fn leaf(fail: bool): Value throws Problem {
            if fail { throw Problem(99) }
            Value(42)
        }

        fn relay(take input: Outcome<Value, Problem>): Value throws Problem {
            match take input {
                success(value) => { return take value },
                failure(error) => { throw take error }
            }
        }

        fn via(fail: bool): Value throws Problem {
            let pending = capture leaf(fail)
            try relay(take pending)
        }

        fn main(): i32 {
            let pending = capture via(false)
            match take pending {
                success(value) => value.value,
                failure(error) => error.code
            }
        }
        """
    let checked = try lower_mounted_test(app.as_bytes(), "".as_bytes())
    let program = checked.program()
    let relay = read program.modules[0usize].functions[1usize]
    let via = read program.modules[0usize].functions[2usize]
    match read relay.blocks[0usize].terminator {
        Terminator.SwitchOwnedOutcome(_, _, present(_), present(_), _, _) => {},
        _ => core.panic.panic("consuming match did not root its owned arms")
    }
    match read via.blocks[0usize].terminator {
        Terminator.Invoke(mettle_ir.InvokeTarget.DirectOwned(_, present(_), present(_)), _, _, _, _) => {},
        _ => core.panic.panic("propagation did not root its owned result")
    }
}

@test
fn owned_optional_flows_through_effects_and_consuming_match(): Unit throws LoweringError {
    let app = """
        type Value { value: i32 }

        fn leaf(absent: bool): Value? throws i32 {
            if absent { return none }
            present(Value(42))
        }

        fn relay(absent: bool): Value? throws i32 { try leaf(absent) }

        fn main(): i32 {
            let result = capture relay(false)
            match take result {
                success(value) => match take value {
                    present(payload) => payload.value,
                    none => 17
                },
                failure(code) => code
            }
        }
        """
    let verified = try lower_mounted_test(app.as_bytes(), "".as_bytes())
    let program = verified.program()
    let relay = read program.modules[0usize].functions[1usize]
    let main = read program.modules[0usize].functions[2usize]
    match read relay.blocks[0usize].terminator {
        Terminator.Invoke(mettle_ir.InvokeTarget.DirectOwned(_, present(_), none), _, _, _, _) => {},
        _ => core.panic.panic("Optional success must be rooted; Copy error must not be rooted")
    }
    for block in main.blocks.as_slice() {
        match read block.terminator {
            Terminator.SwitchOwnedOptional(_, _, _, _, _) => { return },
            _ => {}
        }
    }
    core.panic.panic("consuming Optional match did not transfer from a root")
}

@test
fn cross_module_scalar_call(): Unit throws LoweringError {
    let verified = try lower_mounted_test(
        "fn main(): i32 { dependency.double(21) - 42 }".as_bytes(),
        "pub fn double(n: i32): i32 { n * 2 }".as_bytes())
    let program = verified.program()
    let main = read program.modules[0].functions[0].blocks[0]
    let returned = match read main.terminator {
        Terminator.Return(value) => value,
        _ => core.panic.panic("expected a direct return")
    }

    let (call, right) = match read main.instructions[returned].operation {
        Operation.Arithmetic(Arithmetic.Subtract, Scalar.I32, call, right) => (call, right),
        _ => core.panic.panic("expected subtraction at the return")
    }
    match read main.instructions[right].operation {
        Operation.Integer(Scalar.I32, 42) => (),
        _ => core.panic.panic("expected integer right operand 42")
    }
    let argument = match read main.instructions[call].operation {
        Operation.Call(target, operands) => {
            assert(target.module_index == 1 && target.index == 0, "call lost its module identity")
            assert(operands.len() == 1, "incorrect argument count")
            operands[0]
        },
        _ => core.panic.panic("expected a resolved call")
    }
    match read main.instructions[argument].operation {
        Operation.Integer(Scalar.I32, 21) => (),
        _ => core.panic.panic("expected integer argument 21")
    }
}

@test
fn required_scalar_constants_lower_as_values(): Unit throws LoweringError {
    let verified = try lower_mounted_test(
        """
        import dependency.{ SOURCE_BYTES as LIMIT }
        const ENTRY_RECORD_BYTES: usize = ENTRY_BODY_BYTES + 64
        const ENTRY_BODY_BYTES: usize = ENTRY_DIGEST_END + 8
        const ENTRY_DIGEST_END: usize = 65
        const ENTRY_VERSION: u8 = 1
        const FITS: bool = ENTRY_RECORD_BYTES < LIMIT && ENTRY_VERSION == 1
        const SKIPS: bool = (FITS ^ false) || (1 / 0 == 0)
        const LOW: i64 = -(9223372036854775808)
        const MASK: i64 = !(LOW >> 63u32)
        const WIDTH: usize = core.mem.size_of<u16>() + core.mem.align_of<u16>()
        const WIDE: u16 = !0u16
        fn main(): i32 { MASK as i32 }
        fn limit(): usize { dependency.SOURCE_BYTES }
        fn record_bytes(): usize { ENTRY_RECORD_BYTES }
        fn enabled(): bool { SKIPS }
        fn shadow(): u8 { let ENTRY_VERSION = 7; ENTRY_VERSION }
        fn width(): usize { WIDTH }
        fn wide(): u16 { WIDE }
        """.as_bytes(),
        "pub const SOURCE_BYTES: usize = 4294967295usize".as_bytes())
    let program = verified.program()
    let functions = read program.modules[0].functions
    for index in 0usize..7usize {
        let block = read functions[index].blocks[0]
        let value = match read block.terminator {
            Terminator.Return(value) => value,
            _ => panic("expected a direct return")
        }
        let instruction = if index == 0usize {
            match read block.instructions[value].operation {
                Operation.Cast(Scalar.I64, Scalar.I32, operand) => operand,
                _ => panic("expected a signed integer cast")
            }
        } else { value }
        let correct = match read block.instructions[instruction].operation {
            Operation.Integer(Scalar.I64, 0) => index == 0usize,
            Operation.Integer(Scalar.Usize, 4294967295) => index == 1usize,
            Operation.Integer(Scalar.Usize, 137) => index == 2usize,
            Operation.Boolean(true) => index == 3usize,
            Operation.Integer(Scalar.U8, 7) => index == 4usize,
            Operation.Integer(Scalar.Usize, 4) => index == 5usize,
            Operation.Integer(Scalar.U16, 65535) => index == 6usize,
            _ => false
        }
        assert(correct, "incorrect lowered constant or local shadow value")
    }
}

@test
fn owned_defaults_survive_invoke_and_drop_on_both_edges(): Unit throws LoweringError {
    let app = """
        copy type Record { value: i32 }
        fn dispose(mut record: Record): Unit { record.value = 0 }
        fn defaulted(read first: Record = Record(20), read second: Record = Record(first.value + 22)): i32 throws u8 {
            if second.value == first.value { throw 1u8 }
            second.value
        }
        fn plain(read record: Record = Record(42)): i32 { record.value }
        fn propagate(): i32 throws u8 { try defaulted() }
        fn main(): i32 {
            match (capture propagate()) {
                success(value) => value + plain(),
                failure(_) => 0
            }
        }
        """
    let sources = alloc.vec.from_array([mounted_test_source(app.as_bytes(), 0usize)])
    let mounts = alloc.vec.from_array([Map<List<u8>, usize>()])
    var checked = match take capture frontend.check_modules(sources, mounts, true) {
        success(checked) => checked,
        failure(error) => core.panic.panic(error.message)
    }
    checked[0usize].products[0usize].copyable = false
    checked[0usize].products[0usize].destructor = present(frontend.FunctionId(0usize, 0usize))
    let verified = try lower(sources, checked)
    let program = verified.program()
    assert(program.modules[0usize].functions[3usize].owned.len() == 2usize, "default helpers did not materialize both owned roots")
}
