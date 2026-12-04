import alloc.hash_map.{ Map, Set }
import alloc.vec.{ List, with_capacity }
import mettle_foundation.{ Diagnostics, Span }
import mettle_frontend.{ AsyncKind, Binding, BodyFacts, CheckedModule, Expression, IntegerMethod, ModuleLink, MutArgument, SourceFile, SourceModule, source_file }
import mettle_frontend as frontend
import mettle_ir.{ ArrayArgument, Assembly, Arithmetic, Bitwise, Block, Comparison, Edge, Function, FunctionId, Instruction,
    Enumeration, InvalidIr, Module, Operation, OwnedRoot, Product, Program, Shift, StaticArray, StaticId, StaticStorage,
    Terminator, VariantFields, VerifiedProgram, verify }
import mettle_syntax.{ Kind, NodeId, NodeKind, Parsed, SyntaxNode, byte_string, text_literal }
import mettle_types.{ AssemblyRegister, CopyPayload, DataType, EffectPayload, EnumId, FieldType, InlineHint, OutcomeType, Pointee, ProductId, Scalar, ScalarArray, SliceBacking, SliceElement, TypeIdentity }

pub copy enum LoweringError { Inconsistent(Span), Unsupported(Span), Invalid(InvalidIr), Uninitialized(Span) }

fn child(read parsed: Parsed, parent: SyntaxNode, index: usize): NodeId {
    parsed.children[parent.children.begin as usize + index]
}

copy type Value { slot: usize; value_type: DataType; root: usize? }

fn owns_value(read checked: List<CheckedModule>, ty: DataType): bool {
    match ty {
        DataType.Product(id) => !checked[id.module_index].products[id.index].copyable,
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
    PointerMethod(NodeId), IntegerMethod(IntegerMethod, Span), IntegerBigEndianBytes(Span),
    SelectIf(NodeId), SelectMatch(NodeId), EnterReadArm(usize, usize), TestPattern(NodeId), SelectShort(NodeId, bool), SelectChain(NodeId, u32),
    LoopBody(NodeId, NodeId?), LoopEnd(Span), Transfer(NodeId),
    WhileClause(NodeId, u32, u32), WhileGuard(NodeId, u32, u32),
    ForStart(NodeId, NodeId), ForStep(Span, bool), ContinueLoop(Span),
    Bind(NodeId), Assign(NodeId), Assembly(NodeId), Project(NodeId), SliceLength(Span, bool), SliceIndex(Span, bool),
    StaticArrayIndex(NodeId, usize), StaticArrayView(usize, Span), ArrayLiteral(NodeId), ArrayIndex(NodeId, bool), Return(Span), LeaveScope(usize, Span),
    SliceRange(bool, bool, bool, bool, Span),
    BytePointer(NodeId),
    Borrow(MutArgument, Span), BorrowTemporary(Span), Raise(Span), UnwrapOutcome(Span), Await(NodeId),
    ConstructOutcome(OutcomeType, bool, Span), BindPayload(usize, Span), BindOwnedPayload(usize?, usize, Span),
    BindTuplePattern(NodeId), BindOwnedTuplePattern(NodeId, usize),
    ConstructPresent(CopyPayload, Span), BlackBox(NodeId),
    Unit(Span), Boolean(bool, Span), Discard(Span), DropRoot(usize, Span), Enter(usize), Jump(usize), MoveLocal(usize)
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
        let tracks_initialization = tracked_parameter || expressions.local_is_taken(id) || value.root.is_present()
        try self.bind_raw(id, value, span, tracks_initialization)
    }

    mut fn bind_maybe_split(read expressions: BodyFacts, read checked: List<CheckedModule>, id: usize, value: Value, span: Span,
        tracked_parameter: bool = false): Unit throws LoweringError {
        if self.split_targets.contains(id) {
            let DataType.Product(product) = value.value_type else { throw LoweringError.Inconsistent(span) }
            let present(source_root) = value.root else { throw LoweringError.Inconsistent(span) }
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
            self.local_indices[binding.id] = none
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
        let root = self.owned.len()
        self.owned.push(OwnedRoot(ty, parameter))
        Value(0usize, ty, present(root))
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
        let present(place) = value.value_type.as_place() else { throw LoweringError.Inconsistent(span) }
        self.emit_value(Operation.LocalStorage(value.value_type, value.slot), place, span)
    }

    mut fn store(place: Value, value: Value, span: Span): Unit throws LoweringError {
        self.emit(Operation.StoreStorage(place.slot, value.slot), Scalar.Unit, span)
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

fn dispatch_pattern(mut builder: Builder, read parsed: Parsed, read expressions: BodyFacts,
    pattern: NodeId, matched: usize, missed: usize): Unit throws LoweringError {
    let item = parsed.nodes[pattern.index as usize]
    let count = pattern_count(item)
    for index in 0u32..count {
        let id = pattern_alternative(parsed, pattern, item, index)
        let at = parsed.nodes[id.index as usize].span
        let input = try builder.pop_value(at)
        builder.emit(try enum_test(expressions, id, input.slot, at), Scalar.Bool, at)
        let condition = try builder.pop_value(at)
        let yes = builder.edge(matched)
        builder.values.push(input)
        let last = index + 1u32 == count
        let next = if last { missed } else { builder.continuation(none, at) }
        let no = builder.edge(next)
        builder.close(Terminator.Branch(condition.slot, take yes, take no))
        if !last { builder.enter(next) }
    }
}

fn lower_pattern_test(mut builder: Builder, read parsed: Parsed, read expressions: BodyFacts,
    pattern: NodeId, span: Span): Unit throws LoweringError {
    let item = parsed.nodes[pattern.index as usize]
    let input = try builder.pop_value(span)
    let count = pattern_count(item)
    for index in 0u32..count {
        let id = pattern_alternative(parsed, pattern, item, index)
        if parsed.nodes[id.index as usize].kind.is(NodeKind.PatternWildcard) {
            builder.emit(Operation.Boolean(true), Scalar.Bool, span)
            return
        }
    }
    if count == 1u32 {
        builder.emit(try enum_test(expressions, pattern, input.slot, span), Scalar.Bool, span)
        return
    }
    let joined = builder.continuation(present(DataType.Scalar(Scalar.Bool)), span)
    let matched = builder.continuation(none, span)
    builder.values.push(input)
    let missed = builder.continuation(none, span)
    try dispatch_pattern(mut builder, parsed, expressions, pattern, matched, missed)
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
        FieldType.ThinPointer(access, pointee) => match pointee {
            Pointee.Scalar(Scalar.U8) | Pointee.Product(_) => DataType.Pointer(mettle_types.ThinPointer(access, pointee)),
            _ => { throw LoweringError.Inconsistent(span) }
        },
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

fn lower_tuple_pattern(mut builder: Builder, read parsed: Parsed, read expressions: BodyFacts, read checked: List<CheckedModule>,
    id: NodeId, input: Value): Unit throws LoweringError {
    let item = parsed.nodes[id.index as usize]
    let DataType.Product(product) = input.value_type else { throw LoweringError.Inconsistent(item.span) }
    let present(pattern) = expressions.expression(id) else { throw LoweringError.Inconsistent(item.span) }
    let present(Binding.TuplePattern) = pattern.binding else { throw LoweringError.Inconsistent(item.span) }
    let present(ty) = value_type(pattern) else { throw LoweringError.Inconsistent(item.span) }
    if !ty.is(input.value_type) { throw LoweringError.Inconsistent(item.span) }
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
            let present(field) = expressions.expression(element) else { throw LoweringError.Inconsistent(condition.span) }
            match field.binding {
                present(Binding.Local(slot)) => {
                    let stored = if expressions.local_is_addressed(slot) && value.root.is_none() {
                        try builder.address(value, condition.span)
                        try builder.pop_value(condition.span)
                    } else { value }
                    try builder.bind_maybe_split(expressions, checked, slot, stored, condition.span)
                },
                present(Binding.TuplePattern) => try lower_tuple_pattern(mut builder, parsed, expressions, checked, element, value),
                _ => { throw LoweringError.Inconsistent(condition.span) }
            }
        }
        return
    }
    for position in item.children.begin..item.children.end {
        let element = parsed.children[position as usize]
        let condition = parsed.nodes[element.index as usize]
        if condition.kind.is(NodeKind.PatternWildcard) { continue }
        let present(field) = expressions.expression(element) else { throw LoweringError.Inconsistent(condition.span) }
        let present(ty) = value_type(field) else { throw LoweringError.Inconsistent(condition.span) }
        builder.emit_value(Operation.Project(product, (position - item.children.begin) as usize, input.slot), ty, condition.span)
        let value = try builder.pop_value(condition.span)
        match field.binding {
            present(Binding.Local(slot)) => {
                let stored = if expressions.local_is_addressed(slot) {
                    try builder.address(value, condition.span)
                    try builder.pop_value(condition.span)
                } else { value }
                try builder.bind_maybe_split(expressions, checked, slot, stored, condition.span)
            },
            present(Binding.TuplePattern) => try lower_tuple_pattern(mut builder, parsed, expressions, checked, element, value),
            _ => { throw LoweringError.Inconsistent(condition.span) }
        }
    }
}

fn lower_tagged_match(mut builder: Builder, read parsed: Parsed, read expressions: BodyFacts, item: SyntaxNode,
    input: Value, joined: usize?, read checked: List<CheckedModule>): Unit throws LoweringError {
    let (positive, negative) = match input.value_type {
        DataType.Outcome(outcome) => (outcome.ok.value_type(), present(outcome.err.value_type())),
        DataType.Optional(payload) => (payload.value_type(), none),
        DataType.RawOptionalCell(payload) => (DataType.ReadProductPlace(payload), none),
        _ => throw LoweringError.Inconsistent(item.span)
    }
    var succeeded: Edge? = none
    var failed: Edge? = none
    var success_root: usize? = none
    var failure_root: usize? = none
    if let present(block) = joined { builder.work.push(Work.Enter(block)) }
    let mark = builder.locals.len()
    for position in (item.children.begin + 1u32)..item.children.end {
        let arm = parsed.nodes[parsed.children[position as usize].index as usize]
        let pattern_id = child(parsed, arm, 0usize)
        let present(pattern) = expressions.expression(pattern_id) else { throw LoweringError.Inconsistent(arm.span) }
        let present(Binding.TaggedPattern(alternate, binding_index)) = pattern.binding else { throw LoweringError.Inconsistent(arm.span) }
        let payload = if alternate { negative } else { present(positive) }
        let root = if let present(ty) = payload, owns_value(checked, ty) { builder.new_root(ty).root } else { none }
        let borrowed = !alternate && (if let DataType.RawOptionalCell(_) = input.value_type { true } else { false })
        let block = if borrowed { builder.continuation(none, arm.span, false, alloc.vec.from_array([positive])) }
            else { builder.continuation(if root.is_present() { none } else { payload }, arm.span) }
        if alternate { failed = present(builder.edge(block)); failure_root = root }
        else { succeeded = present(builder.edge(block)); success_root = root }
        if let present(join) = joined { builder.work.push(Work.Jump(join)) }
        builder.work.push(Work.LeaveScope(mark, arm.span))
        builder.work.push(Work.Evaluate(child(parsed, arm, 1usize)))
        if payload.is_present() {
            let subpattern = child(parsed, parsed.nodes[pattern_id.index as usize], 1usize)
            let tuple = if let present(fact) = expressions.expression(subpattern),
                let present(Binding.TuplePattern) = fact.binding { true } else { false }
            if tuple {
                if borrowed || binding_index.is_present() { throw LoweringError.Inconsistent(arm.span) }
                if let present(index) = root { builder.work.push(Work.BindOwnedTuplePattern(subpattern, index)) }
                else { builder.work.push(Work.BindTuplePattern(subpattern)) }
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

fn read_arm(mut builder: Builder, read parsed: Parsed, read expressions: BodyFacts, pattern: NodeId,
    first: u32, span: Span): (usize, usize) throws LoweringError {
    let end = parsed.nodes[pattern.index as usize].children.end
    var parameters = with_capacity<DataType>((end - first) as usize + builder.locals.len() + builder.values.len())
    for position in first..end {
        let id = parsed.children[position as usize]
        let present(field) = expressions.expression(id) else { throw LoweringError.Inconsistent(span) }
        let present(ty) = value_type(field) else { throw LoweringError.Inconsistent(span) }
        parameters.push(ty)
    }
    (builder.continuation(none, span, false, take parameters), (end - first) as usize)
}

fn lower_match(mut builder: Builder, read parsed: Parsed, read expressions: BodyFacts,
    read signature: frontend.Function, id: NodeId, read checked: List<CheckedModule>): Unit throws LoweringError {
    let item = parsed.nodes[id.index as usize]
    let span = item.span
    let present(fact) = expressions.expression(id) else { throw LoweringError.Inconsistent(span) }
    let scrutinee = child(parsed, item, 0usize)
    let present(subject) = expressions.expression(scrutinee) else { throw LoweringError.Inconsistent(span) }
    let readonly = if let present(Binding.ReadMatchPlace(place)) = subject.binding { present(place) } else { none }
    let input = if let present(Binding.ReadOptionalCell(storage, payload)) = subject.binding {
        present(try optional_cell_pointer(mut builder, storage, payload, span))
    } else if readonly.is_none() { present(try builder.pop_value(span)) } else { none }
    let joined = if let present(result) = value_type(fact) {
        present(builder.continuation(present(result), span, owns_value(checked, result)))
    } else { none }
    if let present(input) = input, let DataType.Outcome(_) | DataType.Optional(_) | DataType.RawOptionalCell(_) = input.value_type {
        return try lower_tagged_match(mut builder, parsed, expressions, item, input, joined, checked)
    }
    if let present(input) = input { builder.values.push(input) }
    var arms = with_capacity<(NodeId, NodeId, usize, usize, List<usize?>, usize?)>((item.children.end - item.children.begin - 1u32) as usize)
    let mark = builder.locals.len()
    for position in (item.children.begin + 1u32)..item.children.end {
        let arm = parsed.nodes[parsed.children[position as usize].index as usize]
        let pattern = child(parsed, arm, 0usize)
        if let present(place) = readonly {
            let alternatives = parsed.nodes[pattern.index as usize]
            let or_pattern = alternatives.kind.is(NodeKind.PatternOr)
            let matched = if or_pattern { present(builder.continuation(none, arm.span)) } else { none }
            let count = pattern_count(alternatives)
            for index in 0u32..count {
                let alternative = pattern_alternative(parsed, pattern, alternatives, index)
                if let present(fact) = expressions.expression(alternative),
                    let present(Binding.PayloadPattern(ordinal, first)) = fact.binding,
                    let present(owner) = fact.enumeration {
                    let (target, fields) = try read_arm(mut builder, parsed, expressions, alternative, first, arm.span)
                    let address = try storage_place(mut builder, parsed, expressions, signature, place)
                    let missed = builder.continuation(none, arm.span)
                    let yes = builder.edge(target)
                    let no = builder.edge(missed)
                    builder.close(Terminator.BranchReadVariant(owner, ordinal, address.slot, take yes, take no))
                    if let present(join) = matched {
                        builder.enter(target, fields)
                        for _ in 0usize..fields { let _ = try builder.pop_value(arm.span) }
                        let edge = builder.edge(join)
                        builder.close(Terminator.Jump(take edge))
                    } else { arms.push((child(parsed, arm, 1usize), pattern, target, fields, List<usize?>(), none)) }
                    builder.enter(missed)
                } else {
                    let target = if let present(join) = matched { join } else { builder.continuation(none, arm.span) }
                    let edge = builder.edge(target)
                    builder.close(Terminator.Jump(take edge))
                    if !or_pattern { arms.push((child(parsed, arm, 1usize), pattern, target, 0usize, List<usize?>(), none)) }
                }
            }
            if let present(target) = matched { arms.push((child(parsed, arm, 1usize), pattern, target, 0usize, List<usize?>(), none)) }
            if position + 1u32 == item.children.end && builder.blocks[builder.current].terminator.is_none() {
                builder.close(Terminator.Abort)
            }
            continue
        }
        let input = try builder.pop_value(arm.span)
        let matched = builder.continuation(none, arm.span)
        let last = position + 1u32 == item.children.end
        if let present(fact) = expressions.expression(pattern), let present(Binding.PayloadPattern(ordinal, first)) = fact.binding {
            let present(owner) = fact.enumeration else { throw LoweringError.Inconsistent(arm.span) }
            let yes = builder.edge(matched)
            let end = parsed.nodes[pattern.index as usize].children.end
            let input_root = input.root
            if let present(source_root) = input_root {
                var owned_fields = List<usize?>()
                for position in first..end {
                    let id = parsed.children[position as usize]
                    let present(field) = expressions.expression(id) else { throw LoweringError.Inconsistent(arm.span) }
                    let present(ty) = value_type(field) else { throw LoweringError.Inconsistent(arm.span) }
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
                arms.push((child(parsed, arm, 1usize), pattern, matched, 0usize, take saved_fields, none))
                builder.enter(missed)
                if last { builder.close(Terminator.Abort) }
            } else {
                for position in first..end {
                    let id = parsed.children[position as usize]
                    let present(field) = expressions.expression(id) else { throw LoweringError.Inconsistent(arm.span) }
                    let present(ty) = value_type(field) else { throw LoweringError.Inconsistent(arm.span) }
                    builder.blocks[matched].parameters.push(ty)
                }
                let operand = input.slot
                if !last { builder.values.push(input) }
                let missed = builder.continuation(none, arm.span)
                let no = builder.edge(missed)
                builder.close(Terminator.BranchVariant(owner, ordinal, operand, take yes, take no))
                arms.push((child(parsed, arm, 1usize), pattern, matched, 0usize, List<usize?>(), none))
                builder.enter(missed)
                if last { builder.close(Terminator.Abort) }
            }
        } else if last {
            let edge = builder.edge(matched)
            builder.close(Terminator.Jump(take edge))
            arms.push((child(parsed, arm, 1usize), pattern, matched, 0usize, List<usize?>(), input.root))
        } else {
            builder.values.push(input)
            let missed = builder.continuation(none, arm.span)
            try dispatch_pattern(mut builder, parsed, expressions, pattern, matched, missed)
            arms.push((child(parsed, arm, 1usize), pattern, matched, 0usize, List<usize?>(), none))
            builder.enter(missed)
        }
    }
    if let present(block) = joined { builder.work.push(Work.Enter(block)) }
    while let present((branch, pattern, block, prefix, owned_fields, drop_root)) = arms.pop() {
        if let present(join) = joined { builder.work.push(Work.Jump(join)) }
        let payload = if let present(fact) = expressions.expression(pattern),
            let present(Binding.PayloadPattern(_, first)) = fact.binding { present(first) } else { none }
        if payload.is_present() { builder.work.push(Work.LeaveScope(mark, parsed.nodes[pattern.index as usize].span)) }
        builder.work.push(Work.Evaluate(branch))
        if let present(first) = payload {
            let end = parsed.nodes[pattern.index as usize].children.end
            for position in first..end {
                let offset = (position - first) as usize
                let id = parsed.children[position as usize]
                let at = parsed.nodes[id.index as usize].span
                let present(field) = expressions.expression(id) else { throw LoweringError.Inconsistent(at) }
                let slot = if let present(Binding.Local(slot)) = field.binding { present(slot) } else { none }
                if offset < owned_fields.len(), let present(root) = owned_fields[offset] {
                    builder.work.push(Work.BindOwnedPayload(slot, root, at))
                } else {
                    builder.work.push(if let present(index) = slot { Work.BindPayload(index, at) } else { Work.Discard(at) })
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

fn storage_place(mut builder: Builder, read parsed: Parsed, read expressions: BodyFacts,
    read signature: frontend.Function, id: NodeId): Value throws LoweringError {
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
            present(Binding.ProjectPlace(owner, member)) | present(Binding.Project(owner, member)) => {
                let present(value) = value_type(fact) else { throw LoweringError.Inconsistent(item.span) }
                steps.push((owner, member, value, item.span))
                cursor = child(parsed, item, 0usize)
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
            _ => { throw LoweringError.Inconsistent(item.span) }
        }
    }
    address = try builder.read_value(address, span)
    if address.value_type.stored_type().is_none() && !address.value_type.is_receiver_borrow() {
        throw LoweringError.Inconsistent(span)
    }
    while let present((owner, member, value, at)) = steps.pop() {
        let projected = if address.value_type.is_read_place() { value.as_read_place() } else { value.as_place() }
        let present(place) = projected else { throw LoweringError.Inconsistent(at) }
        builder.emit_value(Operation.ProjectStorage(owner, member, address.slot), place, at)
        address = try builder.pop_value(at)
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

fn schedule_array_index(mut builder: Builder, read parsed: Parsed, read expressions: BodyFacts,
    read signature: frontend.Function, id: NodeId, addressed: bool, load: bool): Unit throws LoweringError {
    let item = parsed.nodes[id.index as usize]
    let operand = child(parsed, item, 0usize)
    builder.work.push(Work.ArrayIndex(id, load))
    builder.work.push(Work.Evaluate(child(parsed, item, 1usize)))
    if load {
        if addressed {
            let place = try storage_place(mut builder, parsed, expressions, signature, operand)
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

fn evaluate(mut builder: Builder, read sources: List<SourceModule>, read source: SourceFile,
    read expressions: BodyFacts, read signature: frontend.Function,
    read checked: List<CheckedModule>, id: NodeId): Unit throws LoweringError {
    let parsed = read source.syntax
    let item = parsed.nodes[id.index as usize]
    let span = item.span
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
        let owner = try builder.consume_local(if parameter { signature.local_count + index } else { index }, span)
        let value = try builder.take_value(owner, span)
        let ty = value.value_type
        builder.values.push(value)
        if owner.root.is_present() { try builder.protect(ty, span) }
        return
    }
    if let present(Binding.TakeTupleField(parameter, index, member)) = fact.binding {
        let slot = if parameter { signature.local_count + index } else { index }
        let present(base) = builder.split_locals.get(slot) else { throw LoweringError.Inconsistent(span) }
        let owner = try builder.consume_local(*base + member, span)
        let value = try builder.take_value(owner, span)
        let ty = value.value_type
        builder.values.push(value)
        if owner.root.is_present() { try builder.protect(ty, span) }
        return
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
    if let present(Binding.BorrowReceiver(operand)) = fact.binding {
        let place = try storage_place(mut builder, parsed, expressions, signature, operand)
        builder.values.push(place)
        return
    }
    if let present(Binding.FunctionAddress(target)) = fact.binding {
        let present(contract) = fact.callable else { throw LoweringError.Inconsistent(span) }
        builder.emit_value(Operation.FunctionAddress(FunctionId(target.module_index, target.index), contract),
            DataType.Callable(contract), span)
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
        builder.emit_value(Operation.EnumVariant(id, bits), DataType.Enumeration(id), span)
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
        NodeKind.Group | NodeKind.DefaultValue | NodeKind.Unsafe | NodeKind.Capture =>
            builder.work.push(Work.Evaluate(child(parsed, item, 0))),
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
            let present(payload) = fact.optional else { throw LoweringError.Inconsistent(span) }
            let ty = DataType.Optional(payload)
            builder.emit_value(Operation.ConstructOptional(payload, none), ty, span)
            if owns_value(checked, ty) { try builder.protect(ty, span) }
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
            builder.work.push(Work.SelectIf(id))
            builder.work.push(Work.Evaluate(child(parsed, item, 0)))
        },
        NodeKind.Match => {
            builder.work.push(Work.SelectMatch(id))
            let subject = child(parsed, item, 0usize)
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
            builder.work.push(Work.TestPattern(child(parsed, item, 0usize)))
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
                if clauses.kind.is(NodeKind.Conditions) {
                    for position in clauses.children.begin..clauses.children.end {
                        let clause = parsed.children[position as usize]
                        let present(condition_fact) = expressions.expression(clause) else { throw LoweringError.Inconsistent(span) }
                        if let present(Binding.OptionalPattern(_)) = condition_fact.binding {
                            builder.work.push(Work.Jump(header))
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
            let range_id = child(parsed, item, offset + 1usize)
            let range = parsed.nodes[range_id.index as usize]
            builder.work.push(Work.ForStart(id, range_id))
            if range.kind.is(NodeKind.Range) {
                builder.work.push(Work.Evaluate(child(parsed, range, 1)))
                builder.work.push(Work.Evaluate(child(parsed, range, 0)))
            } else {
                let present(place) = expressions.mutable_argument(range_id) else { throw LoweringError.Inconsistent(span) }
                builder.work.push(Work.Borrow(place, range.span))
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
            let right = child(parsed, item, 1)
            if spelling == b"&&" || spelling == b"||" {
                builder.work.push(Work.SelectShort(id, spelling == b"&&"))
            } else {
                builder.work.push(Work.Binary(id))
                builder.work.push(Work.Evaluate(right))
            }
            builder.work.push(Work.Evaluate(child(parsed, item, 0)))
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
            let arguments = parsed.nodes[child(parsed, item, 1).index as usize]
            let callee = parsed.nodes[child(parsed, item, 0).index as usize]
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
            let has_receiver = method_receiver.is_present() || value_receiver.is_present()
            var position = arguments.children.end
            let call_work = builder.work.len()
            builder.work.push(Work.Call(id, (position - arguments.children.begin) as usize +
                ((has_receiver || raw_receiver.is_present()) as usize)))
            while position > arguments.children.begin {
                position -= 1u32
                let argument = parsed.children[position as usize]
                if let present(borrowed) = expressions.mutable_argument(argument) {
                    let at = parsed.nodes[argument.index as usize].span
                    if let present(argument_fact) = expressions.expression(argument) {
                        match argument_fact.binding {
                            present(Binding.ByteArrayArgument(writable, descriptor)) => builder.work.push(Work.ByteArrayView(argument.index, writable, descriptor, at)),
                            present(Binding.SliceRange(lower, upper, inclusive)) => {
                                let writable = if let present(DataType.MutableBytes(_)) = argument_fact.view { true } else { false }
                                builder.work.push(Work.SliceRange(lower.is_present(), upper.is_present(), inclusive, true, at))
                                builder.work.push(Work.ByteArrayView(argument.index, writable, none, at))
                                builder.work.push(Work.Borrow(borrowed, at))
                                schedule_slice_bounds(mut builder, lower, upper)
                                continue
                            },
                            _ => {}
                        }
                    }
                    builder.work.push(Work.Borrow(borrowed, at))
                } else if let present(argument_fact) = expressions.expression(argument) {
                    if let present(Binding.ByteSliceReborrow(parameter, writable, descriptor)) = argument_fact.binding {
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
                builder.work.push(Work.Borrow(borrowed, parsed.nodes[base.index as usize].span))
            }
            if let present(base) = value_receiver { builder.work.push(Work.Evaluate(base)) }
            if let present(pointer) = raw_receiver { builder.work.push(Work.Evaluate(pointer)) }
        },
        NodeKind.Integer | NodeKind.Floating | NodeKind.Character | NodeKind.Unary => {
            if let present(bits) = fact.integer {
                let present(scalar) = fact.scalar else { throw LoweringError.Inconsistent(span) }
                if scalar.is_float() { builder.emit(Operation.Float(scalar, bits as u64), scalar, span) }
                else { builder.emit(Operation.Integer(scalar, bits), scalar, span) }
            } else if item.kind.is(NodeKind.Unary) {
                let spelling = try operator(source, item)
                if spelling == b"-" { builder.work.push(Work.Negate(span)) }
                else if spelling == b"!" { builder.work.push(Work.Complement(span)) }
                else if let present(Binding.TakeLocal(slot)) = fact.binding { builder.work.push(Work.MoveLocal(slot)) }
                else if spelling != b"take" && spelling != b"read" { throw LoweringError.Inconsistent(span) }
                builder.work.push(Work.Evaluate(child(parsed, item, 0)))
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
                try schedule_array_index(mut builder, parsed, expressions, signature, id, addressed, true)
                return
            }
            if let present(Binding.SliceRange(lower, upper, inclusive)) = fact.binding {
                builder.work.push(Work.SliceRange(lower.is_present(), upper.is_present(), inclusive, false, span))
                schedule_slice_bounds(mut builder, lower, upper)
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
                builder.work.push(Work.Bind(id))
                let last = item.children.end - 1u32
                let initializer = if parsed.nodes[parsed.children[last as usize].index as usize].kind.is(NodeKind.LetElse) {
                    parsed.children[(last - 1u32) as usize]
                } else { parsed.children[last as usize] }
                builder.work.push(Work.Evaluate(initializer))
            }
        },
        NodeKind.Assign => {
            builder.work.push(Work.Assign(id))
            if let present(Binding.ArrayIndex(_) | Binding.MutableSliceIndex) = fact.binding {
                var target = child(parsed, item, 0usize)
                while parsed.nodes[target.index as usize].kind.is(NodeKind.Group) {
                    target = child(parsed, parsed.nodes[target.index as usize], 0usize)
                }
                if let present(Binding.MutableSliceIndex) = fact.binding {
                    let index = parsed.nodes[target.index as usize]
                    builder.work.push(Work.SliceIndex(index.span, true))
                    builder.work.push(Work.Evaluate(child(parsed, index, 1usize)))
                    builder.work.push(Work.Evaluate(child(parsed, index, 0usize)))
                } else {
                    try schedule_array_index(mut builder, parsed, expressions, signature, target, true, false)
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
                    let loaded = try builder.load(value, span)
                    builder.values.push(loaded)
                },
                present(Binding.Local(id)) => {
                    if expressions.local_is_taken(id) { builder.blocks[builder.current].locals.push(LocalEvent.Read(id, span)) }
                    let position = try builder.local_position(id, span)
                    let value = builder.locals[position].value
                    let loaded = if let present(DataType.ReadProductPlace(_) | DataType.ProductPlace(_)) = fact.view { value }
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
                let place = try storage_place(mut builder, parsed, expressions, signature, child(parsed, item, 0usize))
                builder.emit_value(Operation.LoadField(product, member, place.slot), result, span)
                return
            }
            if let present(Binding.ProjectPlace(_, member)) = fact.binding {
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
                }
                let place = try storage_place(mut builder, parsed, expressions, signature, id)
                let loaded = try builder.load(place, span)
                builder.values.push(loaded)
                return
            } else if let present(Binding.Project(_, _)) = fact.binding { builder.work.push(Work.Project(id)) }
            else if value_type(fact).is_present() { throw LoweringError.Inconsistent(span) }
            builder.work.push(Work.Evaluate(child(parsed, item, 0usize)))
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

fn lower_let_else(mut builder: Builder, read parsed: Parsed, read expressions: BodyFacts,
    read checked: List<CheckedModule>, id: NodeId, value: Value, at: Span): Unit throws LoweringError {
    let item = parsed.nodes[id.index as usize]
    let pattern_id = child(parsed, item, 0usize)
    let else_node = parsed.nodes[parsed.children[(item.children.end - 1u32) as usize].index as usize]
    let else_block = child(parsed, else_node, 0usize)
    let present(pattern) = expressions.expression(pattern_id) else { throw LoweringError.Inconsistent(at) }
    match pattern.binding {
        present(Binding.TaggedPattern(alternate, binding_index)) => {
            let (positive, negative) = match value.value_type {
                DataType.Outcome(outcome) => (outcome.ok.value_type(), present(outcome.err.value_type())),
                DataType.Optional(payload) => (payload.value_type(), none),
                _ => throw LoweringError.Inconsistent(at)
            }
            let matched_payload = if alternate { negative } else { present(positive) }
            let unmatched_payload = if alternate { present(positive) } else { negative }
            let matched_root = if let present(ty) = matched_payload, owns_value(checked, ty) { builder.new_root(ty).root } else { none }
            let else_root = if let present(ty) = unmatched_payload, owns_value(checked, ty) { builder.new_root(ty).root } else { none }
            let matched_block = builder.continuation(if matched_root.is_present() { none } else { matched_payload }, at)
            let else_target = builder.continuation(if else_root.is_present() { none } else { unmatched_payload }, else_node.span)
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
                let is_tuple = if let present(sub) = expressions.expression(subpattern),
                    let present(Binding.TuplePattern) = sub.binding { true } else { false }
                if is_tuple {
                    if let present(index) = matched_root { builder.work.push(Work.BindOwnedTuplePattern(subpattern, index)) }
                    else { builder.work.push(Work.BindTuplePattern(subpattern)) }
                } else {
                    builder.work.push(if let present(index) = matched_root { Work.BindOwnedPayload(binding_index, index, at) }
                        else if let present(index) = binding_index { Work.BindPayload(index, at) } else { Work.Discard(at) })
                }
            }
            builder.work.push(Work.Enter(matched_block))
            builder.work.push(Work.Evaluate(else_block))
            if let present(index) = else_root { builder.work.push(Work.DropRoot(index, else_node.span)) }
            else if unmatched_payload.is_present() { builder.work.push(Work.Discard(else_node.span)) }
            builder.work.push(Work.Enter(else_target))
        },
        present(Binding.PayloadPattern(ordinal, first)) => {
            let present(owner) = pattern.enumeration else { throw LoweringError.Inconsistent(at) }
            let matched_block = builder.continuation(none, at)
            let else_target = builder.continuation(none, else_node.span)
            let yes = builder.edge(matched_block)
            let no = builder.edge(else_target)
            let end = parsed.nodes[pattern_id.index as usize].children.end
            if let present(source_root) = value.root {
                var owned_fields = List<usize?>()
                for position in first..end {
                    let child_id = parsed.children[position as usize]
                    let present(field) = expressions.expression(child_id) else { throw LoweringError.Inconsistent(at) }
                    let present(ty) = value_type(field) else { throw LoweringError.Inconsistent(at) }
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
                for position in first..end {
                    let child_id = parsed.children[position as usize]
                    let present(field) = expressions.expression(child_id) else { throw LoweringError.Inconsistent(at) }
                    let present(ty) = value_type(field) else { throw LoweringError.Inconsistent(at) }
                    builder.blocks[matched_block].parameters.push(ty)
                }
                builder.close(Terminator.BranchVariant(owner, ordinal, value.slot, take yes, take no))
                builder.work.push(Work.Unit(at))
                for position in first..end {
                    let child_id = parsed.children[position as usize]
                    let field_at = parsed.nodes[child_id.index as usize].span
                    let present(field) = expressions.expression(child_id) else { throw LoweringError.Inconsistent(field_at) }
                    builder.work.push(if let present(Binding.Local(slot)) = field.binding { Work.BindPayload(slot, field_at) }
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
        _ => { throw LoweringError.Inconsistent(at) }
    }
}

fn lower_function(read sources: List<SourceModule>, owner: usize, read expressions: BodyFacts, read signature: frontend.Function,
    read checked: List<CheckedModule>, read arrays: Map<usize, usize>,
    take async_setup: (CoroutinePlan, ProductId, EnumId, DataType?, List<DataType>, DataType)? = none): Function throws LoweringError {
    let source = source_file(sources, owner)
    let parsed = read source.syntax
    let span = parsed.nodes[signature.body.index as usize].span
    let constructed = if signature.result_source.is_none(), let DataType.ProductPlace(id) = signature.result {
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
                if !expressions.parameter_is_addressed(index) { continue }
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
            Work.Borrow(argument, at) => {
                match argument {
                    MutArgument.Local(id, operand) => {
                        let position = try builder.local_position(id, at)
                        let place = builder.locals[position].value
                        if expressions.local_is_taken(id) || place.root.is_present() {
                            builder.blocks[builder.current].locals.push(LocalEvent.Read(id, operand))
                        }
                        let address = try builder.read_value(place, at, expressions.local_is_addressed(id))
                        builder.values.push(address)
                    },
                    MutArgument.Parameter(index) => {
                        let place = try parameter_value(mut builder, expressions, signature, index, at)
                        let address = try builder.read_value(place, at)
                        builder.values.push(address)
                    },
                    MutArgument.StaticScalar(index, scalar) =>
                        builder.emit_value(Operation.StaticAddress(StaticId(index)), DataType.ReadScalarPlace(scalar), at),
                    MutArgument.AtomicPlace(node) => builder.work.push(Work.Evaluate(node)),
                    MutArgument.Projected(id) => {
                        let place = try storage_place(mut builder, parsed, expressions, signature, id)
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
                if value.root.is_present() { throw LoweringError.Unsupported(at) }
                if let DataType.ReadByteProduct(_) = value.value_type { builder.values.push(value) }
                else { try builder.address(value, at) }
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
            Work.LeaveScope(size, at) => builder.leave_scope(size, at, true),
            Work.Return(at) => {
                try builder.finish_result(constructed, at)
            },
            Work.Raise(at) => {
                let error = try builder.pop_value(at)
                try builder.finish(error, true, at)
            },
            Work.UnwrapOutcome(at) => { try lower_unwrap_outcome(mut builder, checked, at) },
            Work.Await(id) => { try lower_await(mut builder, parsed, expressions, checked, id) },
            Work.ConstructOutcome(outcome, failed, at) => {
                let operand = try builder.pop_value(at)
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
                let operand = try builder.pop_value(at)
                let operand = try builder.take_value(operand, at)
                let ty = DataType.Optional(payload)
                builder.emit_value(Operation.ConstructOptional(payload, present(operand.slot)), ty, at)
                if owns_value(checked, ty) { try builder.protect(ty, at) }
            },
            Work.BindPayload(id, at) => {
                let payload = try builder.pop_value(at)
                let stored = if expressions.local_is_addressed(id) {
                    try builder.address(payload, at)
                    try builder.pop_value(at)
                } else { payload }
                try builder.bind(expressions, id, stored, at)
            },
            Work.BindOwnedPayload(id, root, at) => {
                let value = Value(0usize, builder.owned[root].value_type, present(root))
                if let present(index) = id { try builder.bind(expressions, index, value, at) }
                else { builder.drop_value(value, at) }
            },
            Work.BindTuplePattern(id) => {
                let input = try builder.pop_value(parsed.nodes[id.index as usize].span)
                try lower_tuple_pattern(mut builder, parsed, expressions, checked, id, input)
            },
            Work.BindOwnedTuplePattern(id, root) => {
                let input = Value(0usize, builder.owned[root].value_type, present(root))
                try lower_tuple_pattern(mut builder, parsed, expressions, checked, id, input)
            },
            Work.Bind(id) => {
                let at = parsed.nodes[id.index as usize].span
                let value = try builder.pop_value(at)
                let present(fact) = expressions.expression(id) else { throw LoweringError.Inconsistent(at) }
                match fact.binding {
                    present(Binding.Local(slot)) => {
                        let addressable = if let DataType.ProductPlace(_) = value.value_type { false } else { value.root.is_none() }
                        let stored = if expressions.local_is_addressed(slot) && addressable {
                            try builder.address(value, at)
                            try builder.pop_value(at)
                        } else { value }
                        try builder.bind_maybe_split(expressions, checked, slot, stored, at)
                    },
                    present(Binding.TuplePattern) => {
                        let pattern = child(parsed, parsed.nodes[id.index as usize], 0usize)
                        try lower_tuple_pattern(mut builder, parsed, expressions, checked, pattern, value)
                    },
                    present(Binding.LetElse) => {
                        try lower_let_else(mut builder, parsed, expressions, checked, id, value, at)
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
                    if destination.value_type.stored_type().is_present() { try builder.store(destination, value, at) }
                    else { builder.locals[position].value = value }
                }
            },
            Work.Assign(id) => {
                let item = parsed.nodes[id.index as usize]
                let at = item.span
                let present(fact) = expressions.expression(id) else { throw LoweringError.Inconsistent(at) }
                let element = if let present(Binding.ArrayIndex(_) | Binding.MutableSliceIndex) = fact.binding {
                    present(try builder.pop_value(at))
                } else { none }
                let right = try builder.pop_value(at)
                if let present(Binding.ReplaceOptionalCell(storage, payload)) = fact.binding {
                    let present(root) = right.root else { throw LoweringError.Inconsistent(at) }
                    let pointer = try optional_cell_pointer(mut builder, storage, payload, at)
                    builder.emit(Operation.ReplaceOptionalCell(payload, pointer.slot, root), Scalar.Unit, at)
                    continue
                }
                if let present(Binding.InitializeResultField(product, member)) = fact.binding {
                    if right.value_type.is_read_place() { throw LoweringError.Unsupported(at) }
                    builder.emit(Operation.InitializeResultField(product, member, right.slot), Scalar.Unit, at)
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
                    } else if let present(Binding.ProjectPlace(_, _)) = fact.binding {
                        try storage_place(mut builder, parsed, expressions, signature, child(parsed, item, 0usize))
                    } else { throw LoweringError.Inconsistent(at) }
                let spelling = try operator(source, item)
                if let present(Binding.Local(slot)) = fact.binding, expressions.local_is_taken(slot) {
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
                if destination.value_type.stored_type().is_present() { try builder.store(destination, value, at) }
                else if let present(index) = position { builder.locals[index].value = value }
                else { throw LoweringError.Inconsistent(at) }
                builder.emit(Operation.Unit, Scalar.Unit, at)
            },
            Work.Enter(block) => builder.enter(block),
            Work.Jump(block) => {
                let result = builder.blocks[block].result_root
                let at = builder.blocks[block].span
                if let present(owner) = result, let present(root) = owner.root {
                    let value = try builder.pop_value(at)
                    let raw = try builder.take_value(value, at)
                    builder.blocks[builder.current].instructions.push(Instruction(Operation.InitOwned(root, raw.slot), at))
                }
                let edge = builder.edge(block)
                builder.close(Terminator.Jump(take edge))
            },
            Work.Binary(id) => {
                let item = parsed.nodes[id.index as usize]
                let right = try builder.pop_value(item.span)
                let left = try builder.pop_value(item.span)
                let present(fact) = expressions.expression(id) else { throw LoweringError.Inconsistent(item.span) }
                let present(scalar) = fact.scalar else { throw LoweringError.Inconsistent(item.span) }
                let operation = try binary(try operator(source, item), left, right, item.span)
                builder.emit(take operation, scalar, item.span)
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
                builder.emit(Operation.Cast(try operand.scalar(span), target, operand.slot), target, span)
            },
            Work.Call(id, count) => {
                let first_default = builder.owned.len()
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
                var index = count
                while index > 0usize {
                    index -= 1usize
                    let value = try builder.pop_value(item.span)
                    if index >= first_variadic {
                        if value.root.is_present() { throw LoweringError.Inconsistent(item.span) }
                        arguments[index] = value.slot
                        variadic.push(value.value_type)
                    } else if value.root.is_present() { owned_arguments.push((index, value)) }
                    else { arguments[index] = value.slot }
                }
                variadic.reverse()
                let counter = if let present(Binding.ConstructRefCell(_)) = fact.binding {
                    if count != 1usize { throw LoweringError.Inconsistent(item.span) }
                    builder.emit(Operation.Integer(Scalar.Isize, 0u128), Scalar.Isize, item.span)
                    present((try builder.pop_value(item.span)).slot)
                } else { none }
                while let present((position, value)) = owned_arguments.pop() {
                    let raw = try builder.take_value(value, item.span)
                    arguments[position] = raw.slot
                }
                match fact.binding {
                    present(Binding.Function(target)) | present(Binding.ThrowingCall(target, _, _)) | present(Binding.CaptureCall(target, _, _)) => {
                        let callee = read checked[target.module_index].functions[target.index]
                        if let present(plan) = callee.defaults {
                            if count < callee.parameters.len() {
                                for position in 0usize..count {
                                    if owns_value(checked, callee.parameters[position]) { throw LoweringError.Unsupported(item.span) }
                                }
                            }
                            arguments.reserve_exact(callee.parameters.len() - arguments.len())
                            for position in count..callee.parameters.len() {
                                let helper = FunctionId(target.module_index, plan.first_helper + (position - plan.first_parameter))
                                let result = checked[helper.module_index].functions[helper.index].result
                                builder.emit_value(Operation.Call(helper, arguments.as_slice().to_vec()), result, item.span)
                                var value = try builder.pop_value(item.span)
                                if let DataType.ReadProductPlace(id) = callee.parameters[position] {
                                    if !result.is(DataType.Product(id)) { throw LoweringError.Inconsistent(item.span) }
                                    let product = read checked[id.module_index].products[id.index]
                                    try builder.borrow_default(value, id, product.copyable, item.span)
                                    value = try builder.pop_value(item.span)
                                }
                                arguments.push(value.slot)
                            }
                        }
                    },
                    _ => {}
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
                        if let present(result) = value_type(fact) {
                            let operation = if variadic.is_empty() { Operation.Call(id, take arguments) }
                                else { Operation.CallVariadic(id, take arguments, take variadic) }
                            builder.emit_value(take operation, result, item.span)
                            if owns_value(checked, result) { try builder.protect(result, item.span) }
                            let root = builder.values[builder.values.len() - 1usize].root
                            builder.drop_roots(first_default, item.span, root)
                        } else { builder.close(Terminator.CallNever(id, take arguments, take variadic, item.span)) }
                    },
                    present(Binding.ThrowingCall(target, error, _)) => {
                        let result = value_type(fact)
                        let owned = if let present(ty) = result { owns_value(checked, ty) } else { false }
                        try builder.invoke(mettle_ir.InvokeTarget.Direct(FunctionId(target.module_index, target.index)), take arguments,
                            result, error, item.span, present(first_default), owned, owns_value(checked, error))
                    },
                    present(Binding.CaptureCall(target, outcome, _)) => {
                        let ty = DataType.Outcome(outcome)
                        builder.emit_value(Operation.CaptureCall(FunctionId(target.module_index, target.index),
                            take arguments), ty, item.span)
                        if owns_value(checked, ty) { try builder.protect(ty, item.span) }
                        let root = builder.values[builder.values.len() - 1usize].root
                        builder.drop_roots(first_default, item.span, root)
                    },
                    present(Binding.Construct(product)) => {
                        let present(result) = value_type(fact) else { throw LoweringError.Inconsistent(item.span) }
                        builder.emit_value(Operation.Construct(product, take arguments), result, item.span)
                        if owns_value(checked, result) { try builder.protect(result, item.span) }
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
                    },
                    _ => { throw LoweringError.Inconsistent(item.span) }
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
                        let present(scalar) = pointer.scalar() else { throw LoweringError.Inconsistent(span) }
                        builder.emit_value(Operation.PointerAdd(scalar, base.slot, offset.slot), DataType.Pointer(pointer), span)
                    },
                    present(Binding.PointerCast) => {
                        let operand = try builder.pop_value(span)
                        let present(pointer) = fact.pointer else { throw LoweringError.Inconsistent(span) }
                        let present(scalar) = pointer.scalar() else { throw LoweringError.Inconsistent(span) }
                        builder.emit_value(Operation.PointerCast(scalar, operand.slot), DataType.Pointer(pointer), span)
                    },
                    present(Binding.PointerReadUnaligned) => {
                        let operand = try builder.pop_value(span)
                        let present(scalar) = fact.scalar else { throw LoweringError.Inconsistent(span) }
                        builder.emit(Operation.PointerReadUnaligned(scalar, operand.slot), scalar, span)
                    },
                    _ => { throw LoweringError.Inconsistent(span) }
                }
            },
            Work.Project(id) => {
                let span = parsed.nodes[id.index as usize].span
                let present(fact) = expressions.expression(id) else { throw LoweringError.Inconsistent(span) }
                let present(Binding.Project(product, member)) = fact.binding else { throw LoweringError.Inconsistent(span) }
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
                } else if base.value_type.is_read_place() || base.value_type.is(DataType.ProductPlace(product)) {
                    if let DataType.Callable(_) | DataType.Pointer(_) | DataType.ByteSlicePointer(_) = result {
                        builder.emit_value(Operation.LoadField(product, member, base.slot), result, span)
                        continue
                    }
                    let projection = if base.value_type.is_read_place() { result.as_read_place() } else { result.as_place() }
                    let present(place) = projection else { throw LoweringError.Inconsistent(span) }
                    builder.emit_value(Operation.ProjectStorage(product, member, base.slot), place, span)
                    let address = try builder.pop_value(span)
                    let loaded = try builder.load(address, span)
                    builder.values.push(loaded)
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
                let present(element) = base.value_type.slice_element() else { throw LoweringError.Inconsistent(span) }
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
                builder.emit_value(Operation.StaticArrayView(*array), DataType.StaticBytes, span)
            },
            Work.ArrayLiteral(id) => {
                let item = parsed.nodes[id.index as usize]
                let present(fact) = expressions.expression(id) else { throw LoweringError.Inconsistent(item.span) }
                let present(DataType.Array(array)) = value_type(fact) else { throw LoweringError.Inconsistent(item.span) }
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
            },
            Work.ArrayIndex(id, load) => {
                let item = parsed.nodes[id.index as usize]
                let at = item.span
                let subscript = try builder.pop_value(at)
                let operand = child(parsed, item, 0usize)
                let base = if load { try builder.pop_value(at) }
                    else { try storage_place(mut builder, parsed, expressions, signature, operand) }
                let present(DataType.Array(array)) = base.value_type.stored_type() else { throw LoweringError.Inconsistent(at) }
                let place = if base.value_type.is_read_place() { DataType.ReadScalarPlace(array.element) }
                    else { DataType.ScalarPlace(array.element) }
                builder.emit_value(Operation.IndexArray(array, base.slot, subscript.slot, try subscript.scalar(at)), place, at)
                if load {
                    let address = try builder.pop_value(at)
                    let value = try builder.load(address, at)
                    builder.values.push(value)
                }
            },
            Work.BytePointer(id) => {
                let span = parsed.nodes[id.index as usize].span
                let present(fact) = expressions.expression(id) else { throw LoweringError.Inconsistent(span) }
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
                let base = if let present(value) = trailing_base { value } else { try builder.pop_value(span) }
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
            Work.SelectMatch(id) => { try lower_match(mut builder, parsed, expressions, signature, id, checked) },
            Work.EnterReadArm(block, prefix) => { builder.enter(block, prefix) },
            Work.TestPattern(id) => {
                try lower_pattern_test(mut builder, parsed, expressions, id, parsed.nodes[id.index as usize].span)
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
            Work.ForStart(id, range_id) => {
                let item = parsed.nodes[id.index as usize]
                let range = parsed.nodes[range_id.index as usize]
                let at = item.span
                let array = if range.kind.is(NodeKind.Range) { none } else {
                    let base = try builder.pop_value(at)
                    let present(DataType.Array(array)) = base.value_type.stored_type() else {
                        throw LoweringError.Inconsistent(range.span)
                    }
                    builder.emit(Operation.Integer(Scalar.Usize, 0u128), Scalar.Usize, at)
                    builder.emit(Operation.Integer(Scalar.Usize, array.count as u128), Scalar.Usize, at)
                    present((base, array))
                }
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
                let header = builder.continuation(none, at)
                let frame = LoopFrame(id.index, header, present(exit), locals, pending, false,
                    2usize + (array.is_present() as usize), none, builder.owned.len())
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
                if let present(Binding.Local(slot)) = fact.binding {
                    let index = builder.values[pending]
                    var value = if let present((_, array)) = array {
                        let base = builder.values[pending + 2usize]
                        let place = if base.value_type.is_read_place() { DataType.ReadScalarPlace(array.element) }
                            else { DataType.ScalarPlace(array.element) }
                        builder.emit_value(Operation.IndexArray(array, base.slot, index.slot, Scalar.Usize), place, at)
                        let address = try builder.pop_value(at)
                        try builder.load(address, at)
                    } else { index }
                    if expressions.local_is_addressed(slot) {
                        try builder.address(value, at)
                        value = try builder.pop_value(at)
                    }
                    try builder.bind(expressions, slot, value, at)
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
                builder.work.push(Work.Jump(frame.header))
                builder.work.push(Work.Discard(at))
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
                    let missed = try builder.loop_edge(exit, frame, frame.pending, none, at)
                    if literal == present(false) {
                        builder.close(Terminator.Jump(take missed))
                        continue
                    }
                    if let present(Binding.OptionalPattern(binding_index)) = fact.binding {
                        let DataType.Optional(payload) = value.value_type else { throw LoweringError.Inconsistent(at) }
                        let matched = builder.continuation(present(payload.value_type()), at)
                        let taken = builder.edge(matched)
                        builder.close(Terminator.SwitchOptional(payload, value.slot, take taken, take missed))
                        builder.enter(matched)
                        let data = try builder.pop_value(at)
                        if let present(index) = binding_index { try builder.bind(expressions, index, data, at) }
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
    let symbol = if let present(name) = signature.c_symbol.as_view() { present(name.duplicate()) } else { none }
    Function(take parameters, signature.result, take blocks, declaration, signature.inline_hint, signature.track_caller, signature.unsafe_call, take symbol,
        signature.error, signature.result_source, take builder.owned)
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
            functions.push(try lower_function(sources, index, facts.bodies[function], signature, checked, arrays))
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
                products.push(none)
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
            if !item.value_eligible || item.variants.is_empty() {
                enumerations.push(none)
                continue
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
            callables.push(mettle_types.CallableSignature(take parameters, signature.result, signature.error))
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
