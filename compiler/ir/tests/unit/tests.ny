import alloc.hash_map.Set
import alloc.vec.List
import nylon_foundation.Span
import nylon_types.{ AssemblyOperand, AssemblyOptions, AssemblyPiece, AssemblyRegister, CallableSignature, CopyPayload, DataType, EffectPayload, EnumId, EnumRepresentation, InlineHint, OutcomeType, Pointee, PointerAccess, ProductId, Scalar, ScalarArray, SliceBacking, SliceElement, TypeId, TypeIdentity }
import super.{ Arithmetic, ArrayArgument, Assembly, Block, Edge, Enumeration, ExtOp, Function, FunctionId, Instruction, InvalidIr, InvokeTarget, Module, Operation, OwnedRoot, Product, Program, Shift, StaticArray, StaticId, StaticStorage, Terminator, VariantFields, Violation, product, verify }
import super.borrow_flow.Origins

@test
fn origin_join_merges_interleaved_ids(): Unit {
    var left = Origins(alloc.vec.from_array([2usize, 4usize, 8usize]))
    let right = Origins(alloc.vec.from_array([1usize, 2usize, 5usize, 8usize, 9usize]))
    assert(left.join(right), "union must report newly added ids")
    assert(left.items.as_slice() == [1usize, 2usize, 4usize, 5usize, 8usize, 9usize],
        "union must retain all ids in order without duplicates")
    assert(!left.join(right), "joining a subset must report no change")
    assert(!left.insert(5usize), "inserting an existing id must report no change")
    assert(left.insert(0usize) && left.insert(6usize) && left.insert(10usize),
        "insertion must work before, within, and after the existing ids")
    assert(left.items.as_slice() == [0usize, 1usize, 2usize, 4usize, 5usize, 6usize, 8usize, 9usize, 10usize],
        "insertion must preserve sorted order")
    assert(left.remove(0usize) && left.remove(5usize) && left.remove(10usize) && !left.remove(10usize),
        "removal must work at either end and report absent ids")
    assert(left.items.as_slice() == [1usize, 2usize, 4usize, 6usize, 8usize, 9usize],
        "removal must preserve sorted order")
}

fn borrow_function_for_gap_test(name: [u8], result: TypeId, take blocks: List<super.borrow_ir.BorrowBlock>,
    values: usize, span: Span): super.borrow_ir.BorrowFunction {
    var scopes = List<usize?>()
    scopes.push(none)
    super.borrow_ir.BorrowFunction(name.to_vec(), result, 0usize, List<super.borrow_ir.BorrowLocal>(), take blocks,
        take scopes, List<usize>(), List<usize>(), List<super.borrow_ir.WithinFlow>(), false, false, false, false,
        span, values, TypeId.unknown(), none, List<usize>(), false, List<TypeId>(), List<usize>(), false)
}

fn borrow_instruction_for_gap_test(op: super.borrow_ir.BorrowOp, id: usize, ty: TypeId, take operands: List<super.borrow_ir.BorrowValue>,
    callee: usize?, span: Span): super.borrow_ir.BorrowInstruction {
    super.borrow_ir.BorrowInstruction(op, super.borrow_ir.BorrowValue(present(id), ty, super.borrow_ir.ValueAccess.Owned),
        take operands, none, callee, span, 0usize, List<usize>(), none, List<u8>(), 0i64, List<TypeId>(),
        TypeId.unknown(), false, TypeId.unknown(), TypeId.unknown(), none)
}

@test
fn catching_a_direct_call_keeps_its_view_result(): Unit throws super.borrow_origins.AnalysisLimit {
    let span = Span(0u32, 1u32, 2u32)
    var store = nylon_types.TypeStore.new()
    let view = store.view_type(TypeId.i32(), nylon_types.store.records.ParameterMode.Read)
    let callee = borrow_function_for_gap_test(b"callee", view, List<super.borrow_ir.BorrowBlock>(), 0usize, span)
    var summaries = List<super.borrow_effects.FunctionEffects>()
    summaries.push(super.borrow_effects.FunctionEffects.empty())
    var instructions = List<super.borrow_ir.BorrowInstruction>()
    instructions.push(borrow_instruction_for_gap_test(super.borrow_ir.BorrowOp.CatchCall, 0usize, view,
        List<super.borrow_ir.BorrowValue>(), present(0usize), span))
    var blocks = List<super.borrow_ir.BorrowBlock>()
    blocks.push(super.borrow_ir.BorrowBlock(take instructions, super.borrow_ir.BorrowTerminator(
        super.borrow_ir.BorrowExit.Return, present(super.borrow_ir.BorrowValue(present(0usize), view,
        super.borrow_ir.ValueAccess.Owned)), 0usize, 0usize, span)))
    let caller = borrow_function_for_gap_test(b"caller", view, take blocks, 1usize, span)
    var functions = List<super.borrow_ir.BorrowFunction>()
    functions.push(take callee)
    functions.push(take caller)
    let program = super.borrow_ir.BorrowProgram(take functions, List<super.borrow_ir.BorrowStatic>(),
        List<super.borrow_ir.Destructor>(), none)
    let facts = try super.borrow_origins.origins(program.functions[1usize], store, program, summaries)
    assert(facts.facts.values[0usize].contains(1usize), "a catching call must carry its view result")
    assert(facts.facts.points[0usize][0usize].defines.contains(1usize), "the view loan must be defined at the catching call")
    assert(facts.facts.loans.find(1usize).is_present(), "the catching call must create a loan for its view path")
}

@test
fn returned_loans_report_once_for_an_invalid_local_root(): Unit {
    let span = Span(0u32, 1u32, 2u32)
    var blocks = List<super.borrow_ir.BorrowBlock>()
    blocks.push(super.borrow_ir.BorrowBlock(List<super.borrow_ir.BorrowInstruction>(),
        super.borrow_ir.BorrowTerminator(super.borrow_ir.BorrowExit.Return, none, 0usize, 0usize, span)))
    let function = borrow_function_for_gap_test(b"returned", TypeId.i32(), take blocks, 0usize, span)
    var facts = super.borrow_check.OriginFacts.empty()
    facts.points.push(List<super.borrow_check.Point>())
    facts.returns.push(Origins.single(0usize))
    facts.stored_in.push(Origins.empty())
    facts.loans.ensure(0usize)
    facts.loans.items[0usize].targets.push(super.borrow_flow.Target(super.borrow_ir.Place.at(99i64), Origins.empty()))
    facts.loans.items[0usize].targets.push(super.borrow_flow.Target(super.borrow_ir.Place.at(100i64), Origins.empty()))
    var errors = List<super.borrow_check.LoanError>()
    super.borrow_check.check_loans(function, nylon_types.TypeStore.new(), facts, mut errors)
    assert(errors.len() == 1usize, "one return must not report the same escaping loan for every target")
    let super.borrow_check.LoanViolation.EscapingResult = errors[0usize].violation else { panic("an invalid local root must not pass as static storage") }
    assert(errors[0usize].span.begin == span.begin, "an escaping return must retain its terminator span")
}

@test
fn reject_forged_callable_targets(): Unit {
    let span = Span(1, 2, 3)
    let scalar = DataType.from_scalar(Scalar.I32)
    for operation in alloc.vec.from_array([
        Operation.IndirectCall(0usize, 0usize, alloc.vec.from_array([1usize]), false),
        Operation.IndirectCall(1usize, 0usize, alloc.vec.from_array([1usize]), false),
        Operation.FunctionAddress(FunctionId(0usize, 1usize), 0usize),
        Operation.FunctionAddress(FunctionId(0usize, 2usize), 0usize),
        Operation.FunctionAddress(FunctionId(0usize, 3usize), 0usize)
    ]) {
        var store = nylon_types.TypeStore.new()
        let _ = store.register_native_callable(0usize)
        store.intern_native_views()
        let pointer = store.thin_pointer(nylon_types.ThinPointer(nylon_types.PointerAccess.Read, nylon_types.Pointee.Scalar(Scalar.U8)))
        let instructions = alloc.vec.from_array([
            Instruction(Operation.Parameter(0usize), span),
            Instruction(Operation.Integer(Scalar.I32, 0u128), span),
            Instruction(take operation, span)
        ])
        let blocks = alloc.vec.from_array([Block(List<DataType>(), take instructions, Terminator.Return(1usize), span)])
        var functions = alloc.vec.from_array([Function(alloc.vec.from_array([pointer]), scalar,
            take blocks, span, InlineHint.Default, false, false, none, none, none, List<OwnedRoot>())])
        for variant in 0usize..3usize {
            let parameters = alloc.vec.from_array([scalar])
            let result = if variant == 1usize { DataType.from_scalar(Scalar.U32) } else { scalar }
            let instructions = alloc.vec.from_array([Instruction(Operation.Integer(
                if variant == 1usize { Scalar.U32 } else { Scalar.I32 }, 0u128), span)])
            let blocks = alloc.vec.from_array([Block(List<DataType>(), take instructions, Terminator.Return(0usize), span)])
            let effect = if variant == 2usize { present(scalar) } else { none }
            functions.push(Function(take parameters, result, take blocks, span, InlineHint.Default,
                false, variant == 0usize, none, effect, none, List<OwnedRoot>()))
        }
        let module_ir = Module(take functions, List<Product?>(), List<Enumeration?>())
        let contracts = alloc.vec.from_array([nylon_types.CallableSignature(alloc.vec.from_array([scalar]), DataType.from_scalar(Scalar.I32), none, none, false, false, false)])
        let failure(error) = capture verify(Program(alloc.vec.from_array([take module_ir]), none, take contracts, List<StaticArray>(), List<StaticStorage>(), List<nylon_types.ErasedShape>(), take store)) else {
            core.panic.panic("verifier admitted a forged callable target")
        }
        let Violation.CallTarget = error.violation else { core.panic.panic("incorrect callable target diagnostic") }
    }
}

@test
fn reject_forged_indirect_arguments_and_effects(): Unit {
    let span = Span(1, 2, 3)
    for (operation, expected) in alloc.vec.from_array([
        (Operation.IndirectCall(0usize, 1usize, alloc.vec.from_array([2usize]), true), Violation.CallTarget),
        (Operation.IndirectCall(0usize, 0usize, List<usize>(), false), Violation.ArgumentCount),
        (Operation.IndirectCall(0usize, 0usize, alloc.vec.from_array([3usize]), false), Violation.ArgumentType),
        (Operation.IndirectCall(0usize, 0usize, alloc.vec.from_array([2usize]), true), Violation.Effect),
        (Operation.IndirectCall(1usize, 1usize, alloc.vec.from_array([2usize]), false), Violation.Effect)
    ]) {
        var store = nylon_types.TypeStore.new()
        let _ = store.register_native_callable(0usize)
        let _ = store.register_native_callable(1usize)
        store.intern_native_views()
        let parameters = alloc.vec.from_array([store.callable_data(0usize), store.callable_data(1usize)])
        let instructions = alloc.vec.from_array([
            Instruction(Operation.Parameter(0usize), span),
            Instruction(Operation.Parameter(1usize), span),
            Instruction(Operation.Integer(Scalar.I32, 0u128), span),
            Instruction(Operation.Boolean(false), span),
            Instruction(take operation, span)
        ])
        let blocks = alloc.vec.from_array([Block(List<DataType>(), take instructions, Terminator.Return(2usize), span)])
        let functions = alloc.vec.from_array([Function(take parameters, DataType.from_scalar(Scalar.I32), take blocks,
            span, InlineHint.Default, false, false, none, none, none, List<OwnedRoot>())])
        let contracts = alloc.vec.from_array([
            CallableSignature(alloc.vec.from_array([DataType.from_scalar(Scalar.I32)]), DataType.from_scalar(Scalar.I32), none, none, false, false, false),
            CallableSignature(alloc.vec.from_array([DataType.from_scalar(Scalar.I32)]), DataType.from_scalar(Scalar.I32),
                present(CopyPayload.Scalar(Scalar.I32)), none, false, false, false)
        ])
        let modules = alloc.vec.from_array([Module(take functions, List<Product?>(), List<Enumeration?>())])
        let failure(error) = capture verify(Program(take modules, none, take contracts, List<StaticArray>(), List<StaticStorage>(), List<nylon_types.ErasedShape>(), take store)) else {
            core.panic.panic("verifier admitted a forged indirect call")
        }
        if (error.violation as u32) != (expected as u32) { core.panic.panic("incorrect indirect call diagnostic") }
    }
}

@test
fn reject_forged_stored_callable_operands(): Unit {
    let span = Span(1, 2, 3)
    let holder = ProductId(0usize, 0usize)
    let other = ProductId(0usize, 1usize)
    let scalar = DataType.from_scalar(Scalar.I32)
    for (operation, expected) in alloc.vec.from_array([
        (Operation.Construct(holder, alloc.vec.from_array([2usize])), Violation.ArgumentType),
        (Operation.LoadField(holder, 0usize, 1usize), Violation.Operand),
        (Operation.IndirectCall(3usize, 0usize, alloc.vec.from_array([2usize, 0usize]), false), Violation.ArgumentType),
        (Operation.IndirectCall(3usize, 0usize, alloc.vec.from_array([4usize, 1usize]), false), Violation.ArgumentType)
    ]) {
        var store = nylon_types.TypeStore.new()
        let holder_tid = store.declare_product(b"Holder".to_vec(), true)
        store.register_native_product(holder, holder_tid)
        let other_tid = store.declare_product(b"Other".to_vec(), true)
        store.register_native_product(other, other_tid)
        let _ = store.register_native_callable(0usize)
        store.intern_native_views()
        let read_byte = store.thin_pointer(nylon_types.ThinPointer(nylon_types.PointerAccess.Read, nylon_types.Pointee.Scalar(Scalar.U8)))
        let mut_byte = store.thin_pointer(nylon_types.ThinPointer(nylon_types.PointerAccess.Mut, nylon_types.Pointee.Scalar(Scalar.U8)))
        let holder_place = store.place(Pointee.Product(holder), PointerAccess.Mut)
        let parameters = alloc.vec.from_array([holder_place, store.place(Pointee.Product(other), PointerAccess.Mut), read_byte, mut_byte])
        let instructions = alloc.vec.from_array([
            Instruction(Operation.Parameter(0usize), span),
            Instruction(Operation.Parameter(1usize), span),
            Instruction(Operation.Parameter(2usize), span),
            Instruction(Operation.LoadField(holder, 0usize, 0usize), span),
            Instruction(Operation.Parameter(3usize), span),
            Instruction(take operation, span),
            Instruction(Operation.Integer(Scalar.I32, 0u128), span)
        ])
        let blocks = alloc.vec.from_array([Block(List<DataType>(), take instructions, Terminator.Return(6usize), span)])
        let functions = alloc.vec.from_array([Function(take parameters, scalar, take blocks,
            span, InlineHint.Default, false, false, none, none, none, List<OwnedRoot>())])
        let products = alloc.vec.from_array([
            present(Product(alloc.vec.from_array([store.callable_data(0usize)]), span, false, none, true, none)),
            present(Product(List<DataType>(), span, false, none, true, none))
        ])
        let modules = alloc.vec.from_array([Module(take functions, take products, List<Enumeration?>())])
        let contracts = alloc.vec.from_array([CallableSignature(
            alloc.vec.from_array([mut_byte, holder_place]), DataType.from_scalar(Scalar.I32), none, none, false, false, false)])
        let failure(error) = capture verify(Program(take modules, none, take contracts, List<StaticArray>(), List<StaticStorage>(), List<nylon_types.ErasedShape>(), take store)) else {
            core.panic.panic("verifier admitted a forged stored callback operand")
        }
        if (error.violation as u32) != (expected as u32) { core.panic.panic("incorrect stored callback diagnostic") }
    }
}

@test
fn reject_invalid_scalar_storage_operands(): Unit {
    let span = Span(1, 2, 3)
    let scalar = DataType.from_scalar(Scalar.I32)
    for operation in alloc.vec.from_array([
        Operation.LocalStorage(scalar, 1usize),
        Operation.LoadStorage(0usize),
        Operation.StoreStorage(3usize, 0usize),
        Operation.StoreStorage(2usize, 1usize),
        Operation.StoreStorage(2usize, 2usize)
    ]) {
        var store = nylon_types.TypeStore.new()
        store.intern_native_views()
        let instructions = alloc.vec.from_array([
            Instruction(Operation.Integer(Scalar.I32, 0u128), span),
            Instruction(Operation.Integer(Scalar.U32, 0u128), span),
            Instruction(Operation.LocalStorage(scalar, 0usize), span),
            Instruction(Operation.StaticAddress(StaticId(0usize)), span),
            Instruction(take operation, span)
        ])
        let blocks = alloc.vec.from_array([Block(List<DataType>(), take instructions, Terminator.Return(0usize), span)])
        let functions = alloc.vec.from_array([Function(List<DataType>(), scalar, take blocks, span, InlineHint.Default, false, false, none, none, none, List<OwnedRoot>())])
        let module_ir = Module(take functions, List<Product?>(), List<Enumeration?>())
        let statics = alloc.vec.from_array([StaticStorage(nylon_types.StaticInitializer.Scalar(Scalar.I32, 0u128), span, List<(Scalar, u128)>())])
        let failure(error) = capture verify(Program(alloc.vec.from_array([take module_ir]), none,
            List<nylon_types.CallableSignature>(), List<StaticArray>(), take statics, List<nylon_types.ErasedShape>(), take store)) else {
            core.panic.panic("verifier admitted invalid scalar storage operands")
        }
        let Violation.Operand = error.violation else { core.panic.panic("incorrect storage operand diagnostic") }
    }
}

@test
fn aggregate_static_unit_fields_must_have_zero_bits(): Unit throws InvalidIr {
    let span = Span(1, 2, 3)
    let id = ProductId(0usize, 0usize)
    for mode in 0usize..3usize {
        var store = nylon_types.TypeStore.new()
        let tid = store.declare_product(b"Flag".to_vec(), true)
        store.register_native_product(id, tid)
        store.define_product(tid, alloc.vec.from_array([
            nylon_types.store.records.TypeField.named(b"completed", TypeId.unit()),
            nylon_types.store.records.TypeField.named(b"enabled", TypeId.bool())
        ]))
        let fields = alloc.vec.from_array([DataType.from_scalar(Scalar.Unit), DataType.from_scalar(Scalar.Bool)])
        let products = alloc.vec.from_array([present(Product(take fields, span, false, none, true, none))])
        let modules = alloc.vec.from_array([Module(List<Function>(), take products, List<Enumeration?>())])
        var values = alloc.vec.from_array([(Scalar.Unit, if mode == 1usize { 1u128 } else { 0u128 })])
        if mode != 2usize { values.push((Scalar.Bool, 1u128)) }
        let statics = alloc.vec.from_array([StaticStorage(nylon_types.StaticInitializer.Aggregate(DataType.Store(tid)), span, take values)])
        let result = capture verify(Program(take modules, none, List<CallableSignature>(), List<StaticArray>(),
            take statics, List<nylon_types.ErasedShape>(), take store))
        if mode == 0usize {
            if let failure(error) = result { throw error }
        } else {
            let failure(error) = result else { panic("verifier admitted invalid aggregate static storage") }
            let Violation.Operand = error.violation else { panic("incorrect aggregate static diagnostic") }
            assert(error.span.begin == span.begin, "aggregate static diagnostic must retain its source")
        }
    }
}

@test
fn reject_forged_atomic_operands(): Unit {
    let span = Span(1, 2, 3)
    for operation in alloc.vec.from_array([
        Operation.LoadStorage(0usize),
        Operation.AtomicLoad(0usize, 1usize),
        Operation.AtomicLoad(1usize, 2usize),
        Operation.AtomicCompareExchange(0usize, 4usize, 3usize, 2usize, 2usize),
        Operation.AtomicCompareExchange(0usize, 3usize, 3usize, 2usize, 1usize)
    ]) {
        var store = nylon_types.TypeStore.new()
        store.intern_native_views()
        let instructions = alloc.vec.from_array([
            Instruction(Operation.StaticAddress(StaticId(0usize)), span),
            Instruction(Operation.Integer(Scalar.I32, 0u128), span),
            Instruction(Operation.AtomicOrder(nylon_types.AtomicOrdering.Acquire), span),
            Instruction(Operation.AtomicLoad(0usize, 2usize), span),
            Instruction(Operation.PointerCast(Scalar.I32, 3usize), span),
            Instruction(take operation, span)
        ])
        let blocks = alloc.vec.from_array([Block(List<DataType>(), take instructions, Terminator.Return(1usize), span)])
        let functions = alloc.vec.from_array([Function(List<DataType>(), DataType.from_scalar(Scalar.I32), take blocks,
            span, InlineHint.Default, false, false, none, none, none, List<OwnedRoot>())])
        let modules = alloc.vec.from_array([Module(take functions, List<Product?>(), List<Enumeration?>())])
        let statics = alloc.vec.from_array([StaticStorage(nylon_types.StaticInitializer.AtomicNull(Scalar.U8), span, List<(Scalar, u128)>())])
        let failure(error) = capture verify(Program(take modules, none, List<CallableSignature>(),
            List<StaticArray>(), take statics, List<nylon_types.ErasedShape>(), take store)) else { panic("verifier admitted invalid atomic storage operands") }
        let Violation.Operand = error.violation else { panic("incorrect atomic storage operand diagnostic") }
    }
}

@test
fn construct_address_only_product_storage(): Unit {
    let span = Span(1, 2, 3)
    let construction = Span(1, 4, 5)
    let id = ProductId(0usize, 0usize)
    let array = ScalarArray(Scalar.U8, 2usize)
    let scalar = DataType.from_scalar(Scalar.U8)
    for mode in [0u8, 1u8, 2u8] {
        var store = nylon_types.TypeStore.new()
        let tid = store.declare_product(b"S".to_vec(), true)
        store.register_native_product(id, tid)
        let arr_dt = store.array_data(array)
        store.intern_native_views()
        let fields = alloc.vec.from_array([arr_dt, scalar])
        let products = alloc.vec.from_array([present(Product(take fields, span, false, none, false, none))])
        var operands = alloc.vec.from_array([1usize])
        if mode != 1u8 { operands.push(if mode == 2u8 { 1usize } else { 0usize }) }
        let instructions = alloc.vec.from_array([
            Instruction(Operation.Integer(Scalar.U8, 42u128), span),
            Instruction(Operation.RepeatArray(array, 0usize), span),
            Instruction(Operation.ConstructStorage(id, take operands), construction),
            Instruction(Operation.ProjectStorage(id, 0usize, 2usize), span),
            Instruction(Operation.Integer(Scalar.Usize, 1u128), span),
            Instruction(Operation.IndexArray(array, 3usize, 4usize, Scalar.Usize), span),
            Instruction(Operation.LoadStorage(5usize), span)
        ])
        let blocks = alloc.vec.from_array([Block(List<DataType>(), take instructions, Terminator.Return(6usize), span)])
        let functions = alloc.vec.from_array([Function(List<DataType>(), scalar, take blocks,
            span, InlineHint.Default, false, false, none, none, none, List<OwnedRoot>())])
        let program = Program(alloc.vec.from_array([Module(take functions, take products, List<Enumeration?>())]),
            none, List<CallableSignature>(), List<StaticArray>(), List<StaticStorage>(), List<nylon_types.ErasedShape>(), take store)
        if mode == 0u8 {
            let _ = (capture verify(take program)).or_panic()
        } else {
            let failure(error) = capture verify(take program) else { panic("accepted incomplete product storage") }
            match (mode, error.violation) {
                (1u8, Violation.ArgumentCount) | (2u8, Violation.ArgumentType) => {},
                _ => panic("incorrect product storage diagnostic")
            }
            assert(error.span.begin == construction.begin, "wrong product storage rejection span")
        }
    }
}

@test
fn result_fields_must_be_initialized_on_every_path(): Unit {
    let span = Span(1, 0, 1)
    let reading = Span(1, 3, 5)
    let finishing = Span(1, 6, 8)
    let id = ProductId(0usize, 0usize)
    let array = ScalarArray(Scalar.U8, 2usize)
    for read_first in [true, false] {
        var store = nylon_types.TypeStore.new()
        let tid = store.declare_product(b"S".to_vec(), true)
        store.register_native_product(id, tid)
        let arr_dt = store.array_data(array)
        store.intern_native_views()
        let fields = alloc.vec.from_array([arr_dt])
        let products = alloc.vec.from_array([present(Product(take fields, span, false, none, true, none))])
        let entry = Block(List<DataType>(), alloc.vec.from_array([Instruction(Operation.Parameter(0usize), span)]),
            Terminator.Branch(0usize, Edge(1usize, List<usize>()), Edge(2usize, List<usize>())), span)
        let written = Block(List<DataType>(), alloc.vec.from_array([
            Instruction(Operation.Integer(Scalar.U8, 1u128), span),
            Instruction(Operation.RepeatArray(array, 0usize), span),
            Instruction(Operation.InitializeResultField(id, 0usize, 1usize), span)
        ]), Terminator.Jump(Edge(2usize, List<usize>())), span)
        var ending = List<Instruction>()
        if read_first { ending.push(Instruction(Operation.ReadResultField(id, 0usize), reading)) }
        ending.push(Instruction(Operation.FinishResult, finishing))
        let returned = ending.len() - 1usize
        let joined = Block(List<DataType>(), take ending, Terminator.Return(returned), span)
        let blocks = alloc.vec.from_array([take entry, take written, take joined])
        let functions = alloc.vec.from_array([Function(alloc.vec.from_array([DataType.from_scalar(Scalar.Bool)]),
            store.place(Pointee.Product(id), PointerAccess.Mut), take blocks, span, InlineHint.Default, false, false, none, none, none, List<OwnedRoot>())])
        let program = Program(alloc.vec.from_array([Module(take functions, take products, List<Enumeration?>())]),
            none, List<CallableSignature>(), List<StaticArray>(), List<StaticStorage>(), List<nylon_types.ErasedShape>(), take store)
        let failure(error) = capture verify(take program) else { panic("accepted a path that skipped initialization") }
        let Violation.UninitializedResult = error.violation else { panic("wrong uninitialized result diagnostic") }
        assert(error.span.begin == (if read_first { reading.begin } else { finishing.begin }),
            "expected the first use of the uninitialized result field to be rejected")
    }
}

@test
fn constructed_storage_result_cannot_alias_parameter(): Unit {
    let span = Span(1, 0, 1)
    let ending = Span(1, 3, 5)
    let id = ProductId(0usize, 0usize)
    var store = nylon_types.TypeStore.new()
    let tid = store.declare_product(b"S".to_vec(), true)
    store.register_native_product(id, tid)
    let arr_dt = store.array_data(ScalarArray(Scalar.U8, 2usize))
    store.intern_native_views()
    let place = store.place(Pointee.Product(id), PointerAccess.Mut)
    let fields = alloc.vec.from_array([arr_dt])
    let products = alloc.vec.from_array([present(Product(take fields, span, false, none, true, none))])
    let instructions = alloc.vec.from_array([Instruction(Operation.Parameter(0usize), span)])
    let blocks = alloc.vec.from_array([Block(List<DataType>(), take instructions, Terminator.Return(0usize), ending)])
    let functions = alloc.vec.from_array([Function(alloc.vec.from_array([place]), place, take blocks,
        span, InlineHint.Default, false, false, none, none, none, List<OwnedRoot>())])
    let program = Program(alloc.vec.from_array([Module(take functions, take products, List<Enumeration?>())]),
        none, List<CallableSignature>(), List<StaticArray>(), List<StaticStorage>(), List<nylon_types.ErasedShape>(), take store)
    let failure(error) = capture verify(take program) else { panic("a constructed result aliases an input") }
    let Violation.Return = error.violation else { panic("wrong construction return diagnostic") }
    assert(error.span.begin == ending.begin, "expected the aliasing return to be rejected")
}

@test
fn verify_whole_value_of_array_bearing_product_with_borrowed_storage(): Unit throws InvalidIr {
    let span = Span(1, 2, 3)
    let inner = ProductId(0usize, 0usize)
    let outer = ProductId(0usize, 1usize)
    let scalar = DataType.from_scalar(Scalar.I32)
    for load in [false, true] {
        var store = nylon_types.TypeStore.new()
        let inner_tid = store.declare_product(b"Inner".to_vec(), true)
        store.register_native_product(inner, inner_tid)
        let outer_tid = store.declare_product(b"Outer".to_vec(), true)
        store.register_native_product(outer, outer_tid)
        let arr_dt = store.array_data(ScalarArray(Scalar.U8, 8usize))
        store.intern_native_views()
        let fields = alloc.vec.from_array([arr_dt, store.text_data(SliceBacking.Anonymous)])
        let products = alloc.vec.from_array([
            present(Product(take fields, span, false, none, true, none)),
            present(Product(alloc.vec.from_array([store.product_data(inner)]), span, false, none, true, none))
        ])
        let parameter = if load { store.place(Pointee.Product(outer), PointerAccess.Read) } else { store.product_data(outer) }
        var instructions = alloc.vec.from_array([
            Instruction(Operation.Integer(Scalar.I32, 0u128), span),
            Instruction(Operation.Parameter(0usize), span)
        ])
        if load { instructions.push(Instruction(Operation.LoadStorage(1usize), span)) }
        let blocks = alloc.vec.from_array([Block(List<DataType>(), take instructions, Terminator.Return(0usize), span)])
        let functions = alloc.vec.from_array([Function(alloc.vec.from_array([parameter]), scalar, take blocks,
            span, InlineHint.Default, false, false, none, none, none, List<OwnedRoot>())])
        let modules = alloc.vec.from_array([Module(take functions, take products, List<Enumeration?>())])
        let _ = try verify(Program(take modules, none, List<CallableSignature>(), List<StaticArray>(), List<StaticStorage>(), List<nylon_types.ErasedShape>(), take store))
    }
}

@test
fn reject_wrong_nominal_product_storage(): Unit {
    let span = Span(1, 2, 3)
    let first = ProductId(0usize, 0usize)
    let second = ProductId(0usize, 1usize)
    for operation in alloc.vec.from_array([
        Operation.ProjectStorage(second, 0usize, 2usize),
        Operation.StoreStorage(2usize, 1usize)
    ]) {
        var store = nylon_types.TypeStore.new()
        let first_tid = store.declare_product(b"First".to_vec(), true)
        store.register_native_product(first, first_tid)
        let second_tid = store.declare_product(b"Second".to_vec(), true)
        store.register_native_product(second, second_tid)
        store.intern_native_views()
        let first_value = store.product_data(first)
        let second_value = store.product_data(second)
        let fields = DataType.from_scalar(Scalar.I32)
        let products = alloc.vec.from_array([
            present(Product(alloc.vec.from_array([fields]), span, false, none, true, none)),
            present(Product(alloc.vec.from_array([fields]), span, false, none, true, none))
        ])
        let instructions = alloc.vec.from_array([
            Instruction(Operation.Parameter(0usize), span),
            Instruction(Operation.Parameter(1usize), span),
            Instruction(Operation.LocalStorage(first_value, 0usize), span),
            Instruction(take operation, span),
            Instruction(Operation.Unit, span)
        ])
        let blocks = alloc.vec.from_array([Block(List<DataType>(), take instructions, Terminator.Return(4usize), span)])
        let functions = alloc.vec.from_array([
            Function(alloc.vec.from_array([first_value, second_value]), DataType.from_scalar(Scalar.Unit),
                take blocks, span, InlineHint.Default, false, false, none, none, none, List<OwnedRoot>())
        ])
        let failure(error) = capture verify(Program(alloc.vec.from_array([
            Module(take functions, take products, List<Enumeration?>())
        ]), none, List<nylon_types.CallableSignature>(), List<StaticArray>(), List<StaticStorage>(), List<nylon_types.ErasedShape>(), take store)) else { core.panic.panic("verifier admitted a different nominal product") }
        let Violation.Operand = error.violation else { core.panic.panic("incorrect product storage diagnostic") }
    }
}

@test
fn reject_write_through_read_projection(): Unit {
    let span = Span(1, 2, 3)
    let product = ProductId(0usize, 0usize)
    let scalar = DataType.from_scalar(Scalar.I32)
    var store = nylon_types.TypeStore.new()
    let tid = store.declare_product(b"P".to_vec(), true)
    store.register_native_product(product, tid)
    store.intern_native_views()
    let products = alloc.vec.from_array([present(Product(alloc.vec.from_array([scalar]), span, false, none, true, none))])
    let instructions = alloc.vec.from_array([
        Instruction(Operation.Parameter(0usize), span),
        Instruction(Operation.ProjectStorage(product, 0usize, 0usize), span),
        Instruction(Operation.LoadStorage(1usize), span),
        Instruction(Operation.StoreStorage(1usize, 2usize), span)
    ])
    let blocks = alloc.vec.from_array([Block(List<DataType>(), take instructions, Terminator.Return(2usize), span)])
    let functions = alloc.vec.from_array([
        Function(alloc.vec.from_array([store.place(Pointee.Product(product), PointerAccess.Read)]), scalar, take blocks,
            span, InlineHint.Default, false, false, none, none, none, List<OwnedRoot>())
    ])
    let module_ir = Module(take functions, take products, List<Enumeration?>())
    let failure(error) = capture verify(Program(alloc.vec.from_array([take module_ir]), none, List<nylon_types.CallableSignature>(), List<StaticArray>(), List<StaticStorage>(), List<nylon_types.ErasedShape>(), take store)) else {
        core.panic.panic("verifier admitted a write through a read projection")
    }
    let Violation.Operand = error.violation else { core.panic.panic("incorrect storage operand diagnostic") }
}

@test
fn verify_returned_scalar_storage_source(): Unit throws InvalidIr {
    let span = Span(1, 2, 3)
    let scalar = DataType.from_scalar(Scalar.I32)
    for (value, accepted) in [(0usize, true), (1usize, false), (3usize, false)] {
        var store = nylon_types.TypeStore.new()
        store.intern_native_views()
        let place = store.place(Pointee.Scalar(Scalar.I32), PointerAccess.Mut)
        let instructions = alloc.vec.from_array([
            Instruction(Operation.Parameter(0usize), span),
            Instruction(Operation.Parameter(1usize), span),
            Instruction(Operation.Integer(Scalar.I32, 0u128), span),
            Instruction(Operation.LocalStorage(scalar, 2usize), span)
        ])
        let blocks = alloc.vec.from_array([Block(List<DataType>(), take instructions, Terminator.Return(value), span)])
        let functions = alloc.vec.from_array([
            Function(alloc.vec.from_array([place, place]), place, take blocks, span, InlineHint.Default,
                false, false, none, none, present(0usize), List<OwnedRoot>())
        ])
        let module_ir = Module(take functions, List<Product?>(), List<Enumeration?>())
        let result = capture verify(Program(alloc.vec.from_array([take module_ir]), none, List<CallableSignature>(), List<StaticArray>(), List<StaticStorage>(), List<nylon_types.ErasedShape>(), take store))
        match take result {
            success(_) => assert(accepted, "verifier admitted a scalar place from the wrong source"),
            failure(error) => {
                if accepted { throw error }
                let Violation.Return = error.violation else { core.panic.panic("incorrect storage return diagnostic") }
            }
        }
    }
}

@test
fn reject_read_result_from_other_parameter(): Unit {
    let span = Span(1, 2, 3)
    let product = ProductId(0usize, 0usize)
    var store = nylon_types.TypeStore.new()
    let tid = store.declare_product(b"P".to_vec(), true)
    store.register_native_product(product, tid)
    store.intern_native_views()
    let place = store.place(Pointee.Product(product), PointerAccess.Read)
    let products = alloc.vec.from_array([present(Product(alloc.vec.from_array([DataType.from_scalar(Scalar.I32)]), span, false, none, true, none))])
    let instructions = alloc.vec.from_array([Instruction(Operation.Parameter(1usize), span)])
    let blocks = alloc.vec.from_array([Block(List<DataType>(), take instructions, Terminator.Return(0usize), span)])
    let functions = alloc.vec.from_array([
        Function(alloc.vec.from_array([place, place]), place, take blocks, span, InlineHint.Default, false, false, none, none, none, List<OwnedRoot>())
    ])
    let module_ir = Module(take functions, take products, List<Enumeration?>())
    let failure(error) = capture verify(Program(alloc.vec.from_array([take module_ir]), none, List<nylon_types.CallableSignature>(), List<StaticArray>(), List<StaticStorage>(), List<nylon_types.ErasedShape>(), take store)) else {
        core.panic.panic("verifier admitted a read place from the wrong parameter")
    }
    let Violation.Return = error.violation else { core.panic.panic("incorrect storage return diagnostic") }
}

@test
fn reject_forward_value(): Unit {
    let span = Span(1, 2, 3)
    var instructions = List<Instruction>()
    instructions.push(Instruction(Operation.Arithmetic(Arithmetic.Add, Scalar.I32, 1, 1), span))
    instructions.push(Instruction(Operation.Integer(Scalar.I32, 2), span))
    var blocks = List<Block>()
    blocks.push(Block(List<DataType>(), take instructions, Terminator.Return(0), span))
    var functions = List<Function>()
    functions.push(Function(List<DataType>(), DataType.from_scalar(Scalar.I32), take blocks, span, InlineHint.Default, false, false, none, none, none, List<OwnedRoot>()))
    var modules = List<Module>()
    modules.push(Module(take functions, List<Product?>(), List<Enumeration?>()))
    let failure(error) = capture verify(Program(take modules, none, List<nylon_types.CallableSignature>(), List<StaticArray>(), List<StaticStorage>(), List<nylon_types.ErasedShape>(), nylon_types.TypeStore.new())) else {
        core.panic.panic("verifier admitted an instruction using a future value")
    }
    let Violation.Operand = error.violation else { core.panic.panic("incorrect IR rejection reason") }
    assert(error.span.source == 1 && error.span.begin == 2,
        "invalid operand lost its reason or source position")
}

@test
fn global_callable_and_missing_entry_have_no_source(): Unit {
    let contracts = alloc.vec.from_array([CallableSignature(List<DataType>(), DataType.from_scalar(Scalar.Never),
        none, none, false, false, false)])
    let failure(contract) = capture verify(Program(List<Module>(), none, take contracts, List<StaticArray>(),
        List<StaticStorage>(), List<nylon_types.ErasedShape>(), nylon_types.TypeStore.new())) else {
        panic("verifier admitted a Never callable result")
    }
    assert(contract.violation as u32 == Violation.CallTarget as u32 && !contract.span.has_source(),
        "global callable failure must not point at source zero")
    let failure(entry) = capture verify(Program(List<Module>(), present(FunctionId(0usize, 0usize)), List<CallableSignature>(),
        List<StaticArray>(), List<StaticStorage>(), List<nylon_types.ErasedShape>(), nylon_types.TypeStore.new())) else {
        panic("verifier admitted a missing entry")
    }
    assert(entry.violation as u32 == Violation.Entry as u32 && !entry.span.has_source(),
        "missing entry must not point at source zero")
}

@test
fn reject_forged_byte_tail_operations(): Unit {
    let span = Span(1, 2, 3)
    let first = ProductId(0usize, 0usize)
    let second = ProductId(0usize, 1usize)
    for fault in 0u32..5u32 {
        var store = nylon_types.TypeStore.new()
        let first_tid = store.declare_product(b"First".to_vec(), true)
        store.register_native_product(first, first_tid)
        let second_tid = store.declare_product(b"Second".to_vec(), true)
        store.register_native_product(second, second_tid)
        store.intern_native_views()
        let view = store.read_byte_product(first)
        let products = alloc.vec.from_array([
            present(Product(List<DataType>(), span, true, none, true, none)), present(Product(List<DataType>(), span, true, none, true, none))
        ])
        var instructions = List<Instruction>()
        let (parameter, result, returned) = match fault {
            0u32 => {
                instructions.push(Instruction(Operation.Parameter(0usize), span))
                instructions.push(Instruction(Operation.ProjectByteTail(second, 0usize), span))
                instructions.push(Instruction(Operation.SliceLength(1usize), span))
                (view, DataType.from_scalar(Scalar.Usize), 2usize)
            },
            1u32 => {
                instructions.push(Instruction(Operation.Parameter(1usize), span))
                (view, view, 0usize)
            },
            2u32 => {
                instructions.push(Instruction(Operation.Parameter(0usize), span))
                (store.product_data(first), store.product_data(first), 0usize)
            },
            _ => {
                instructions.push(Instruction(Operation.Parameter(1usize), span))
                instructions.push(Instruction(Operation.ByteFromRef(0usize), span))
                instructions.push(Instruction(Operation.ByteTransmute(first, 1usize), span))
                instructions.push(Instruction(Operation.ByteReborrow(if fault == 3u32 { second } else { first }, 2usize), span))
                (store.tracked_slice(SliceElement.Byte, SliceBacking.Anonymous), view, 3usize)
            }
        }
        let blocks = alloc.vec.from_array([Block(List<DataType>(), take instructions, Terminator.Return(returned), span)])
        let functions = alloc.vec.from_array([
            Function(alloc.vec.from_array([parameter, parameter]), result, take blocks, span, InlineHint.Default, false, false, none, none,
                if fault >= 3u32 { present(0usize) } else { none }, List<OwnedRoot>())
        ])
        let module_ir = Module(take functions, take products, List<Enumeration?>())
        let failure(error) = capture verify(Program(alloc.vec.from_array([take module_ir]), none, List<nylon_types.CallableSignature>(), List<StaticArray>(), List<StaticStorage>(), List<nylon_types.ErasedShape>(), take store)) else {
            core.panic.panic("verifier admitted an invalid byte-tail operation")
        }
        let expected = match fault { 0u32 | 3u32 => Violation.Operand, 1u32 | 4u32 => Violation.Return, _ => Violation.Product }
        assert((error.violation as u32) == (expected as u32), "incorrect byte-tail diagnostic")
    }
}

@test
fn reject_byte_tail_forwarded_from_another_receiver(): Unit {
    let span = Span(1, 2, 3)
    let id = ProductId(0usize, 0usize)
    for fault in 0usize..3usize {
        var store = nylon_types.TypeStore.new()
        let tid = store.declare_product(b"B".to_vec(), true)
        store.register_native_product(id, tid)
        store.intern_native_views()
        let view = store.read_byte_product(id)
        let anon_bytes = store.tracked_slice(SliceElement.Byte, SliceBacking.Anonymous)
        let instructions = alloc.vec.from_array([
            Instruction(Operation.Parameter(if fault == 1usize { 1usize } else { 0usize }), span),
            Instruction(Operation.Parameter(1usize), span),
            Instruction(Operation.Call(FunctionId(0usize, 1usize), alloc.vec.from_array([0usize, 1usize])), span),
            Instruction(Operation.Call(FunctionId(0usize, 2usize), alloc.vec.from_array([2usize])), span)
        ])
        let project = alloc.vec.from_array([
            Instruction(Operation.Parameter(if fault == 2usize { 1usize } else { 0usize }), span),
            Instruction(Operation.ProjectByteTail(id, 0usize), span)
        ])
        let wrap = alloc.vec.from_array([
            Instruction(Operation.Parameter(0usize), span),
            Instruction(Operation.ByteFromRef(0usize), span),
            Instruction(Operation.ByteTransmute(id, 1usize), span),
            Instruction(Operation.ByteReborrow(id, 2usize), span)
        ])
        let functions = alloc.vec.from_array([
            Function(alloc.vec.from_array([view, view]), view,
                alloc.vec.from_array([Block(List<DataType>(), take instructions, Terminator.Return(3usize), span)]),
                span, InlineHint.Default, false, false, none, none, none, List<OwnedRoot>()),
            Function(alloc.vec.from_array([view, view]), anon_bytes,
                alloc.vec.from_array([Block(List<DataType>(), take project, Terminator.Return(1usize), span)]),
                span, InlineHint.Default, false, false, none, none, none, List<OwnedRoot>()),
            Function(alloc.vec.from_array([anon_bytes]), view,
                alloc.vec.from_array([Block(List<DataType>(), take wrap, Terminator.Return(3usize), span)]),
                span, InlineHint.Default, false, false, none, none, present(0usize), List<OwnedRoot>())
        ])
        let module_ir = Module(take functions, alloc.vec.from_array([present(Product(List<DataType>(), span, true, none, true, none))]), List<Enumeration?>())
        let outcome = take capture verify(Program(alloc.vec.from_array([take module_ir]), none, List<nylon_types.CallableSignature>(), List<StaticArray>(), List<StaticStorage>(), List<nylon_types.ErasedShape>(), take store))
        if fault == 0usize {
            let success(_) = take outcome else { core.panic.panic("verifier rejected a receiver-derived byte-tail view") }
        } else {
            let failure(error) = take outcome else { core.panic.panic("verifier admitted a different receiver") }
            assert((error.violation as u32) == (Violation.Return as u32), "incorrect receiver provenance diagnostic")
        }
    }
}

@test
fn reject_cross_block_argument_type(): Unit {
    let span = Span(1, 2, 3)
    var start = List<Instruction>()
    start.push(Instruction(Operation.Boolean(true), span))
    var blocks = List<Block>()
    blocks.push(Block(List<DataType>(), take start, Terminator.Jump(Edge(1, alloc.vec.from_array([0usize]))), span))
    blocks.push(Block(alloc.vec.from_array([DataType.from_scalar(Scalar.I32)]), List<Instruction>(), Terminator.Return(0), span))
    var functions = List<Function>()
    functions.push(Function(List<DataType>(), DataType.from_scalar(Scalar.I32), take blocks, span, InlineHint.Default, false, false, none, none, none, List<OwnedRoot>()))
    var modules = List<Module>()
    modules.push(Module(take functions, List<Product?>(), List<Enumeration?>()))
    let failure(error) = capture verify(Program(take modules, none, List<nylon_types.CallableSignature>(), List<StaticArray>(), List<StaticStorage>(), List<nylon_types.ErasedShape>(), nylon_types.TypeStore.new())) else {
        core.panic.panic("verifier admitted a bool on an i32 block parameter edge")
    }
    let Violation.EdgeArguments = error.violation else { core.panic.panic("incorrect edge diagnostic") }
}

@test
fn reject_static_promotion_of_borrowed_subslice(): Unit {
    let span = Span(1, 2, 3)
    var store = nylon_types.TypeStore.new()
    store.intern_native_views()
    let static_bytes = store.tracked_slice(SliceElement.Byte, SliceBacking.Static)
    let anon_bytes = store.tracked_slice(SliceElement.Byte, SliceBacking.Anonymous)
    let instructions = alloc.vec.from_array([
        Instruction(Operation.Parameter(0usize), span),
        Instruction(Operation.Integer(Scalar.Usize, 0u128), span),
        Instruction(Operation.SliceRange(0usize, 1usize, none, false, DataType.from_scalar(Scalar.U8)), span)
    ])
    let blocks = alloc.vec.from_array([
        Block(List<DataType>(), take instructions, Terminator.Jump(Edge(1usize, alloc.vec.from_array([2usize]))), span),
        Block(alloc.vec.from_array([static_bytes]), List<Instruction>(), Terminator.Return(0usize), span)
    ])
    let functions = alloc.vec.from_array([
        Function(alloc.vec.from_array([anon_bytes]), static_bytes, take blocks,
            span, InlineHint.Default, false, false, none, none, none, List<OwnedRoot>())
    ])
    let module_ir = Module(take functions, List<Product?>(), List<Enumeration?>())
    let failure(error) = capture verify(Program(alloc.vec.from_array([take module_ir]), none, List<nylon_types.CallableSignature>(), List<StaticArray>(), List<StaticStorage>(), List<nylon_types.ErasedShape>(), take store)) else {
        core.panic.panic("verifier promoted borrowed byte storage to static backing")
    }
    let Violation.EdgeArguments = error.violation else { core.panic.panic("incorrect borrowed byte escape diagnostic") }
}

@test
fn reject_region_product_escape(): Unit {
    let span = Span(1, 2, 3)
    let id = ProductId(0usize, 0usize)
    for (operand, backing) in [(0usize, SliceBacking.Parameter(0usize)),
        (1usize, SliceBacking.Parameter(0usize)), (0usize, SliceBacking.Static)] {
        var store = nylon_types.TypeStore.new()
        let tid = store.declare_product(b"R".to_vec(), true)
        store.register_native_product(id, tid)
        store.intern_native_views()
        let anon_bytes = store.tracked_slice(SliceElement.Byte, SliceBacking.Anonymous)
        let _ = store.region_product(id, SliceBacking.Anonymous)
        let _ = store.region_product(id, SliceBacking.Parameter(0usize))
        let parameters = alloc.vec.from_array([
            store.tracked_slice(SliceElement.Byte, SliceBacking.Parameter(0usize)),
            store.tracked_slice(SliceElement.Byte, SliceBacking.Parameter(1usize))
        ])
        let ops = alloc.vec.from_array([
            Instruction(Operation.Parameter(0usize), span),
            Instruction(Operation.Parameter(operand), span),
            Instruction(Operation.Construct(id, alloc.vec.from_array([0usize, 1usize])), span)
        ])
        let blocks = alloc.vec.from_array([Block(List<DataType>(), take ops, Terminator.Return(2usize), span)])
        let function = Function(take parameters, store.region_product(id, backing), take blocks,
            span, InlineHint.Default, false, false, none, none, none, List<OwnedRoot>())
        let products = alloc.vec.from_array([
            present(Product(alloc.vec.from_array([anon_bytes, anon_bytes]),
                span, false, present(0usize), true, none))
        ])
        let module_ir = Module(alloc.vec.from_array([take function]), take products, List<Enumeration?>())
        let verdict = capture verify(Program(alloc.vec.from_array([take module_ir]), none, List<CallableSignature>(), List<StaticArray>(), List<StaticStorage>(), List<nylon_types.ErasedShape>(), take store))
        if operand == 0usize, let SliceBacking.Parameter(_) = backing {
            let _ = verdict.or_panic();
        } else {
            let failure(error) = take verdict else { core.panic.panic("verifier admitted a borrowed product escape") }
            let Violation.Return = error.violation else { core.panic.panic("incorrect borrowed product escape diagnostic") }
        }
    }
}

@test
fn reject_reusing_consumed_scoped_descriptor(): Unit {
    let span = Span(1, 2, 3)
    let field = ProductId(0usize, 0usize)
    let descriptor = ProductId(0usize, 1usize)
    let scalar = DataType.from_scalar(Scalar.I32)
    var store = nylon_types.TypeStore.new()
    let field_tid = store.declare_product(b"Field".to_vec(), true)
    store.register_native_product(field, field_tid)
    let desc_tid = store.declare_product(b"Desc".to_vec(), true)
    store.register_native_product(descriptor, desc_tid)
    store.intern_native_views()
    let _ = store.tracked_slice(SliceElement.Product(field), SliceBacking.Temporary(7u32))
    let products = alloc.vec.from_array([
        present(Product(alloc.vec.from_array([scalar]), span, false, none, true, none)),
        present(Product(alloc.vec.from_array([store.tracked_slice(SliceElement.Product(field), SliceBacking.Anonymous)]), span, false, present(0usize), true, none))
    ])
    let source = SliceBacking.Parameter(0usize)
    let descriptor_type = store.region_product(descriptor, source)
    let construct = alloc.vec.from_array([
        Instruction(Operation.Parameter(0usize), span),
        Instruction(Operation.Construct(descriptor, alloc.vec.from_array([0usize])), span)
    ])
    let build = Function(alloc.vec.from_array([store.tracked_slice(SliceElement.Product(field), source)]),
        descriptor_type, alloc.vec.from_array([Block(List<DataType>(), take construct, Terminator.Return(1usize), span)]),
        span, InlineHint.Default, false, false, none, none, none, List<OwnedRoot>())
    let render_ops = alloc.vec.from_array([Instruction(Operation.Integer(Scalar.I32, 42u128), span)])
    let render = Function(alloc.vec.from_array([descriptor_type]), scalar,
        alloc.vec.from_array([Block(List<DataType>(), take render_ops, Terminator.Return(0usize), span)]),
        span, InlineHint.Default, false, false, none, none, none, List<OwnedRoot>())
    let operations = alloc.vec.from_array([
        Instruction(Operation.Integer(Scalar.I32, 1u128), span),
        Instruction(Operation.Construct(field, alloc.vec.from_array([0usize])), span),
        Instruction(Operation.StackSlice(7u32, field, alloc.vec.from_array([1usize])), span),
        Instruction(Operation.Call(FunctionId(0usize, 1usize), alloc.vec.from_array([2usize])), span),
        Instruction(Operation.Call(FunctionId(0usize, 2usize), alloc.vec.from_array([3usize])), span),
        Instruction(Operation.Call(FunctionId(0usize, 2usize), alloc.vec.from_array([3usize])), span)
    ])
    let caller = Function(List<DataType>(), scalar,
        alloc.vec.from_array([Block(List<DataType>(), take operations, Terminator.Return(5usize), span)]),
        span, InlineHint.Default, false, false, none, none, none, List<OwnedRoot>())
    let module_ir = Module(alloc.vec.from_array([take caller, take build, take render]), take products, List<Enumeration?>())
    let failure(error) = capture verify(Program(alloc.vec.from_array([take module_ir]), none, List<CallableSignature>(), List<StaticArray>(), List<StaticStorage>(), List<nylon_types.ErasedShape>(), take store)) else {
        core.panic.panic("verifier admitted reuse after the consuming call")
    }
    let Violation.ArgumentType = error.violation else { core.panic.panic("incorrect array-backed descriptor diagnostic") }
}

@test
fn reject_forged_or_reused_fixed_byte_view(): Unit {
    let span = Span(1, 2, 3)
    let scalar = DataType.from_scalar(Scalar.I32)
    for mode in [0u8, 1u8, 2u8] {
        var store = nylon_types.TypeStore.new()
        store.intern_native_views()
        let _ = store.backing_byte_view(SliceBacking.Temporary(7u32), false)
        let callee = Function(alloc.vec.from_array([store.tracked_slice(SliceElement.Byte, SliceBacking.Anonymous)]), scalar,
            alloc.vec.from_array([Block(List<DataType>(), alloc.vec.from_array([
                Instruction(Operation.Integer(Scalar.I32, 42u128), span)
            ]), Terminator.Return(0usize), span)]),
            span, InlineHint.Default, false, false, none, none, none, List<OwnedRoot>())
        let target = FunctionId(0usize, 1usize)
        let code = alloc.vec.from_array([
            Instruction(Operation.Parameter(0usize), span),
            Instruction(Operation.ByteArrayView(7u32, if mode == 0u8 { 3usize } else { 2usize }, 0usize, false, none), span),
            Instruction(Operation.Integer(Scalar.Usize, 1u128), span),
            Instruction(Operation.SliceRange(1usize, 2usize, none, false, DataType.from_scalar(Scalar.U8)), span),
            Instruction(Operation.Call(target, alloc.vec.from_array([if mode == 1u8 { 1usize } else { 3usize }])), span),
            Instruction(Operation.Call(target, alloc.vec.from_array([3usize])), span)
        ])
        let caller = Function(alloc.vec.from_array([store.place(Pointee.Array(ScalarArray(Scalar.U8, 2usize)), PointerAccess.Read)]), scalar,
            alloc.vec.from_array([Block(List<DataType>(), take code, Terminator.Return(5usize), span)]),
            span, InlineHint.Default, false, false, none, none, none, List<OwnedRoot>())
        let module_ir = Module(alloc.vec.from_array([take caller, take callee]), List<Product?>(), List<Enumeration?>())
        let failure(error) = capture verify(Program(alloc.vec.from_array([take module_ir]), none, List<CallableSignature>(), List<StaticArray>(), List<StaticStorage>(), List<nylon_types.ErasedShape>(), take store)) else {
            core.panic.panic("verifier admitted a forged extent or reuse of a consumed byte view")
        }
        match (mode, error.violation) {
            (0u8, Violation.Operand) | (1u8, Violation.ArgumentType) | (2u8, Violation.ArgumentType) => {},
            _ => core.panic.panic("incorrect fixed byte view diagnostic")
        }
    }
}

@test
fn reject_forged_exclusive_byte_range_and_reuse(): Unit {
    let span = Span(1, 2, 3)
    let invalid = Span(1, 4, 5)
    let scalar = DataType.from_scalar(Scalar.I32)
    let array = ScalarArray(Scalar.U8, 2usize)
    let target = FunctionId(0usize, 1usize)
    for (readonly, reused) in [(true, 4usize), (false, 1usize), (false, 4usize)] {
        var store = nylon_types.TypeStore.new()
        let _ = store.array_data(array)
        store.intern_native_views()
        let _ = store.mutable_bytes(SliceBacking.Temporary(7u32))
        let bytes = store.mutable_bytes(SliceBacking.Anonymous)
        let callee = Function(alloc.vec.from_array([bytes]), scalar,
            alloc.vec.from_array([Block(List<DataType>(), alloc.vec.from_array([
                Instruction(Operation.Integer(Scalar.I32, 42u128), span)
            ]), Terminator.Return(0usize), span)]),
            span, InlineHint.Default, false, false, none, none, none, List<OwnedRoot>())
        let caller = Function(alloc.vec.from_array([if readonly { store.place(Pointee.Array(array), PointerAccess.Read) } else { store.place(Pointee.Array(array), PointerAccess.Mut) }]),
            scalar, alloc.vec.from_array([Block(List<DataType>(), alloc.vec.from_array([
                Instruction(Operation.Parameter(0usize), span),
                Instruction(Operation.ByteArrayView(7u32, 2usize, 0usize, true, none), if readonly { invalid } else { span }),
                Instruction(Operation.Integer(Scalar.Usize, 0u128), span),
                Instruction(Operation.Integer(Scalar.Usize, 1u128), span),
                Instruction(Operation.SliceRange(1usize, 2usize, present(3usize), false, DataType.from_scalar(Scalar.U8)), span),
                Instruction(Operation.Call(target, alloc.vec.from_array([reused])), if reused == 1usize { invalid } else { span }),
                Instruction(Operation.Call(target, alloc.vec.from_array([4usize])), invalid)
            ]), Terminator.Return(6usize), span)]),
            span, InlineHint.Default, false, false, none, none, none, List<OwnedRoot>())
        let module_ir = Module(alloc.vec.from_array([take caller, take callee]), List<Product?>(), List<Enumeration?>())
        let failure(error) = capture verify(Program(alloc.vec.from_array([take module_ir]), none, List<CallableSignature>(), List<StaticArray>(), List<StaticStorage>(), List<nylon_types.ErasedShape>(), take store)) else {
            core.panic.panic("verifier admitted forged or reused exclusive byte range")
        }
        match (readonly, error.violation) {
            (true, Violation.Operand) | (false, Violation.ArgumentType) => {},
            _ => core.panic.panic("incorrect exclusive byte range diagnostic")
        }
        assert(error.span.begin == invalid.begin, "wrong rejected byte range instruction")
    }
}

@test
fn reject_exclusive_byte_descriptor_with_wrong_nominal_type(): Unit {
    let span = Span(1, 2, 3)
    let wrong = Span(1, 4, 5)
    let integer = DataType.from_scalar(Scalar.I32)
    let first = ProductId(0usize, 0usize)
    let second = ProductId(0usize, 1usize)
    var store = nylon_types.TypeStore.new()
    let first_tid = store.declare_product(b"First".to_vec(), false)
    store.register_native_product(first, first_tid)
    let second_tid = store.declare_product(b"Second".to_vec(), false)
    store.register_native_product(second, second_tid)
    store.intern_native_views()
    let _ = store.exclusive_byte_descriptor(second, SliceBacking.Temporary(7u32))
    let array = store.place(Pointee.Array(ScalarArray(Scalar.U8, 2usize)), PointerAccess.Mut)
    let bytes = store.mutable_bytes(SliceBacking.Anonymous)
    let descriptor = store.exclusive_byte_descriptor(first, SliceBacking.Anonymous)
    let callee = Function(alloc.vec.from_array([descriptor]), integer,
        alloc.vec.from_array([Block(List<DataType>(), alloc.vec.from_array([
            Instruction(Operation.Integer(Scalar.I32, 42u128), span)
        ]), Terminator.Return(0usize), span)]),
        span, InlineHint.Default, false, false, none, none, none, List<OwnedRoot>())
    let caller = Function(alloc.vec.from_array([array]), integer,
        alloc.vec.from_array([Block(List<DataType>(), alloc.vec.from_array([
            Instruction(Operation.Parameter(0usize), span),
            Instruction(Operation.ByteArrayView(7u32, 2usize, 0usize, true, present(second)), span),
            Instruction(Operation.Call(FunctionId(0usize, 1usize), alloc.vec.from_array([1usize])), wrong)
        ]), Terminator.Return(2usize), span)]),
        span, InlineHint.Default, false, false, none, none, none, List<OwnedRoot>())
    let products = alloc.vec.from_array([
        present(Product(alloc.vec.from_array([bytes]), span, false, present(0usize), false, none)),
        present(Product(alloc.vec.from_array([bytes]), span, false, present(0usize), false, none))
    ])
    let module_ir = Module(alloc.vec.from_array([take caller, take callee]), take products, List<Enumeration?>())
    let failure(error) = capture verify(Program(alloc.vec.from_array([take module_ir]), none, List<CallableSignature>(), List<StaticArray>(), List<StaticStorage>(), List<nylon_types.ErasedShape>(), take store)) else {
        core.panic.panic("verifier substituted a different exclusive descriptor")
    }
    let Violation.ArgumentType = error.violation else { core.panic.panic("incorrect exclusive descriptor diagnostic") }
    assert(error.span.begin == wrong.begin, "wrong rejected descriptor instruction")
}

@test
fn reject_forged_mutable_receiver_result(): Unit {
    let span = Span(1, 2, 3)
    let returned = Span(1, 4, 5)
    let receiver_type = ProductId(0usize, 0usize)
    for (source, return_copy, valid) in [
        (present(0usize), false, true),
        (present(0usize), true, false),
        (present(1usize), false, false),
        (none, false, false)
    ] {
        var store = nylon_types.TypeStore.new()
        let tid = store.declare_product(b"Receiver".to_vec(), true)
        store.register_native_product(receiver_type, tid)
        store.intern_native_views()
        let place = store.place(Pointee.Product(receiver_type), PointerAccess.Mut)
        var code = alloc.vec.from_array([Instruction(Operation.Parameter(0usize), span)])
        if return_copy {
            code.push(Instruction(Operation.LoadStorage(0usize), span))
            code.push(Instruction(Operation.LocalStorage(store.product_data(receiver_type), 1usize), span))
        }
        let body = Block(List<DataType>(), take code, Terminator.Return(if return_copy { 2usize } else { 0usize }), returned)
        let function = Function(alloc.vec.from_array([place]), place, alloc.vec.from_array([take body]),
            span, InlineHint.Default, false, false, none, none, source, List<OwnedRoot>())
        let item = Product(alloc.vec.from_array([DataType.from_scalar(Scalar.I32)]), span, false, none, true, none)
        let module_ir = Module(alloc.vec.from_array([take function]), alloc.vec.from_array([present(take item)]), List<Enumeration?>())
        match capture verify(Program(alloc.vec.from_array([take module_ir]), none, List<CallableSignature>(), List<StaticArray>(), List<StaticStorage>(), List<nylon_types.ErasedShape>(), take store)) {
            success(_) => assert(valid, "verifier admitted a forged mutable receiver result"),
            failure(error) => {
                let Violation.Return = error.violation else { core.panic.panic("incorrect receiver result diagnostic") }
                assert(!valid && error.span.begin == if source == present(0usize) { returned.begin } else { span.begin },
                    "wrong rejected receiver result")
            }
        }
    }
}

@test
fn reject_forged_text_values(): Unit {
    let span = Span(1, 2, 3)
    for invalid_literal in [true, false] {
        var store = nylon_types.TypeStore.new()
        store.intern_native_views()
        let parameters = if invalid_literal { List<DataType>() } else { alloc.vec.from_array([store.text_data(SliceBacking.Anonymous)]) }
        let operand = if invalid_literal { Operation.StaticView(alloc.vec.from_array([255u8]), true) }
            else { Operation.Parameter(0usize) }
        let blocks = alloc.vec.from_array([
            Block(List<DataType>(), alloc.vec.from_array([Instruction(take operand, span)]), Terminator.Return(0usize), span)
        ])
        let functions = alloc.vec.from_array([
            Function(take parameters, store.text_data(SliceBacking.Static), take blocks, span, InlineHint.Default, false, false, none, none, none, List<OwnedRoot>())
        ])
        let module_ir = Module(take functions, List<Product?>(), List<Enumeration?>())
        let failure(error) = capture verify(Program(alloc.vec.from_array([take module_ir]), none, List<nylon_types.CallableSignature>(), List<StaticArray>(), List<StaticStorage>(), List<nylon_types.ErasedShape>(), take store)) else {
            core.panic.panic("verifier admitted invalid UTF-8 or borrowed Text as a static Text result")
        }
        match (invalid_literal, error.violation) {
            (true, Violation.Operand) | (false, Violation.Return) => {},
            _ => core.panic.panic("incorrect Text verification diagnostic")
        }
    }
}

@test
fn reject_static_promotion_of_text_join(): Unit {
    let span = Span(1, 2, 3)
    var store = nylon_types.TypeStore.new()
    store.intern_native_views()
    let anon_text = store.text_data(SliceBacking.Anonymous)
    let static_text = store.text_data(SliceBacking.Static)
    let yes = Edge(2usize, alloc.vec.from_array([2usize]))
    let no = Edge(1usize, alloc.vec.from_array([1usize]))
    let entry = Block(List<DataType>(), alloc.vec.from_array([
        Instruction(Operation.Parameter(0usize), span),
        Instruction(Operation.Parameter(1usize), span),
        Instruction(Operation.StaticView(List<u8>(), true), span)
    ]), Terminator.Branch(0usize, take yes, take no), span)
    let borrowed = Block(alloc.vec.from_array([anon_text]), List<Instruction>(),
        Terminator.Jump(Edge(2usize, alloc.vec.from_array([0usize]))), span)
    let join = Block(alloc.vec.from_array([anon_text]), List<Instruction>(), Terminator.Return(0usize), span)
    let functions = alloc.vec.from_array([
        Function(alloc.vec.from_array([DataType.from_scalar(Scalar.Bool), anon_text]), static_text,
            alloc.vec.from_array([take entry, take borrowed, take join]), span, InlineHint.Default, false, false, none, none, none, List<OwnedRoot>())
    ])
    let module_ir = Module(take functions, List<Product?>(), List<Enumeration?>())
    let failure(error) = capture verify(Program(alloc.vec.from_array([take module_ir]), none, List<nylon_types.CallableSignature>(), List<StaticArray>(), List<StaticStorage>(), List<nylon_types.ErasedShape>(), take store)) else {
        core.panic.panic("verifier returned borrowed Text after a join as static")
    }
    let Violation.Return = error.violation else { core.panic.panic("Text loan must shorten at the join and be rejected at return") }
}

@test
fn accept_outputless_assembly(): Unit throws InvalidIr {
    let span = Span(1, 2, 3)
    let assembly = Assembly(alloc.vec.from_array([AssemblyPiece.Byte(b'n')]),
        List<(usize, Scalar, AssemblyRegister, usize?)>(), List<(Scalar, AssemblyRegister)>(),
        AssemblyOptions(false, true, true, true, false, false, false))
    let instructions = alloc.vec.from_array([Instruction(Operation.InlineAssembly(take assembly), span)])
    let blocks = alloc.vec.from_array([Block(List<DataType>(), take instructions, Terminator.Return(0usize), span)])
    let function = Function(List<DataType>(), DataType.from_scalar(Scalar.Unit), take blocks, span,
        InlineHint.Default, false, false, none, none, none, List<OwnedRoot>())
    let module_ir = Module(alloc.vec.from_array([take function]), List<Product?>(), List<Enumeration?>())
    let _ = try verify(Program(alloc.vec.from_array([take module_ir]), none, List<nylon_types.CallableSignature>(),
        List<StaticArray>(), List<StaticStorage>(), List<nylon_types.ErasedShape>(), nylon_types.TypeStore.new()))
}

@test
fn reject_inconsistent_assembly_outputs(): Unit {
    let span = Span(1, 2, 3)
    let projection = Span(1, 4, 5)
    let general = AssemblyRegister.General
    for duplicate in [true, false] {
        let inputs = if duplicate {
            alloc.vec.from_array([(0usize, Scalar.U32, general, present(0usize)), (0usize, Scalar.U32, general, present(0usize))])
        } else { alloc.vec.from_array([(0usize, Scalar.U32, general, present(0usize))]) }
        let assembly = Assembly(alloc.vec.from_array([
            AssemblyPiece.Operand(AssemblyOperand.Output(0usize), b'e'),
            AssemblyPiece.Operand(AssemblyOperand.Output(1usize), b'e')
        ]), take inputs, alloc.vec.from_array([(Scalar.U32, general), (Scalar.I32, general)]),
            AssemblyOptions(true, true, true, true, false, false, false))
        let instructions = alloc.vec.from_array([
            Instruction(Operation.Integer(Scalar.U32, 1u128), span),
            Instruction(Operation.InlineAssembly(take assembly), span),
            Instruction(Operation.AssemblyOutput(1usize, 2usize), projection)
        ])
        let blocks = alloc.vec.from_array([Block(List<DataType>(), take instructions, Terminator.Return(2usize), span)])
        let functions = alloc.vec.from_array([Function(List<DataType>(), DataType.from_scalar(Scalar.I32),
            take blocks, span, InlineHint.Default, false, false, none, none, none, List<OwnedRoot>())])
        let failure(error) = capture verify(Program(alloc.vec.from_array([Module(take functions, List<Product?>(), List<Enumeration?>())]), none, List<nylon_types.CallableSignature>(), List<StaticArray>(), List<StaticStorage>(), List<nylon_types.ErasedShape>(), nylon_types.TypeStore.new())) else {
            core.panic.panic("verifier admitted inconsistent assembly IR")
        }
        let Violation.Operand = error.violation else { core.panic.panic("wrong assembly diagnostic") }
        assert(error.span.begin == (if duplicate { span.begin } else { projection.begin }), "wrong rejected assembly instruction")
    }
}

@test
fn reject_invalid_integer_representation(): Unit {
    let span = Span(1, 2, 3)
    for operation in alloc.vec.from_array([
        Operation.Integer(Scalar.U8, 256),
        Operation.Integer(Scalar.Char, 0xd800),
        Operation.Integer(Scalar.Char, 0x110000),
        Operation.TypeIdentity(TypeIdentity.Store(TypeId(999u32))),
        Operation.Arithmetic(Arithmetic.Add, Scalar.U32, 0, 0),
        Operation.TrailingZeros(Scalar.I8, 0),
        Operation.WrappingSub(Scalar.I8, 0, 0),
        Operation.Shift(Shift.Left, Scalar.U8, Scalar.U32, 0, 0),
        Operation.Cast(Scalar.I32, Scalar.U32, 0),
        Operation.Cast(Scalar.U8, Scalar.Bool, 0),
        Operation.Cast(Scalar.U32, Scalar.Char, 1)
    ]) {
        let instructions = alloc.vec.from_array([
            Instruction(Operation.Integer(Scalar.U8, 255), span),
            Instruction(Operation.Integer(Scalar.U32, 0xd800), span),
            Instruction(take operation, span)
        ])
        let blocks = alloc.vec.from_array([Block(List<DataType>(), take instructions, Terminator.Return(0), span)])
        let functions = alloc.vec.from_array([Function(List<DataType>(), DataType.from_scalar(Scalar.U8), take blocks, span, InlineHint.Default, false, false, none, none, none, List<OwnedRoot>())])
        let failure(error) = capture verify(Program(alloc.vec.from_array([Module(take functions, List<Product?>(), List<Enumeration?>())]), none, List<nylon_types.CallableSignature>(), List<StaticArray>(), List<StaticStorage>(), List<nylon_types.ErasedShape>(), nylon_types.TypeStore.new())) else {
            core.panic.panic("verifier admitted inconsistent integer IR")
        }

        let Violation.Operand = error.violation else { core.panic.panic("incorrect integer operand diagnostic") }
    }
}

@test
fn reject_missing_nominal_pointer_target(): Unit {
    let span = Span(1, 2, 3)
    var store = nylon_types.TypeStore.new()
    let missing_id = ProductId(0usize, 0usize)
    let missing_tid = store.declare_product(b"Missing".to_vec(), true)
    store.register_native_product(missing_id, missing_tid)
    store.intern_native_views()
    let pointer = store.thin_pointer(nylon_types.ThinPointer(nylon_types.PointerAccess.Mut,
        nylon_types.Pointee.Product(missing_id)))
    let instructions = alloc.vec.from_array([Instruction(Operation.Parameter(0usize), span)])
    let blocks = alloc.vec.from_array([Block(List<DataType>(), take instructions, Terminator.Return(0usize), span)])
    let functions = alloc.vec.from_array([Function(alloc.vec.from_array([pointer]), pointer, take blocks,
        span, InlineHint.Default, false, false, none, none, none, List<OwnedRoot>())])
    let modules = alloc.vec.from_array([Module(take functions, List<Product?>(), List<Enumeration?>())])
    let failure(error) = capture verify(Program(take modules, none, List<nylon_types.CallableSignature>(), List<StaticArray>(), List<StaticStorage>(), List<nylon_types.ErasedShape>(), take store)) else {
        core.panic.panic("verifier admitted a missing pointer pointee")
    }
    let Violation.Product = error.violation else { core.panic.panic("incorrect pointer pointee diagnostic") }
}

@test
fn reject_forged_raw_witness_receivers(): Unit {
    let span = Span(1, 2, 3)
    let owner = ProductId(0usize, 0usize)
    let allocator = ProductId(0usize, 1usize)
    let other = ProductId(0usize, 2usize)
    let caller = FunctionId(0usize, 0usize)
    let target = FunctionId(0usize, 1usize)
    let unit = DataType.from_scalar(Scalar.Unit)
    let cases = [
        (false, true, nylon_types.PointerAccess.Mut, allocator, Violation.Ownership),
        (true, false, nylon_types.PointerAccess.Mut, allocator, Violation.CallTarget),
        (true, true, nylon_types.PointerAccess.Read, allocator, Violation.ArgumentType),
        (true, true, nylon_types.PointerAccess.Mut, other, Violation.ArgumentType)
    ]
    for (registered, unsafe_call, access, pointee, violation) in cases {
        var store = nylon_types.TypeStore.new()
        let owner_tid = store.declare_product(b"Owner".to_vec(), false)
        store.register_native_product(owner, owner_tid)
        let alloc_tid = store.declare_product(b"Allocator".to_vec(), true)
        store.register_native_product(allocator, alloc_tid)
        let other_tid = store.declare_product(b"Other".to_vec(), true)
        store.register_native_product(other, other_tid)
        store.intern_native_views()
        let pointer = store.thin_pointer(nylon_types.ThinPointer(access, nylon_types.Pointee.Product(pointee)))
        let instructions = alloc.vec.from_array([
            Instruction(Operation.Parameter(0usize), span),
            Instruction(Operation.LoadField(owner, 0usize, 0usize), span),
            Instruction(Operation.RawWitnessCall(target, 0usize, alloc.vec.from_array([1usize])), span)
        ])
        let functions = alloc.vec.from_array([
            Function(alloc.vec.from_array([store.place(Pointee.Product(owner), PointerAccess.Mut)]), unit,
                alloc.vec.from_array([Block(List<DataType>(), take instructions, Terminator.Return(2usize), span)]),
                span, InlineHint.Default, false, false, none, none, none, List<OwnedRoot>()),
            Function(alloc.vec.from_array([store.place(Pointee.Product(allocator), PointerAccess.Mut)]), unit,
                alloc.vec.from_array([Block(List<DataType>(), alloc.vec.from_array([Instruction(Operation.Unit, span)]),
                    Terminator.Return(0usize), span)]), span, InlineHint.Default, false, unsafe_call, none, none, none, List<OwnedRoot>())
        ])
        let destructor = if registered { present(caller) } else { none }
        let products = alloc.vec.from_array([
            present(Product(alloc.vec.from_array([pointer]), span, false, none, false, destructor)),
            present(Product(List<DataType>(), span, false, none, true, none)),
            present(Product(List<DataType>(), span, false, none, true, none))
        ])
        let modules = alloc.vec.from_array([Module(take functions, take products, List<Enumeration?>())])
        let failure(error) = take capture verify(Program(take modules, none, List<nylon_types.CallableSignature>(), List<StaticArray>(), List<StaticStorage>(), List<nylon_types.ErasedShape>(), take store)) else {
            core.panic.panic("verifier admitted a forged raw witness call")
        }
        assert(error.violation as u32 == violation as u32, "unexpected raw witness call diagnostic")
    }
}

@test
fn reject_inconsistent_pointer_operands(): Unit {
    let span = Span(1, 2, 3)
    for operation in alloc.vec.from_array([
        Operation.PointerAdd(Scalar.U32, 0usize, 1usize),
        Operation.PointerAdd(Scalar.U8, 0usize, 2usize),
        Operation.PointerCast(Scalar.U32, 1usize),
        Operation.PointerReadUnaligned(Scalar.U32, 0usize)
    ]) {
        var store = nylon_types.TypeStore.new()
        store.intern_native_views()
        let pointer = store.thin_pointer(nylon_types.ThinPointer(nylon_types.PointerAccess.Read, nylon_types.Pointee.Scalar(Scalar.U8)))
        let instructions = alloc.vec.from_array([
            Instruction(Operation.Parameter(0usize), span),
            Instruction(Operation.Integer(Scalar.Usize, 0), span),
            Instruction(Operation.Integer(Scalar.I32, 0), span),
            Instruction(take operation, span)
        ])
        let blocks = alloc.vec.from_array([Block(List<DataType>(), take instructions, Terminator.Return(0), span)])
        let functions = alloc.vec.from_array([Function(alloc.vec.from_array([pointer]), pointer, take blocks,
            span, InlineHint.Default, false, false, none, none, none, List<OwnedRoot>())])
        let failure(error) = capture verify(Program(alloc.vec.from_array([Module(take functions, List<Product?>(), List<Enumeration?>())]), none, List<nylon_types.CallableSignature>(), List<StaticArray>(), List<StaticStorage>(), List<nylon_types.ErasedShape>(), take store)) else {
            core.panic.panic("verifier admitted inconsistent raw pointer IR")
        }
        let Violation.Operand = error.violation else { core.panic.panic("incorrect pointer operand diagnostic") }
    }
}

@test
fn reject_projection_from_same_shape_different_product(): Unit {
    let span = Span(1, 2, 3)
    let first = ProductId(0usize, 0usize)
    let second = ProductId(0usize, 1usize)
    var store = nylon_types.TypeStore.new()
    let first_tid = store.declare_product(b"First".to_vec(), true)
    store.register_native_product(first, first_tid)
    let second_tid = store.declare_product(b"Second".to_vec(), true)
    store.register_native_product(second, second_tid)
    store.intern_native_views()
    let products = alloc.vec.from_array([
        present(Product(alloc.vec.from_array([DataType.from_scalar(Scalar.I32)]), span, false, none, true, none)),
        present(Product(alloc.vec.from_array([DataType.from_scalar(Scalar.I32)]), span, false, none, true, none))
    ])
    let instructions = alloc.vec.from_array([
        Instruction(Operation.Integer(Scalar.I32, 42u128), span),
        Instruction(Operation.Construct(first, alloc.vec.from_array([0usize])), span),
        Instruction(Operation.Project(second, 0usize, 1usize), span)
    ])
    let blocks = alloc.vec.from_array([Block(List<DataType>(), take instructions, Terminator.Return(2usize), span)])
    let functions = alloc.vec.from_array([Function(List<DataType>(), DataType.from_scalar(Scalar.I32), take blocks, span, InlineHint.Default, false, false, none, none, none, List<OwnedRoot>())])
    let failure(error) = capture verify(Program(alloc.vec.from_array([Module(take functions, take products, List<Enumeration?>())]), none, List<nylon_types.CallableSignature>(), List<StaticArray>(), List<StaticStorage>(), List<nylon_types.ErasedShape>(), take store)) else {
        core.panic.panic("verifier admitted projection from a different nominal product")
    }
    let Violation.Operand = error.violation else { core.panic.panic("wrong product projection diagnostic") }
}

@test
fn reject_cross_module_product_signature_mismatch(): Unit {
    let span = Span(1, 2, 3)
    let local_id = ProductId(0usize, 0usize)
    let remote_id = ProductId(1usize, 0usize)
    for wrong_argument in [true, false] {
        var store = nylon_types.TypeStore.new()
        let local_tid = store.declare_product(b"Local".to_vec(), true)
        store.register_native_product(local_id, local_tid)
        let remote_tid = store.declare_product(b"Remote".to_vec(), true)
        store.register_native_product(remote_id, remote_tid)
        store.intern_native_views()
        let local_type = store.product_data(local_id)
        let remote_type = store.product_data(remote_id)
        let caller_ops = alloc.vec.from_array([
            Instruction(Operation.Construct(remote_id, List<usize>()), span),
            Instruction(Operation.Call(FunctionId(1usize, 0usize), alloc.vec.from_array([0usize])), span)
        ])
        let caller_blocks = alloc.vec.from_array([
            Block(List<DataType>(), take caller_ops, Terminator.Return(1usize), span)
        ])
        let caller = Function(List<DataType>(), if wrong_argument { remote_type } else { local_type },
            take caller_blocks, span, InlineHint.Default, false, false, none, none, none, List<OwnedRoot>())
        let callee_ops = alloc.vec.from_array([Instruction(Operation.Parameter(0usize), span)])
        let callee_blocks = alloc.vec.from_array([
            Block(List<DataType>(), take callee_ops, Terminator.Return(0usize), span)
        ])
        let callee_type = if wrong_argument { local_type } else { remote_type }
        let callee = Function(alloc.vec.from_array([callee_type]), callee_type, take callee_blocks, span, InlineHint.Default, false, false, none, none, none, List<OwnedRoot>())
        let modules = alloc.vec.from_array([
            Module(alloc.vec.from_array([take caller]), alloc.vec.from_array([present(Product(List<DataType>(), span, false, none, true, none))]), List<Enumeration?>()),
            Module(alloc.vec.from_array([take callee]), alloc.vec.from_array([present(Product(List<DataType>(), span, false, none, true, none))]), List<Enumeration?>())
        ])
        let failure(error) = capture verify(Program(take modules, none, List<nylon_types.CallableSignature>(), List<StaticArray>(), List<StaticStorage>(), List<nylon_types.ErasedShape>(), take store)) else {
            core.panic.panic("different modules' product identities matched")
        }

        match (wrong_argument, error.violation) {
            (true, Violation.ArgumentType) | (false, Violation.Return) => {},
            _ => core.panic.panic("incorrect product signature diagnostic")
        }
    }
}

@test
fn reject_forged_enum_operations(): Unit {
    let span = Span(1, 2, 3)
    let declared = EnumId(0usize, 0usize)
    let other = EnumId(0usize, 1usize)
    for (test, wrong_tag) in [(false, true), (false, false), (true, true), (true, false)] {
        var store = nylon_types.TypeStore.new()
        let declared_tid = store.declare_product(b"Declared".to_vec(), true)
        store.register_native_enumeration(declared, declared_tid)
        let other_tid = store.declare_product(b"Other".to_vec(), true)
        store.register_native_enumeration(other, other_tid)
        store.intern_native_views()
        var tags = Set<u128>()
        let _ = tags.insert(7u128)
        var other_tags = Set<u128>()
        let _ = other_tags.insert(7u128)
        let representation = EnumRepresentation.Integer(Scalar.U8)
        let enums = alloc.vec.from_array([
            present(Enumeration(representation, take tags, List<VariantFields>(), true, span)),
            present(Enumeration(representation, take other_tags, List<VariantFields>(), true, span))
        ])
        let bits = if wrong_tag { 8u128 } else { 7u128 }
        var instructions = List<Instruction>()
        if test {
            instructions.push(Instruction(Operation.EnumVariant(declared, 7u128), span))
            let owner = if wrong_tag { declared } else { other }
            instructions.push(Instruction(Operation.EnumTest(owner, bits, 0usize), span))
        } else {
            instructions.push(Instruction(Operation.EnumVariant(declared, bits), span))
        }
        let blocks = alloc.vec.from_array([
            Block(List<DataType>(), take instructions, Terminator.Return(if test { 1usize } else { 0usize }), span)
        ])
        let result = if test { DataType.from_scalar(Scalar.Bool) } else { store.enumeration_data(if wrong_tag { declared } else { other }) }
        let functions = alloc.vec.from_array([Function(List<DataType>(), result, take blocks, span, InlineHint.Default, false, false, none, none, none, List<OwnedRoot>())])
        let failure(error) = capture verify(Program(alloc.vec.from_array([Module(take functions, List<Product?>(), take enums)]), none, List<nylon_types.CallableSignature>(), List<StaticArray>(), List<StaticStorage>(), List<nylon_types.ErasedShape>(), take store)) else {
            core.panic.panic("verifier admitted an invalid enum value")
        }
        match (test || wrong_tag, error.violation) {
            (true, Violation.Operand) | (false, Violation.Return) => {},
            _ => core.panic.panic("incorrect enum operation diagnostic")
        }
    }
}

@test
fn reject_forged_variant_edges(): Unit {
    let span = Span(1, 2, 3)
    let id = EnumId(0usize, 0usize)
    let payload = DataType.from_scalar(Scalar.I32)
    for wrong_edge in [false, true] {
        var store = nylon_types.TypeStore.new()
        let tid = store.declare_product(b"E".to_vec(), true)
        store.register_native_enumeration(id, tid)
        store.intern_native_views()
        var tags = Set<u128>()
        let _ = tags.insert(0u128)
        let variants = alloc.vec.from_array([VariantFields(1usize, alloc.vec.from_array([payload]))])
        let enums = alloc.vec.from_array([present(Enumeration(EnumRepresentation.Native, take tags, take variants, true, span))])
        let instructions = alloc.vec.from_array([
            Instruction(Operation.Integer(Scalar.I32, 42u128), span),
            Instruction(Operation.ConstructVariant(id, 0usize, alloc.vec.from_array([0usize])), span)
        ])
        let yes_types = alloc.vec.from_array([if wrong_edge { payload } else { DataType.from_scalar(Scalar.U32) }])
        let no_types = if wrong_edge { alloc.vec.from_array([payload]) } else { List<DataType>() }
        let blocks = alloc.vec.from_array([
            Block(List<DataType>(), take instructions,
                Terminator.BranchVariant(id, 0usize, 1usize, Edge(1usize, List<usize>()), Edge(2usize, List<usize>())), span),
            Block(take yes_types, List<Instruction>(), Terminator.Abort, span),
            Block(take no_types, List<Instruction>(), Terminator.Abort, span)
        ])
        let functions = alloc.vec.from_array([Function(List<DataType>(), payload, take blocks, span, InlineHint.Default, false, false, none, none, none, List<OwnedRoot>())])
        let failure(error) = capture verify(Program(alloc.vec.from_array([Module(take functions, List<Product?>(), take enums)]), none, List<nylon_types.CallableSignature>(), List<StaticArray>(), List<StaticStorage>(), List<nylon_types.ErasedShape>(), take store)) else {
            core.panic.panic("verifier admitted a forged payload argument")
        }
        let Violation.EdgeArguments = error.violation else { core.panic.panic("incorrect variant-edge diagnostic") }
    }
}

@test
fn typed_failure_pointer_success(): Unit {
    let span = Span(1, 2, 3)
    for use_pointer in [false, true] {
        var store = nylon_types.TypeStore.new()
        store.intern_native_views()
        let pointer = store.thin_pointer(nylon_types.ThinPointer(nylon_types.PointerAccess.Mut, nylon_types.Pointee.Scalar(Scalar.U8)))
        let error_type = if use_pointer { pointer } else { DataType.from_scalar(Scalar.U8) }
        let instructions = alloc.vec.from_array([Instruction(Operation.Parameter(0usize), span)])
        let blocks = alloc.vec.from_array([Block(List<DataType>(), take instructions, Terminator.Return(0usize), span)])
        let functions = alloc.vec.from_array([Function(alloc.vec.from_array([pointer]), pointer, take blocks,
            span, InlineHint.Default, false, false, none, present(error_type), none, List<OwnedRoot>())])
        let modules = alloc.vec.from_array([Module(take functions, List<Product?>(), List<Enumeration?>())])
        let result = capture verify(Program(take modules, none, List<nylon_types.CallableSignature>(), List<StaticArray>(), List<StaticStorage>(), List<nylon_types.ErasedShape>(), take store))
        if error_type.is(pointer) {
            let failure(error) = take result else { core.panic.panic("verifier admitted a pointer error") }
            let Violation.Effect = error.violation else { core.panic.panic("incorrect pointer error diagnostic") }
        } else {
            let _ = (take result).or_panic()
        }
    }
}

@test
fn reject_forged_typed_failures(): Unit {
    let span = Span(1, 2, 3)
    let target = FunctionId(0usize, 1usize)
    let result = DataType.from_scalar(Scalar.I32)
    let declared = ProductId(0usize, 0usize)
    let distinct = ProductId(0usize, 1usize)
    for fault in 0u32..4u32 {
        var store = nylon_types.TypeStore.new()
        let declared_tid = store.declare_product(b"Declared".to_vec(), true)
        store.register_native_product(declared, declared_tid)
        let distinct_tid = store.declare_product(b"Distinct".to_vec(), true)
        store.register_native_product(distinct, distinct_tid)
        store.intern_native_views()
        var caller_blocks = List<Block>()
        if fault == 0u32 {
            let instructions = alloc.vec.from_array([Instruction(Operation.Call(target, List<usize>()), span)])
            caller_blocks.push(Block(List<DataType>(), take instructions, Terminator.Return(0usize), span))
        } else {
            let edge = Edge(1usize, List<usize>())
            caller_blocks.push(Block(List<DataType>(), List<Instruction>(),
                Terminator.Invoke(InvokeTarget.Direct(target), List<usize>(), present(take edge), Edge(2usize, List<usize>()), span), span))
            caller_blocks.push(Block(alloc.vec.from_array([result]), List<Instruction>(), Terminator.Return(0usize), span))
            let error_type = store.product_data(if fault == 1u32 { distinct } else { declared })
            let instructions = if fault == 3u32 {
                alloc.vec.from_array([Instruction(Operation.Construct(distinct, List<usize>()), span)])
            } else { List<Instruction>() }
            caller_blocks.push(Block(alloc.vec.from_array([error_type]), take instructions,
                Terminator.Raise(if fault == 3u32 { 1usize } else { 0usize }), span))
        }
        let outer = store.product_data(if fault == 2u32 { distinct } else { declared })
        let callee_blocks = alloc.vec.from_array([Block(List<DataType>(),
            alloc.vec.from_array([Instruction(Operation.Construct(declared, List<usize>()), span)]),
            Terminator.Raise(0usize), span)])
        let functions = alloc.vec.from_array([
            Function(List<DataType>(), result, take caller_blocks, span, InlineHint.Default, false, false, none, present(outer), none, List<OwnedRoot>()),
            Function(List<DataType>(), result, take callee_blocks, span, InlineHint.Default, false, false, none, present(store.product_data(declared)), none, List<OwnedRoot>())
        ])
        let products = alloc.vec.from_array([present(Product(List<DataType>(), span, false, none, true, none)), present(Product(List<DataType>(), span, false, none, true, none))])
        let modules = alloc.vec.from_array([Module(take functions, take products, List<Enumeration?>())])
        let failure(error) = capture verify(Program(take modules, none, List<nylon_types.CallableSignature>(), List<StaticArray>(), List<StaticStorage>(), List<nylon_types.ErasedShape>(), take store)) else {
            core.panic.panic("verifier admitted a forged typed failure operation")
        }
        match (fault, error.violation) {
            (0u32, Violation.CallTarget) | (1u32, Violation.EdgeArguments) | (2u32 | 3u32, Violation.Effect) => {},
            _ => core.panic.panic("incorrect typed failure diagnostic")
        }
    }
}

@test
fn reject_forged_outcome_payloads(): Unit {
    let span = Span(1, 2, 3)
    let packet = ProductId(0usize, 0usize)
    let other = ProductId(0usize, 1usize)
    let scalar = DataType.from_scalar(Scalar.I32)
    let outcome = OutcomeType(EffectPayload.Value(CopyPayload.Product(packet)), EffectPayload.Value(CopyPayload.Product(other)))
    for wrong_constructor in [false, true] {
        var store = nylon_types.TypeStore.new()
        let packet_tid = store.declare_product(b"Packet".to_vec(), true)
        store.register_native_product(packet, packet_tid)
        let other_tid = store.declare_product(b"Other".to_vec(), true)
        store.register_native_product(other, other_tid)
        let _ = store.outcome_data(outcome)
        store.intern_native_views()
        let other_dt = store.product_data(other)
        let instructions = alloc.vec.from_array([
            Instruction(Operation.Construct(if wrong_constructor { other } else { packet }, List<usize>()), span),
            Instruction(Operation.ConstructOutcome(outcome, false, 0usize), span)
        ])
        let blocks = alloc.vec.from_array([
            Block(List<DataType>(), take instructions,
                Terminator.SwitchOutcome(outcome, 1usize, Edge(1usize, List<usize>()), Edge(2usize, List<usize>())), span),
            Block(alloc.vec.from_array([other_dt]), alloc.vec.from_array([
                Instruction(Operation.Integer(Scalar.I32, 0u128), span)
            ]), Terminator.Return(1usize), span),
            Block(alloc.vec.from_array([other_dt]), alloc.vec.from_array([
                Instruction(Operation.Integer(Scalar.I32, 1u128), span)
            ]), Terminator.Return(1usize), span)
        ])
        let functions = alloc.vec.from_array([
            Function(List<DataType>(), scalar, take blocks, span, InlineHint.Default, false, false, none, none, none, List<OwnedRoot>())
        ])
        let products = alloc.vec.from_array([present(Product(List<DataType>(), span, false, none, true, none)), present(Product(List<DataType>(), span, false, none, true, none))])
        let modules = alloc.vec.from_array([Module(take functions, take products, List<Enumeration?>())])
        let failure(error) = capture verify(Program(take modules, none, List<nylon_types.CallableSignature>(), List<StaticArray>(), List<StaticStorage>(), List<nylon_types.ErasedShape>(), take store)) else {
            core.panic.panic("verifier admitted an invalid Outcome payload")
        }
        match (wrong_constructor, error.violation) {
            (true, Violation.Operand) | (false, Violation.EdgeArguments) => {},
            _ => core.panic.panic("incorrect Outcome payload diagnostic")
        }
    }
}

@test
fn owned_outcome_switch_initializes_only_the_selected_destination(): Unit {
    let span = Span(1, 2, 3)
    let id = ProductId(0usize, 0usize)
    let scalar = DataType.from_scalar(Scalar.I32)
    let outcome = OutcomeType(EffectPayload.Value(CopyPayload.Product(id)), EffectPayload.Value(CopyPayload.Scalar(Scalar.I32)))
    for mode in [0u8, 1u8, 2u8] {
        var store = nylon_types.TypeStore.new()
        let tid = store.declare_product(b"Owner".to_vec(), false)
        store.register_native_product(id, tid)
        let outcome_dt = store.outcome_data(outcome)
        store.intern_native_views()
        let owner = store.product_data(id)
        let destination = if mode == 1u8 { 1usize } else { 0usize }
        let blocks = alloc.vec.from_array([
            Block(List<DataType>(), alloc.vec.from_array([
                Instruction(if mode == 2u8 { Operation.Construct(id, List<usize>()) } else { Operation.Unit }, span),
                Instruction(if mode == 2u8 { Operation.InitOwned(0usize, 0usize) } else { Operation.Unit }, span),
                Instruction(Operation.Construct(id, List<usize>()), span),
                Instruction(Operation.ConstructOutcome(outcome, false, 2usize), span),
                Instruction(Operation.InitOwned(1usize, 3usize), span)
            ]), Terminator.SwitchOwnedOutcome(outcome, 1usize, present(destination), none,
                Edge(1usize, List<usize>()), Edge(2usize, List<usize>())), span),
            Block(List<DataType>(), alloc.vec.from_array([
                Instruction(Operation.DropOwned(0usize), span),
                Instruction(Operation.Integer(Scalar.I32, 7u128), span)
            ]), Terminator.Return(1usize), span),
            Block(alloc.vec.from_array([scalar]), List<Instruction>(), Terminator.Return(0usize), span)
        ])
        let roots = alloc.vec.from_array([OwnedRoot(owner, none), OwnedRoot(outcome_dt, none)])
        let functions = alloc.vec.from_array([
            Function(List<DataType>(), scalar, take blocks, span, InlineHint.Default, false, false, none, none, none, take roots)
        ])
        let products = alloc.vec.from_array([present(Product(List<DataType>(), span, false, none, false, none))])
        let modules = alloc.vec.from_array([Module(take functions, take products, List<Enumeration?>())])
        let result = capture verify(Program(take modules, none, List<nylon_types.CallableSignature>(), List<StaticArray>(), List<StaticStorage>(), List<nylon_types.ErasedShape>(), take store))
        match take result {
            success(_) if mode == 0u8 => {},
            failure(error) if mode != 0u8 => match error.violation {
                Violation.Ownership => {},
                _ => core.panic.panic("incorrect owned Outcome diagnostic")
            },
            _ => core.panic.panic("owned Outcome switch admitted the wrong root state")
        }
    }
}

@test
fn owned_invoke_requires_a_vacant_result_root(): Unit {
    let span = Span(1, 2, 3)
    let id = ProductId(0usize, 0usize)
    let scalar = DataType.from_scalar(Scalar.I32)
    let target = FunctionId(0usize, 1usize)
    for mode in [0u8, 1u8, 2u8] {
        var store = nylon_types.TypeStore.new()
        let tid = store.declare_product(b"Owner".to_vec(), false)
        store.register_native_product(id, tid)
        store.intern_native_views()
        let owner = store.product_data(id)
        var caller_code = List<Instruction>()
        if mode == 2u8 {
            caller_code.push(Instruction(Operation.Construct(id, List<usize>()), span))
            caller_code.push(Instruction(Operation.InitOwned(0usize, 0usize), span))
        }
        let invoke = if mode == 1u8 { InvokeTarget.Direct(target) } else { InvokeTarget.DirectOwned(target, none, present(0usize)) }
        let caller = alloc.vec.from_array([
            Block(List<DataType>(), take caller_code, Terminator.Invoke(invoke, List<usize>(),
                present(Edge(1usize, List<usize>())), Edge(2usize, List<usize>()), span), span),
            Block(alloc.vec.from_array([scalar]), List<Instruction>(), Terminator.Return(0usize), span),
            Block(List<DataType>(), alloc.vec.from_array([Instruction(Operation.MoveOwned(0usize), span)]),
                Terminator.Raise(0usize), span)
        ])
        let callee = alloc.vec.from_array([Block(List<DataType>(),
            alloc.vec.from_array([Instruction(Operation.Construct(id, List<usize>()), span)]), Terminator.Raise(0usize), span)])
        let functions = alloc.vec.from_array([
            Function(List<DataType>(), scalar, take caller, span, InlineHint.Default, false, false, none, present(owner), none,
                alloc.vec.from_array([OwnedRoot(owner, none)])),
            Function(List<DataType>(), scalar, take callee, span, InlineHint.Default, false, false, none, present(owner), none, List<OwnedRoot>())
        ])
        let products = alloc.vec.from_array([present(Product(List<DataType>(), span, false, none, false, none))])
        let modules = alloc.vec.from_array([Module(take functions, take products, List<Enumeration?>())])
        let result = capture verify(Program(take modules, none, List<nylon_types.CallableSignature>(), List<StaticArray>(), List<StaticStorage>(), List<nylon_types.ErasedShape>(), take store))
        match take result {
            success(_) if mode == 0u8 => {},
            failure(error) if mode != 0u8 => match error.violation {
                Violation.Ownership => {},
                _ => core.panic.panic("incorrect owned invoke diagnostic")
            },
            _ => core.panic.panic("owned invoke admitted the wrong root state")
        }
    }
}

@test
fn reject_slice_index_with_wrong_nominal_element(): Unit {
    let span = Span(1, 2, 3)
    let element = ProductId(0usize, 0usize)
    let other_id = ProductId(0usize, 1usize)
    var store = nylon_types.TypeStore.new()
    let el_tid = store.declare_product(b"Element".to_vec(), true)
    store.register_native_product(element, el_tid)
    let other_tid = store.declare_product(b"Other".to_vec(), true)
    store.register_native_product(other_id, other_tid)
    store.intern_native_views()
    let other = store.product_data(other_id)
    let fields = DataType.from_scalar(Scalar.I32)
    let products = alloc.vec.from_array([
        present(Product(alloc.vec.from_array([fields]), span, false, none, true, none)),
        present(Product(alloc.vec.from_array([fields]), span, false, none, true, none))
    ])
    let instructions = alloc.vec.from_array([
        Instruction(Operation.Parameter(0usize), span),
        Instruction(Operation.Integer(Scalar.Usize, 0u128), span),
        Instruction(Operation.SliceIndex(0usize, 1usize, Scalar.Usize, other, false), span)
    ])
    let blocks = alloc.vec.from_array([Block(List<DataType>(), take instructions, Terminator.Return(2usize), span)])
    let functions = alloc.vec.from_array([
        Function(alloc.vec.from_array([store.tracked_slice(SliceElement.Product(element), SliceBacking.Anonymous)]), other, take blocks,
            span, InlineHint.Default, false, false, none, none, none, List<OwnedRoot>())
    ])
    let modules = alloc.vec.from_array([Module(take functions, take products, List<Enumeration?>())])
    let failure(error) = capture verify(Program(take modules, none, List<nylon_types.CallableSignature>(), List<StaticArray>(), List<StaticStorage>(), List<nylon_types.ErasedShape>(), take store)) else {
        core.panic.panic("verifier admitted a different nominal slice element")
    }
    let Violation.Operand = error.violation else { core.panic.panic("incorrect slice element diagnostic") }
}

@test
fn reject_forged_array_call_arguments(): Unit {
    let span = Span(1, 2, 3)
    let scalar = DataType.from_scalar(Scalar.I32)
    for oversized in [false, true] {
        var store = nylon_types.TypeStore.new()
        let count = if oversized { 60usize } else { 2usize }
        for index in 0usize..count {
            let pid = ProductId(0usize, index)
            let tid = store.declare_product(b"P".to_vec(), true)
            store.register_native_product(pid, tid)
        }
        store.intern_native_views()
        var products = List<Product?>()
        products.push(present(Product(alloc.vec.from_array([DataType.from_scalar(Scalar.U64)]), span, false, none, true, none)))
        for index in 1usize..count {
            let child = store.product_data(ProductId(0usize, index - 1usize))
            let fields = if oversized { alloc.vec.from_array([child, child]) }
                else { alloc.vec.from_array([DataType.from_scalar(Scalar.U64)]) }
            products.push(present(Product(take fields, span, false, none, true, none)))
        }
        let element = ProductId(0usize, count - 1usize)
        let supplied = if oversized { element } else { ProductId(0usize, 0usize) }
        let instructions = alloc.vec.from_array([
            Instruction(Operation.Parameter(0usize), span),
            Instruction(Operation.CallWithArrays(FunctionId(0usize, 1usize), List<usize>(),
                alloc.vec.from_array([ArrayArgument(0usize, element, alloc.vec.from_array([0usize, 0usize]))])), span)
        ])
        let caller = Function(alloc.vec.from_array([store.product_data(supplied)]), scalar,
            alloc.vec.from_array([Block(List<DataType>(), take instructions, Terminator.Return(1usize), span)]),
            span, InlineHint.Default, false, false, none, none, none, List<OwnedRoot>())
        let callee = Function(alloc.vec.from_array([store.tracked_slice(SliceElement.Product(element), SliceBacking.Anonymous)]), scalar,
            alloc.vec.from_array([Block(List<DataType>(), alloc.vec.from_array([Instruction(Operation.Integer(Scalar.I32, 0u128), span)]),
                Terminator.Return(0usize), span)]), span, InlineHint.Default, false, false, none, none, none, List<OwnedRoot>())
        let modules = alloc.vec.from_array([
            Module(alloc.vec.from_array([take caller, take callee]), take products, List<Enumeration?>())
        ])
        let failure(error) = capture verify(Program(take modules, none, List<nylon_types.CallableSignature>(), List<StaticArray>(), List<StaticStorage>(), List<nylon_types.ErasedShape>(), take store)) else {
            core.panic.panic("verifier admitted invalid call-scoped array storage")
        }
        match (oversized, error.violation) {
            (true, Violation.Product) | (false, Violation.ArgumentType) => {},
            _ => core.panic.panic("incorrect call-scoped array diagnostic")
        }
    }
}

@test
fn reject_forged_optional_payloads(): Unit {
    let span = Span(1, 2, 3)
    let integer = DataType.from_scalar(Scalar.Usize)
    let payload = CopyPayload.Scalar(Scalar.Usize)
    for wrong_constructor in [false, true] {
        var store = nylon_types.TypeStore.new()
        let _ = store.optional_data(payload)
        store.intern_native_views()
        let instructions = alloc.vec.from_array([
            Instruction(Operation.Integer(Scalar.I32, 1u128), span),
            Instruction(Operation.ConstructOptional(payload, if wrong_constructor { present(0usize) } else { none }), span)
        ])
        let blocks = alloc.vec.from_array([
            Block(List<DataType>(), take instructions,
                Terminator.SwitchOptional(payload, 1usize, Edge(1usize, List<usize>()), Edge(2usize, List<usize>())), span),
            Block(alloc.vec.from_array([integer]), List<Instruction>(), Terminator.Return(0usize), span),
            Block(alloc.vec.from_array([integer]), List<Instruction>(), Terminator.Return(0usize), span)
        ])
        let functions = alloc.vec.from_array([
            Function(List<DataType>(), integer, take blocks, span, InlineHint.Default, false, false, none, none, none, List<OwnedRoot>())
        ])
        let modules = alloc.vec.from_array([Module(take functions, List<Product?>(), List<Enumeration?>())])
        let failure(error) = capture verify(Program(take modules, none, List<nylon_types.CallableSignature>(), List<StaticArray>(), List<StaticStorage>(), List<nylon_types.ErasedShape>(), take store)) else {
            core.panic.panic("verifier admitted an invalid optional payload")
        }

        match (wrong_constructor, error.violation) {
            (true, Violation.Operand) | (false, Violation.EdgeArguments) => {},
            _ => core.panic.panic("incorrect optional payload diagnostic")
        }
    }
}

@test
fn optional_cell_consumes_its_replacement_and_projects_read_or_mut(): Unit throws InvalidIr {
    let span = Span(1, 2, 3)
    let id = ProductId(0usize, 0usize)
    let payload = CopyPayload.Product(id)
    let scalar = DataType.from_scalar(Scalar.I32)
    for mode in 0u32..3u32 {
        var store = nylon_types.TypeStore.new()
        let tid = store.declare_product(b"CellItem".to_vec(), false)
        store.register_native_product(id, tid)
        let opt_dt = store.optional_data(payload)
        store.intern_native_views()
        var instructions = alloc.vec.from_array([
            Instruction(Operation.StaticAddress(StaticId(0usize)), span),
            Instruction(Operation.ProjectOptionalCell(0usize), span),
            Instruction(Operation.ConstructOptional(payload, none), span),
            Instruction(Operation.InitOwned(0usize, 2usize), span),
            Instruction(Operation.ReplaceOptionalCell(id, 1usize, 0usize), span)
        ])
        if mode == 1u32 { instructions.push(Instruction(Operation.ReplaceOptionalCell(id, 1usize, 0usize), span)) }
        let address = if mode == 2u32 { store.place(Pointee.Product(id), PointerAccess.Mut) } else { store.place(Pointee.Product(id), PointerAccess.Read) }
        let blocks = alloc.vec.from_array([
            Block(List<DataType>(), take instructions,
                Terminator.BranchOptionalCell(id, 1usize, Edge(1usize, List<usize>()), Edge(2usize, List<usize>())), span),
            Block(alloc.vec.from_array([address]), alloc.vec.from_array([
                Instruction(Operation.ProjectStorage(id, 0usize, 0usize), span),
                Instruction(Operation.LoadStorage(1usize), span)
            ]), Terminator.Return(2usize), span),
            Block(List<DataType>(), alloc.vec.from_array([Instruction(Operation.Integer(Scalar.I32, 42u128), span)]),
                Terminator.Return(0usize), span)
        ])
        let owner = OwnedRoot(opt_dt, none)
        let functions = alloc.vec.from_array([Function(List<DataType>(), scalar, take blocks, span, InlineHint.Default,
            false, false, none, none, none, alloc.vec.from_array([owner]))])
        let products = alloc.vec.from_array([present(Product(alloc.vec.from_array([scalar]), span, false, none, false, none))])
        let modules = alloc.vec.from_array([Module(take functions, take products, List<Enumeration?>())])
        let statics = alloc.vec.from_array([StaticStorage(nylon_types.StaticInitializer.EmptyOptionalCell(id), span, List<(Scalar, u128)>())])
        let result = capture verify(Program(take modules, none, List<CallableSignature>(), List<StaticArray>(), take statics, List<nylon_types.ErasedShape>(), take store))
        match take result {
            success(_) => { if mode == 1u32 { core.panic.panic("verifier admitted reuse of a consumed optional cell replacement") } },
            failure(error) => {
                match (mode, error.violation) {
                    (1u32, Violation.Ownership) => {},
                    _ => throw error
                }
            }
        }
    }
}

@test
fn optional_cell_return_requires_the_declared_source_on_every_edge(): Unit throws InvalidIr {
    let span = Span(1, 2, 3)
    let id = ProductId(0usize, 0usize)
    let scalar = DataType.from_scalar(Scalar.I32)
    for source in [0usize, 1usize] {
        var store = nylon_types.TypeStore.new()
        let tid = store.declare_product(b"CellItem".to_vec(), false)
        store.register_native_product(id, tid)
        store.intern_native_views()
        let address = store.optional_cell(id, PointerAccess.Read)
        let result_type = store.place(Pointee.Product(id), PointerAccess.Read)
        let instructions = alloc.vec.from_array([
            Instruction(Operation.Parameter(0usize), span),
            Instruction(Operation.ProjectOptionalCell(0usize), span)
        ])
        let blocks = alloc.vec.from_array([
            Block(List<DataType>(), take instructions,
                Terminator.BranchOptionalCell(id, 1usize, Edge(1usize, List<usize>()), Edge(2usize, List<usize>())), span),
            Block(alloc.vec.from_array([result_type]), alloc.vec.from_array([Instruction(Operation.Parameter(2usize), span)]),
                Terminator.Branch(1usize, Edge(4usize, alloc.vec.from_array([0usize])), Edge(3usize, List<usize>())), span),
            Block(List<DataType>(), List<Instruction>(), Terminator.Abort, span),
            Block(List<DataType>(), alloc.vec.from_array([
                Instruction(Operation.Parameter(source), span),
                Instruction(Operation.ProjectOptionalCell(0usize), span)
            ]), Terminator.BranchOptionalCell(id, 1usize, Edge(4usize, List<usize>()), Edge(2usize, List<usize>())), span),
            Block(alloc.vec.from_array([result_type]), List<Instruction>(), Terminator.Return(0usize), span)
        ])
        let parameters = alloc.vec.from_array([address, address, DataType.from_scalar(Scalar.Bool)])
        let functions = alloc.vec.from_array([Function(take parameters, result_type, take blocks, span, InlineHint.Default,
            false, false, none, none, present(0usize), List<OwnedRoot>())])
        let products = alloc.vec.from_array([present(Product(alloc.vec.from_array([scalar]), span, false, none, false, none))])
        let modules = alloc.vec.from_array([Module(take functions, take products, List<Enumeration?>())])
        let result = capture verify(Program(take modules, none, List<CallableSignature>(), List<StaticArray>(), List<StaticStorage>(), List<nylon_types.ErasedShape>(), take store))
        match take result {
            success(_) => { if source != 0usize { core.panic.panic("verifier accepted a cell payload borrowed from the wrong parameter") } },
            failure(error) => {
                if source == 0usize { throw error }
                if let Violation.Return = error.violation {} else { throw error }
            }
        }
    }
}

@test
fn rejects_unchecked_unreachable_cell_return_edge(): Unit {
    let span = Span(1, 2, 3)
    let id = ProductId(0usize, 0usize)
    var store = nylon_types.TypeStore.new()
    let tid = store.declare_product(b"CellItem".to_vec(), false)
    store.register_native_product(id, tid)
    store.intern_native_views()
    let cell = store.optional_cell(id, PointerAccess.Read)
    let payload = store.place(Pointee.Product(id), PointerAccess.Read)
    let entry = Block(List<DataType>(), alloc.vec.from_array([
        Instruction(Operation.Parameter(0usize), span),
        Instruction(Operation.ProjectOptionalCell(0usize), span)
    ]), Terminator.BranchOptionalCell(id, 1usize, Edge(1usize, List<usize>()), Edge(2usize, List<usize>())), span)
    let blocks = alloc.vec.from_array([
        take entry,
        Block(alloc.vec.from_array([payload]), List<Instruction>(), Terminator.Return(0usize), span),
        Block(List<DataType>(), List<Instruction>(), Terminator.Abort, span),
        Block(List<DataType>(), List<Instruction>(), Terminator.Jump(Edge(4usize, List<usize>())), span)
    ])
    let function = Function(alloc.vec.from_array([cell]), payload, take blocks, span, InlineHint.Default,
        false, false, none, none, present(0usize), List<OwnedRoot>())
    let item = Product(alloc.vec.from_array([DataType.from_scalar(Scalar.I32)]), span, false, none, false, none)
    let modules = alloc.vec.from_array([Module(alloc.vec.from_array([take function]),
        alloc.vec.from_array([present(take item)]), List<Enumeration?>())])
    let failure(error) = capture verify(Program(take modules, none, List<CallableSignature>(), List<StaticArray>(), List<StaticStorage>(), List<nylon_types.ErasedShape>(), take store)) else {
        panic("verifier admitted an unchecked cell-result edge")
    }
    let Violation.UnreachableBlock = error.violation else { panic("incorrect unreachable-block diagnostic") }
}

@test
fn owned_optional_only_initializes_present_payload(): Unit {
    let span = Span(1, 2, 3)
    let id = ProductId(0usize, 0usize)
    let payload = CopyPayload.Product(id)
    for read_absent in [false, true] {
        var store = nylon_types.TypeStore.new()
        let tid = store.declare_product(b"OptItem".to_vec(), false)
        store.register_native_product(id, tid)
        let optional = store.optional_data(payload)
        store.intern_native_views()
        let blocks = alloc.vec.from_array([
            Block(List<DataType>(), List<Instruction>(),
                Terminator.SwitchOwnedOptional(payload, 0usize, 1usize, Edge(1usize, List<usize>()), Edge(2usize, List<usize>())), span),
            Block(List<DataType>(), alloc.vec.from_array([
                Instruction(Operation.MoveOwned(1usize), span),
                Instruction(Operation.ConstructOptional(payload, present(0usize)), span),
            ]), Terminator.Return(1usize), span),
            Block(List<DataType>(), alloc.vec.from_array([
                Instruction(if read_absent { Operation.MoveOwned(1usize) } else { Operation.Unit }, span),
                Instruction(Operation.ConstructOptional(payload, none), span)
            ]), Terminator.Return(1usize), span)
        ])
        let roots = alloc.vec.from_array([OwnedRoot(optional, present(0usize)), OwnedRoot(store.copy_value_type(payload), none)])
        let functions = alloc.vec.from_array([
            Function(alloc.vec.from_array([optional]), optional, take blocks, span, InlineHint.Default, false,
                false, none, none, none, take roots)
        ])
        let products = alloc.vec.from_array([present(Product(List<DataType>(), span, false, none, false, none))])
        let modules = alloc.vec.from_array([Module(take functions, take products, List<Enumeration?>())])
        let result = capture verify(Program(take modules, none, List<CallableSignature>(), List<StaticArray>(), List<StaticStorage>(), List<nylon_types.ErasedShape>(), take store))
        match take result {
            success(_) if !read_absent => {},
            failure(error) if read_absent => {
                let Violation.Ownership = error.violation else { core.panic.panic("incorrect owned Optional diagnostic") }
            },
            _ => core.panic.panic("owned Optional switch admitted the wrong root state")
        }
    }
}

@test
fn black_box_consumes_owned_operand(): Unit throws InvalidIr {
    let span = Span(1, 2, 3)
    let id = ProductId(0usize, 0usize)
    let scalar = DataType.from_scalar(Scalar.I32)
    for returned in [1usize, 2usize] {
        var store = nylon_types.TypeStore.new()
        let tid = store.declare_product(b"Owned".to_vec(), false)
        store.register_native_product(id, tid)
        store.intern_native_views()
        let owner = store.product_data(id)
        let instructions = alloc.vec.from_array([
            Instruction(Operation.Integer(Scalar.I32, 42u128), span),
            Instruction(Operation.Construct(id, alloc.vec.from_array([0usize])), span),
            Instruction(Operation.BlackBox(owner, 1usize), span)
        ])
        let blocks = alloc.vec.from_array([Block(List<DataType>(), take instructions, Terminator.Return(returned), span)])
        let functions = alloc.vec.from_array([Function(List<DataType>(), owner, take blocks, span, InlineHint.Default,
            false, false, none, none, none, List<OwnedRoot>())])
        let products = alloc.vec.from_array([present(Product(alloc.vec.from_array([scalar]), span, false, none, false, none))])
        let modules = alloc.vec.from_array([Module(take functions, take products, List<Enumeration?>())])
        let result = capture verify(Program(take modules, none, List<CallableSignature>(), List<StaticArray>(), List<StaticStorage>(), List<nylon_types.ErasedShape>(), take store))
        match take result {
            success(_) => { if returned == 1usize { core.panic.panic("black box allowed the moved operand to be returned") } },
            failure(error) => {
                if returned != 1usize { throw error }
                if let Violation.Ownership = error.violation {} else { throw error }
            }
        }
    }
}

@test
fn reject_recursive_optional_product_storage(): Unit {
    let span = Span(1, 2, 3)
    let first = ProductId(0usize, 0usize)
    let second = ProductId(0usize, 1usize)
    var store = nylon_types.TypeStore.new()
    let first_tid = store.declare_product(b"First".to_vec(), true)
    store.register_native_product(first, first_tid)
    let second_tid = store.declare_product(b"Second".to_vec(), true)
    store.register_native_product(second, second_tid)
    let opt_second = store.optional_data(CopyPayload.Product(second))
    store.intern_native_views()
    let products = alloc.vec.from_array([
        present(Product(alloc.vec.from_array([opt_second]), span, false, none, true, none)),
        present(Product(alloc.vec.from_array([store.product_data(first)]), span, false, none, true, none))
    ])
    let modules = alloc.vec.from_array([Module(List<Function>(), take products, List<Enumeration?>())])
    let failure(error) = capture verify(Program(take modules, none, List<nylon_types.CallableSignature>(), List<StaticArray>(), List<StaticStorage>(), List<nylon_types.ErasedShape>(), take store)) else {
        core.panic.panic("verifier admitted a cycle through an optional payload")
    }
    let Violation.Product = error.violation else { core.panic.panic("incorrect optional product cycle diagnostic") }
}

@test
fn owned_join_requires_cleanup_and_definite_initialization(): Unit {
    let span = Span(0, 0, 0)
    let id = ProductId(0usize, 0usize)
    for mode in [0u8, 1u8, 2u8] {
        var store = nylon_types.TypeStore.new()
        let tid = store.declare_product(b"Owned".to_vec(), false)
        store.register_native_product(id, tid)
        store.intern_native_views()
        let entry = Block(List<DataType>(), alloc.vec.from_array([Instruction(Operation.Boolean(true), span)]),
            Terminator.Branch(0usize, Edge(1usize, List<usize>()), Edge(2usize, List<usize>())), span)
        let live = Block(List<DataType>(), alloc.vec.from_array([
            Instruction(Operation.Construct(id, List<usize>()), span), Instruction(Operation.InitOwned(0usize, 0usize), span)
        ]), Terminator.Jump(Edge(3usize, List<usize>())), span)
        let dead = Block(List<DataType>(), List<Instruction>(), Terminator.Jump(Edge(3usize, List<usize>())), span)
        var ending = List<Instruction>()
        if mode == 0u8 { ending.push(Instruction(Operation.DropOwned(0usize), span)) }
        if mode == 1u8 { ending.push(Instruction(Operation.BorrowOwned(0usize, false), span)) }
        let result = ending.len()
        ending.push(Instruction(Operation.Unit, span))
        let join = Block(List<DataType>(), take ending, Terminator.Return(result), span)
        let body = Function(List<DataType>(), DataType.from_scalar(Scalar.Unit),
            alloc.vec.from_array([take entry, take live, take dead, take join]), span,
            InlineHint.Default, false, false, none, none, none, alloc.vec.from_array([OwnedRoot(store.product_data(id), none)]))
        let products = alloc.vec.from_array([present(Product(List<DataType>(), span, false, none, false, none))])
        let program = Program(alloc.vec.from_array([Module(alloc.vec.from_array([take body]), take products,
            List<Enumeration?>())]), none, List<CallableSignature>(), List<StaticArray>(), List<StaticStorage>(), List<nylon_types.ErasedShape>(), take store)
        match take capture verify(take program) {
            success(_) => assert(mode == 0u8, "owned root accepted without definite initialization or cleanup"),
            failure(error) => {
                let Violation.Ownership = error.violation else { core.panic.panic("wrong ownership diagnostic") }
                assert(mode != 0u8, "conditional drop must accept a maybe-initialized root")
            },
        }
    }
}

@test
fn reject_copies_into_temporary_arrays_and_stale_owned_views(): Unit {
    let span = Span(0, 0, 0)
    let id = ProductId(0usize, 0usize)
    for array in [true, false] {
        var store = nylon_types.TypeStore.new()
        let tid = store.declare_product(b"Owned".to_vec(), false)
        store.register_native_product(id, tid)
        store.intern_native_views()
        var instructions = alloc.vec.from_array([Instruction(Operation.Integer(Scalar.I32, 7u128), span),
            Instruction(Operation.Construct(id, alloc.vec.from_array([0usize])), span)])
        if array {
            instructions.push(Instruction(Operation.StackSlice(0u32, id, alloc.vec.from_array([1usize])), span))
        } else {
            instructions.push(Instruction(Operation.InitOwned(0usize, 1usize), span))
            instructions.push(Instruction(Operation.BorrowOwned(0usize, false), span))
            instructions.push(Instruction(Operation.DropOwned(0usize), span))
            instructions.push(Instruction(Operation.Construct(id, alloc.vec.from_array([0usize])), span))
            instructions.push(Instruction(Operation.InitOwned(0usize, 5usize), span))
            instructions.push(Instruction(Operation.ProjectStorage(id, 0usize, 3usize), span))
            instructions.push(Instruction(Operation.DropOwned(0usize), span))
        }
        let result = instructions.len()
        instructions.push(Instruction(Operation.Unit, span))
        let body = Function(List<DataType>(), DataType.from_scalar(Scalar.Unit),
            alloc.vec.from_array([Block(List<DataType>(), take instructions, Terminator.Return(result), span)]),
            span, InlineHint.Default, false, false, none, none, none, alloc.vec.from_array([OwnedRoot(store.product_data(id), none)]))
        let products = alloc.vec.from_array([present(Product(alloc.vec.from_array([DataType.from_scalar(Scalar.I32)]),
            span, false, none, false, none))])
        let module_ir = Module(alloc.vec.from_array([take body]), take products, List<Enumeration?>())
        let failure(error) = capture verify(Program(alloc.vec.from_array([take module_ir]), none, List<CallableSignature>(), List<StaticArray>(), List<StaticStorage>(), List<nylon_types.ErasedShape>(), take store)) else {
            core.panic.panic("verifier admitted an untracked owner or a stale borrow")
        }
        let Violation.Ownership = error.violation else { core.panic.panic("wrong ownership diagnostic") }
    }
}

@test
fn owned_variant_moves_nested_payload_and_rejects_reuse(): Unit {
    let span = Span(0, 0, 0)
    let owner = EnumId(0usize, 0usize)
    let child = ProductId(0usize, 0usize)
    let unit = DataType.from_scalar(Scalar.Unit)
    for mode in [0u8, 1u8, 2u8] {
        let copyable = mode == 2u8
        var store = nylon_types.TypeStore.new()
        let owner_tid = store.declare_product(b"Owner".to_vec(), copyable)
        store.register_native_enumeration(owner, owner_tid)
        let child_tid = store.declare_product(b"Child".to_vec(), false)
        store.register_native_product(child, child_tid)
        if mode == 2u8 {
            let nested_tid = store.declare_product(b"Nested".to_vec(), true)
            store.register_native_enumeration(EnumId(0usize, 1usize), nested_tid)
        }
        store.intern_native_views()
        let held = store.enumeration_data(owner)
        let payload = if mode == 2u8 { store.optional_data(CopyPayload.Enumeration(EnumId(0usize, 1usize))) }
            else { store.product_data(child) }
        var tags = Set<u128>()
        let _ = tags.insert(0u128)
        let variants = alloc.vec.from_array([VariantFields(1usize, alloc.vec.from_array([payload]))])
        var nested_tags = Set<u128>()
        let _ = nested_tags.insert(0u128)
        let nested = if mode == 2u8 { present(Enumeration(EnumRepresentation.Native, take nested_tags,
            alloc.vec.from_array([VariantFields(1usize, alloc.vec.from_array([held]))]), true, span)) } else { none }
        let enums = alloc.vec.from_array([present(Enumeration(EnumRepresentation.Native, take tags, take variants, copyable, span)),
            take nested])
        var code = alloc.vec.from_array([
            Instruction(Operation.Construct(child, List<usize>()), span),
            Instruction(Operation.ConstructVariant(owner, 0usize, alloc.vec.from_array([0usize])), span),
            Instruction(Operation.InitOwned(0usize, 1usize), span)
        ])
        if mode == 1u8 { code.push(Instruction(Operation.ConstructVariant(owner, 0usize, alloc.vec.from_array([0usize])), span)) }
        code.push(Instruction(Operation.DropOwned(0usize), span))
        let result = code.len()
        code.push(Instruction(Operation.Unit, span))
        let function = Function(List<DataType>(), unit,
            alloc.vec.from_array([Block(List<DataType>(), take code, Terminator.Return(result), span)]),
            span, InlineHint.Default, false, false, none, none, none, alloc.vec.from_array([OwnedRoot(held, none)]))
        let products = alloc.vec.from_array([present(Product(List<DataType>(), span, false, none, false, none))])
        let program = Program(alloc.vec.from_array([Module(alloc.vec.from_array([take function]), take products, take enums)]),
            none, List<CallableSignature>(), List<StaticArray>(), List<StaticStorage>(), List<nylon_types.ErasedShape>(), take store)
        match take capture verify(take program) {
            success(_) => assert(mode == 0u8, "admitted repeated transfer or recursive payload layout"),
            failure(error) => {
                let expected = match error.violation {
                    Violation.Ownership => mode == 1u8,
                    Violation.Enumeration => mode == 2u8,
                    _ => false,
                }
                assert(expected, "unexpected enum verification failure")
            },
        }
    }
}

@test
fn read_variant_payload_cannot_outlive_its_root(): Unit {
    let span = Span(0, 0, 0)
    let scalar = DataType.from_scalar(Scalar.I32)
    let leaf = ProductId(0usize, 0usize)
    let wrapper = ProductId(0usize, 1usize)
    let id = EnumId(0usize, 0usize)
    for stale in [false, true] {
        var store = nylon_types.TypeStore.new()
        let leaf_tid = store.declare_product(b"Leaf".to_vec(), false)
        store.register_native_product(leaf, leaf_tid)
        let wrapper_tid = store.declare_product(b"Wrapper".to_vec(), false)
        store.register_native_product(wrapper, wrapper_tid)
        let id_tid = store.declare_product(b"E".to_vec(), false)
        store.register_native_enumeration(id, id_tid)
        store.intern_native_views()
        let ty = store.enumeration_data(id)
        let products = alloc.vec.from_array([
            present(Product(alloc.vec.from_array([scalar]), span, false, none, false, none)),
            present(Product(alloc.vec.from_array([ty]), span, false, none, false, none))
        ])
        var tags = Set<u128>()
        let _ = tags.insert(0u128)
        let enums = alloc.vec.from_array([present(Enumeration(EnumRepresentation.Native, take tags,
            alloc.vec.from_array([VariantFields(1usize, alloc.vec.from_array([store.product_data(leaf)]))]), false, span))])
        let entry = Block(List<DataType>(), alloc.vec.from_array([
            Instruction(Operation.Integer(Scalar.I32, 42u128), span),
            Instruction(Operation.Construct(leaf, alloc.vec.from_array([0usize])), span),
            Instruction(Operation.ConstructVariant(id, 0usize, alloc.vec.from_array([1usize])), span),
            Instruction(Operation.Construct(wrapper, alloc.vec.from_array([2usize])), span),
            Instruction(Operation.InitOwned(0usize, 3usize), span),
            Instruction(Operation.BorrowOwned(0usize, false), span),
            Instruction(Operation.ProjectStorage(wrapper, 0usize, 5usize), span),
        ]), Terminator.BranchReadVariant(id, 0usize, 6usize,
            Edge(1usize, List<usize>()), Edge(2usize, List<usize>())), span)
        let loan = store.place(Pointee.Product(leaf), PointerAccess.Read)
        let relay = if stale { alloc.vec.from_array([
            Instruction(Operation.DropOwned(0usize), span),
            Instruction(Operation.Integer(Scalar.I32, 0u128), span),
            Instruction(Operation.Construct(leaf, alloc.vec.from_array([2usize])), span),
            Instruction(Operation.ConstructVariant(id, 0usize, alloc.vec.from_array([3usize])), span),
            Instruction(Operation.Construct(wrapper, alloc.vec.from_array([4usize])), span),
            Instruction(Operation.InitOwned(0usize, 5usize), span),
        ]) } else { List<Instruction>() }
        let projected = Block(alloc.vec.from_array([loan]), take relay,
            Terminator.Jump(Edge(3usize, alloc.vec.from_array([0usize]))), span)
        var body = List<Instruction>()
        body.push(Instruction(Operation.ProjectStorage(leaf, 0usize, 0usize), span))
        let field = body.len()
        body.push(Instruction(Operation.LoadStorage(field), span))
        body.push(Instruction(Operation.DropOwned(0usize), span))
        let arm = Block(alloc.vec.from_array([loan]), take body, Terminator.Return(field + 1usize), span)
        let fallback = Block(List<DataType>(), alloc.vec.from_array([
            Instruction(Operation.DropOwned(0usize), span), Instruction(Operation.Integer(Scalar.I32, 0u128), span)
        ]), Terminator.Return(1usize), span)
        let function = Function(List<DataType>(), scalar, alloc.vec.from_array([take entry, take projected, take fallback, take arm]), span,
            InlineHint.Default, false, false, none, none, none, alloc.vec.from_array([OwnedRoot(store.product_data(wrapper), none)]))
        let program = Program(alloc.vec.from_array([Module(alloc.vec.from_array([take function]), take products, take enums)]),
            none, List<CallableSignature>(), List<StaticArray>(), List<StaticStorage>(), List<nylon_types.ErasedShape>(), take store)
        match take capture verify(take program) {
            success(_) => assert(!stale, "admitted payload access after dropping its root"),
            failure(error) => {
                let Violation.Ownership = error.violation else { core.panic.panic("unexpected read projection violation") }
                assert(stale, "rejected a live read projection")
            },
        }
    }
}

@test
fn verify_store_datatype_and_ext_roundtrip(): Unit {
    let span = Span(1u32, 0u32, 1u32)
    let ty = DataType.Store(nylon_types.TypeId.i64())
    let encoded = ExtOp.make(0u8, ty, 0usize)
    assert(encoded.type_kind == 82u8, "ExtOp.encode_type must preserve DataType.Store tag 82")
    assert(encoded.scalar.is(Scalar.I64), "ExtOp.encode_type must retain scalar metadata for DataType.Store scalars")
    assert(encoded.decode_type().is(ty), "ExtOp must round-trip DataType.Store")
    var pstore = nylon_types.TypeStore.new()
    let prod_tid = pstore.declare_product(b"StoreProd".to_vec(), true)
    let prod_ty = DataType.Store(prod_tid)
    let encoded_prod = ExtOp.make(0u8, prod_ty, 0usize)
    assert(encoded_prod.type_kind == 82u8, "ExtOp.encode_type must use tag 82 for non-scalar DataType.Store")
    assert(encoded_prod.decode_type().is(prod_ty), "ExtOp must round-trip non-scalar DataType.Store")
    let block = Block(List<DataType>(), alloc.vec.from_array([Instruction(Operation.Parameter(0usize), span)]),
        Terminator.Return(0usize), span)
    let ok_fn = Function(alloc.vec.from_array([ty]), ty, alloc.vec.from_array([take block]), span,
        InlineHint.Default, false, false, none, none, none, List<OwnedRoot>())
    let ok_prog = Program(alloc.vec.from_array([Module(alloc.vec.from_array([take ok_fn]), List<Product?>(), List<Enumeration?>())]),
        none, List<CallableSignature>(), List<StaticArray>(), List<StaticStorage>(), List<nylon_types.ErasedShape>(), nylon_types.TypeStore.new())
    match take capture verify(take ok_prog) {
        success(_) => {},
        failure(_) => core.panic.panic("valid DataType.Store failed verification")
    }
    let bad = DataType.Store(nylon_types.TypeId(9999u32))
    let bad_block = Block(List<DataType>(), alloc.vec.from_array([Instruction(Operation.Parameter(0usize), span)]),
        Terminator.Return(0usize), span)
    let bad_fn = Function(alloc.vec.from_array([bad]), bad, alloc.vec.from_array([take bad_block]), span,
        InlineHint.Default, false, false, none, none, none, List<OwnedRoot>())
    let bad_prog = Program(alloc.vec.from_array([Module(alloc.vec.from_array([take bad_fn]), List<Product?>(), List<Enumeration?>())]),
        none, List<CallableSignature>(), List<StaticArray>(), List<StaticStorage>(), List<nylon_types.ErasedShape>(), nylon_types.TypeStore.new())
    let failure(err) = take capture verify(take bad_prog) else {
        core.panic.panic("unknown TypeId in DataType.Store passed verification")
    }
    let Violation.Return = err.violation else { core.panic.panic("expected Return violation for unknown Store TypeId") }
}

@test
fn specialize_generic_function_const_param_and_queries(): Unit {
    let span = Span(0u32, 0u32, 1u32)
    var store = nylon_types.TypeStore.new()
    let param_t = store.declare_parameter(b"T".to_vec(), true, true)
    let param_n = store.declare_const_parameter(b"N".to_vec(), nylon_types.TypeId.usize())

    // Template function 0: fn sized<T, const N: usize>(x: T): usize { N }
    var t_locals = List<super.borrow_ir.BorrowLocal>()
    t_locals.push(super.borrow_ir.BorrowLocal(b"x".to_vec(), param_t, false, span,
        nylon_types.store.records.ParameterMode.Value, 0usize, 0u32, false, 0usize))
    var t_insts = List<super.borrow_ir.BorrowInstruction>()
    let c_val = super.borrow_ir.BorrowValue(present(0usize), nylon_types.TypeId.usize(), super.borrow_ir.ValueAccess.Owned)
    t_insts.push(super.borrow_ir.BorrowInstruction(super.borrow_ir.BorrowOp.Constant, c_val, List<super.borrow_ir.BorrowValue>(),
        none, none, span, 0usize, List<usize>(), none, List<u8>(), 0i64, List<nylon_types.TypeId>(),
        nylon_types.TypeId.unknown(), false, param_n, nylon_types.TypeId.unknown(), none))
    var t_blocks = List<super.borrow_ir.BorrowBlock>()
    t_blocks.push(super.borrow_ir.BorrowBlock(take t_insts,
        super.borrow_ir.BorrowTerminator(super.borrow_ir.BorrowExit.Return, present(c_val), 0usize, 0usize, span)))
    var t_scopes = List<usize?>()
    t_scopes.push(none)
    var t_gparams = List<nylon_types.TypeId>()
    t_gparams.push(param_t)
    t_gparams.push(param_n)
    let template_fn = super.borrow_ir.BorrowFunction(b"sized".to_vec(), nylon_types.TypeId.usize(), 1usize,
        take t_locals, take t_blocks, take t_scopes, List<usize>(), List<usize>(), List<super.borrow_ir.WithinFlow>(),
        false, false, false, false, span, 1usize, nylon_types.TypeId.unknown(), none, List<usize>(), false,
        take t_gparams, List<usize>(), false)

    // Entry function 1: calls sized<i32, 8>(0) twice (must deduplicate) and sized<u64, 4>(0)
    let c8 = store.constant(nylon_types.TypeId.usize(), 8i64)
    let c4 = store.constant(nylon_types.TypeId.usize(), 4i64)
    var e_insts = List<super.borrow_ir.BorrowInstruction>()
    let arg_i32 = super.borrow_ir.BorrowValue(present(0usize), nylon_types.TypeId.i32(), super.borrow_ir.ValueAccess.Owned)
    let res1 = super.borrow_ir.BorrowValue(present(1usize), nylon_types.TypeId.usize(), super.borrow_ir.ValueAccess.Owned)
    let res2 = super.borrow_ir.BorrowValue(present(2usize), nylon_types.TypeId.usize(), super.borrow_ir.ValueAccess.Owned)
    let arg_u64 = super.borrow_ir.BorrowValue(present(3usize), nylon_types.TypeId.u64(), super.borrow_ir.ValueAccess.Owned)
    let res3 = super.borrow_ir.BorrowValue(present(4usize), nylon_types.TypeId.usize(), super.borrow_ir.ValueAccess.Owned)
    var args_a1 = List<nylon_types.TypeId>(); args_a1.push(nylon_types.TypeId.i32())
    { let copied = c8; args_a1.push(copied) }
    var args_a2 = List<nylon_types.TypeId>(); args_a2.push(nylon_types.TypeId.i32()); args_a2.push(c8)
    var args_b = List<nylon_types.TypeId>(); args_b.push(nylon_types.TypeId.u64()); args_b.push(c4)
    var ops1 = List<super.borrow_ir.BorrowValue>()
    { let copied = arg_i32; ops1.push(copied) }
    var ops2 = List<super.borrow_ir.BorrowValue>()
    { let copied = arg_i32; ops2.push(copied) }
    var ops3 = List<super.borrow_ir.BorrowValue>()
    { let copied = arg_u64; ops3.push(copied) }
    e_insts.push(super.borrow_ir.BorrowInstruction(super.borrow_ir.BorrowOp.Constant, arg_i32, List<super.borrow_ir.BorrowValue>(),
        none, none, span, 0usize, List<usize>(), none, List<u8>(), 0i64, List<nylon_types.TypeId>(),
        nylon_types.TypeId.unknown(), true, nylon_types.TypeId.unknown(), nylon_types.TypeId.unknown(), none))
    e_insts.push(super.borrow_ir.BorrowInstruction(super.borrow_ir.BorrowOp.Call, res1, take ops1, none, present(0usize),
        span, 0usize, List<usize>(), none, List<u8>(), 0i64, take args_a1, nylon_types.TypeId.unknown(), false,
        nylon_types.TypeId.unknown(), nylon_types.TypeId.unknown(), none))
    e_insts.push(super.borrow_ir.BorrowInstruction(super.borrow_ir.BorrowOp.Call, res2, take ops2, none, present(0usize),
        span, 0usize, List<usize>(), none, List<u8>(), 0i64, take args_a2, nylon_types.TypeId.unknown(), false,
        nylon_types.TypeId.unknown(), nylon_types.TypeId.unknown(), none))
    e_insts.push(super.borrow_ir.BorrowInstruction(super.borrow_ir.BorrowOp.Constant, arg_u64, List<super.borrow_ir.BorrowValue>(),
        none, none, span, 0usize, List<usize>(), none, List<u8>(), 0i64, List<nylon_types.TypeId>(),
        nylon_types.TypeId.unknown(), true, nylon_types.TypeId.unknown(), nylon_types.TypeId.unknown(), none))
    e_insts.push(super.borrow_ir.BorrowInstruction(super.borrow_ir.BorrowOp.Call, res3, take ops3, none, present(0usize),
        span, 0usize, List<usize>(), none, List<u8>(), 0i64, take args_b, nylon_types.TypeId.unknown(), false,
        nylon_types.TypeId.unknown(), nylon_types.TypeId.unknown(), none))
    var e_blocks = List<super.borrow_ir.BorrowBlock>()
    e_blocks.push(super.borrow_ir.BorrowBlock(take e_insts,
        super.borrow_ir.BorrowTerminator(super.borrow_ir.BorrowExit.Return, present(res3), 0usize, 0usize, span)))
    var e_scopes = List<usize?>()
    e_scopes.push(none)
    let entry_fn = super.borrow_ir.BorrowFunction(b"main".to_vec(), nylon_types.TypeId.usize(), 0usize,
        List<super.borrow_ir.BorrowLocal>(), take e_blocks, take e_scopes, List<usize>(), List<usize>(),
        List<super.borrow_ir.WithinFlow>(), false, false, false, false, span, 5usize, nylon_types.TypeId.unknown(),
        none, List<usize>(), false, List<nylon_types.TypeId>(), List<usize>(), true)

    var fns = List<super.borrow_ir.BorrowFunction>()
    fns.push(take template_fn)
    fns.push(take entry_fn)
    let src = super.borrow_ir.BorrowProgram(take fns, List<super.borrow_ir.BorrowStatic>(),
        List<super.borrow_ir.Destructor>(), present(1usize))

    var queries = super.specialize.SpecializationQueries.new()
    let out = (take capture super.specialize.specialize_with_queries(src, mut store, mut queries)).or_panic()
    assert(out.functions.len() == 3usize, "expected main + 2 deduplicated generic specializations")
    let main_idx = out.entry.or_panic()
    let present(call1) = out.functions[main_idx].blocks[0usize].instructions[1usize].callee else {
        core.panic.panic("missing first specialized call target")
    }
    let present(call2) = out.functions[main_idx].blocks[0usize].instructions[2usize].callee else {
        core.panic.panic("missing second specialized call target")
    }
    let present(call3) = out.functions[main_idx].blocks[0usize].instructions[4usize].callee else {
        core.panic.panic("missing third specialized call target")
    }
    assert(call1 == call2, "identical generic instantiations must deduplicate")
    assert(call1 != call3, "distinct generic instantiations must produce distinct functions")
    assert(out.functions[call1].blocks[0usize].instructions[0usize].number == 8i64, "const param N=8 must evaluate to 8")
    assert(out.functions[call3].blocks[0usize].instructions[0usize].number == 4i64, "const param N=4 must evaluate to 4")
    assert(queries.instances.len() == 3usize, "SpecializationQueries must record specialized instances")
    assert(queries.cache_hits == 0usize, "first pass should have zero cache hits")
    let out2 = (take capture super.specialize.specialize_with_queries(src, mut store, mut queries)).or_panic()
    assert(out2.functions.len() == 3usize, "cached second pass must preserve all 3 functions")
    assert(queries.cache_hits == 3usize, "second pass must reuse all 3 cached instances")
    var changed_fns = List<usize>(); changed_fns.push(0usize)
    queries.invalidate(changed_fns.as_slice(), List<nylon_types.TypeId>().as_slice())
    assert(queries.instances.len() == 1usize, "invalidate must evict instances of modified template 0")
}

@test
fn specialize_neutralizes_never_and_builds_callable_adapter(): Unit {
    let span = Span(0u32, 0u32, 1u32)
    var store = nylon_types.TypeStore.new()

    // Function returning Never: fn diverge(): Never { unreachable }
    var d_blocks = List<super.borrow_ir.BorrowBlock>()
    d_blocks.push(super.borrow_ir.BorrowBlock(List<super.borrow_ir.BorrowInstruction>(),
        super.borrow_ir.BorrowTerminator(super.borrow_ir.BorrowExit.Unreachable, none, 0usize, 0usize, span)))
    var d_scopes = List<usize?>(); d_scopes.push(none)
    let diverge_fn = super.borrow_ir.BorrowFunction(b"diverge".to_vec(), nylon_types.TypeId.never(), 0usize,
        List<super.borrow_ir.BorrowLocal>(), take d_blocks, take d_scopes, List<usize>(), List<usize>(),
        List<super.borrow_ir.WithinFlow>(), false, false, false, false, span, 0usize, nylon_types.TypeId.unknown(),
        none, List<usize>(), false, List<nylon_types.TypeId>(), List<usize>(), false)

    // Expected callable type: fn() -> i32; adapter must call diverge and terminate as Unreachable.
    var expected_desc = nylon_types.store.records.CallableType.new()
    expected_desc.result = nylon_types.TypeId.i32()
    expected_desc.abi_result = nylon_types.TypeId.i32()
    let expected_ty = store.callable_type(take expected_desc)
    let adapter = super.specialize.callable_adapter(mut store, diverge_fn, 0usize, expected_ty)
    assert(adapter.result.same(nylon_types.TypeId.i32()), "adapter result must match expected callable")
    let super.borrow_ir.BorrowExit.Unreachable = adapter.blocks[0usize].exit.kind else {
        core.panic.panic("adapter wrapping Never-returning target must terminate as Unreachable")
    }
}

@test
fn verify_va_list_ext_ops(): Unit {
    let span = Span(1u32, 0u32, 1u32)
    let unit = DataType.from_scalar(Scalar.Unit)
    for mode in [0u8, 1u8, 2u8, 3u8] {
        var store = nylon_types.TypeStore.new()
        store.intern_native_views()
        let ptr = store.thin_pointer(nylon_types.ThinPointer(PointerAccess.Mut, Pointee.Scalar(Scalar.U8)))
        let insts = alloc.vec.from_array([
            Instruction(Operation.Parameter(0usize), span),
            Instruction(Operation.Parameter(1usize), span),
            Instruction(Operation.Ext(ExtOp.make(50u8, unit, 0usize)), span),
            Instruction(Operation.Ext(ExtOp.make(51u8, DataType.from_scalar(if mode == 1u8 { Scalar.U8 } else { Scalar.I32 }), 0usize)), span),
            Instruction(Operation.Ext(ExtOp.make(52u8, unit, if mode == 2u8 { 0usize } else { 1usize }, 0usize, 0usize, if mode == 3u8 { 1u8 } else { 0u8 })), span),
            Instruction(Operation.Ext(ExtOp.make(53u8, unit, 0usize)), span)
        ])
        let block = Block(List<DataType>(), take insts, Terminator.Return(5usize), span)
        let func = Function(alloc.vec.from_array([ptr, ptr]), unit, alloc.vec.from_array([take block]), span,
            InlineHint.Default, false, false, none, none, none, List<OwnedRoot>())
        let prog = Program(alloc.vec.from_array([Module(alloc.vec.from_array([take func]), List<Product?>(), List<Enumeration?>())]),
            none, List<CallableSignature>(), List<StaticArray>(), List<StaticStorage>(), List<nylon_types.ErasedShape>(), take store)
        match take capture verify(take prog) {
            success(_) => assert(mode == 0u8, "invalid va_* ExtOp must fail verification"),
            failure(err) => {
                assert(mode != 0u8, "valid va_* ExtOp sequence must pass verification")
                let Violation.Operand = err.violation else { core.panic.panic("expected Operand violation for invalid va_* op") }
            }
        }
    }
}

@test
fn verify_overflow_ext_second_field_must_be_bool(): Unit {
    let span = Span(1u32, 0u32, 1u32)
    for bad_second in [false, true] {
        var store = nylon_types.TypeStore.new()
        let pair_id = ProductId(0usize, 0usize)
        let pair_tid = store.declare_product(b"OverflowPair".to_vec(), true)
        store.register_native_product(pair_id, pair_tid)
        let pair_ty = store.product_data(pair_id)
        let second_ty = DataType.from_scalar(if bad_second { Scalar.I32 } else { Scalar.Bool })
        let products = alloc.vec.from_array([present(Product(alloc.vec.from_array([DataType.from_scalar(Scalar.I32), second_ty]),
            span, false, none, true, none))])
        let insts = alloc.vec.from_array([
            Instruction(Operation.Integer(Scalar.I32, 1u128), span),
            Instruction(Operation.Integer(Scalar.I32, 2u128), span),
            Instruction(Operation.Ext(ExtOp.make(9u8, pair_ty, 0usize, 1usize, 0usize, 1u8)), span)
        ])
        let block = Block(List<DataType>(), take insts, Terminator.Return(2usize), span)
        let func = Function(List<DataType>(), pair_ty, alloc.vec.from_array([take block]), span,
            InlineHint.Default, false, false, none, none, none, List<OwnedRoot>())
        let prog = Program(alloc.vec.from_array([Module(alloc.vec.from_array([take func]), take products, List<Enumeration?>())]),
            none, List<CallableSignature>(), List<StaticArray>(), List<StaticStorage>(), List<nylon_types.ErasedShape>(), take store)
        match take capture verify(take prog) {
            success(_) => assert(!bad_second, "overflow ExtOp with non-bool second field must fail"),
            failure(err) => {
                assert(bad_second, "overflow ExtOp with (i32, bool) must pass")
                let Violation.Operand = err.violation else { core.panic.panic("expected Operand violation for bad overflow tuple") }
            }
        }
    }
}

@test
fn borrow_views_detects_native_erased_and_backing_views(): Unit {
    var store = nylon_types.TypeStore.new()
    store.intern_native_views()
    let erased_tid = store.register_native_erased(0usize)
    let param_text = store.text_data(SliceBacking.Parameter(0usize)).id()
    let static_text = store.text_data(SliceBacking.Static).id()
    let param_bytes = store.mutable_bytes(SliceBacking.Parameter(0usize)).id()
    assert(!super.borrow_views.view_paths(erased_tid, store).is_empty(), "native erased type must be treated as view/hidden payload")
    assert(!super.borrow_views.view_paths(param_text, store).is_empty(), "parameter-backed text must be treated as borrowed view")
    assert(!super.borrow_views.view_paths(param_bytes, store).is_empty(), "parameter-backed mutable bytes must be treated as borrowed view")
    assert(super.borrow_views.static_view(store, static_text), "static text must be recognized as a static view")
    assert(!super.borrow_views.static_view(store, param_text), "parameter-backed text must not be static")
    assert(super.borrow_views.only_static_views(static_text, store), "static text must satisfy only_static_views")
    assert(!super.borrow_views.only_static_views(param_text, store), "parameter-backed text must fail only_static_views")
}

@test
fn cyclic_blocks_detects_self_loops_and_scc_cycles(): Unit {
    let span = Span(0u32, 0u32, 1u32)
    // 0 -> 1 (entry), 1 <-> 2 (2-node cycle), 1 -> 3 (self-loop), 3 -> 4 (exit)
    var blocks = List<super.borrow_ir.BorrowBlock>()
    blocks.push(super.borrow_ir.BorrowBlock(List<super.borrow_ir.BorrowInstruction>(),
        super.borrow_ir.BorrowTerminator(super.borrow_ir.BorrowExit.Jump, none, 1usize, 0usize, span)))
    blocks.push(super.borrow_ir.BorrowBlock(List<super.borrow_ir.BorrowInstruction>(),
        super.borrow_ir.BorrowTerminator(super.borrow_ir.BorrowExit.Branch, none, 2usize, 3usize, span)))
    blocks.push(super.borrow_ir.BorrowBlock(List<super.borrow_ir.BorrowInstruction>(),
        super.borrow_ir.BorrowTerminator(super.borrow_ir.BorrowExit.Jump, none, 1usize, 0usize, span)))
    blocks.push(super.borrow_ir.BorrowBlock(List<super.borrow_ir.BorrowInstruction>(),
        super.borrow_ir.BorrowTerminator(super.borrow_ir.BorrowExit.Branch, none, 3usize, 4usize, span)))
    blocks.push(super.borrow_ir.BorrowBlock(List<super.borrow_ir.BorrowInstruction>(),
        super.borrow_ir.BorrowTerminator(super.borrow_ir.BorrowExit.Return, none, 0usize, 0usize, span)))
    var scopes = List<usize?>(); scopes.push(none)
    let func = super.borrow_ir.BorrowFunction(b"cfg".to_vec(), nylon_types.TypeId.unit(), 0usize,
        List<super.borrow_ir.BorrowLocal>(), take blocks, take scopes, List<usize>(), List<usize>(),
        List<super.borrow_ir.WithinFlow>(), false, false, false, false, span, 0usize,
        nylon_types.TypeId.unknown(), none, List<usize>(), false, List<nylon_types.TypeId>(), List<usize>(), false)
    let cyclic = super.borrow_flow.cyclic_blocks(func)
    assert(!cyclic[0usize], "entry block 0 is acyclic")
    assert(cyclic[1usize], "block 1 is part of 2-block cycle")
    assert(cyclic[2usize], "block 2 is part of 2-block cycle")
    assert(cyclic[3usize], "block 3 has a direct self-loop")
    assert(!cyclic[4usize], "exit block 4 is acyclic")
}

@test
fn verify_ext_pointer_offset_atomic_field_store_and_fat_ptr_rules(): Unit {
    let span = Span(1u32, 0u32, 1u32)
    let unit = DataType.from_scalar(Scalar.Unit)
    // ExtOp(4) accepts inbounds and wrapping offsets.
    for flag in [0u8, 1u8, 2u8, 3u8, 4u8] {
        var store = nylon_types.TypeStore.new()
        store.intern_native_views()
        let ptr = store.thin_pointer(nylon_types.ThinPointer(PointerAccess.Mut, Pointee.Scalar(Scalar.U8)))
        let insts = alloc.vec.from_array([
            Instruction(Operation.Parameter(0usize), span),
            Instruction(Operation.Integer(Scalar.Isize, 1u128), span),
            Instruction(Operation.Ext(ExtOp.make(4u8, DataType.from_scalar(Scalar.U8), 0usize, 1usize, 0usize, flag)), span)
        ])
        let block = Block(List<DataType>(), take insts, Terminator.Return(2usize), span)
        let func = Function(alloc.vec.from_array([ptr]), ptr, alloc.vec.from_array([take block]), span,
            InlineHint.Default, false, false, none, none, none, List<OwnedRoot>())
        let prog = Program(alloc.vec.from_array([Module(alloc.vec.from_array([take func]), List<Product?>(), List<Enumeration?>())]),
            none, List<CallableSignature>(), List<StaticArray>(), List<StaticStorage>(), List<nylon_types.ErasedShape>(), take store)
        match take capture verify(take prog) {
            success(_) => assert(flag <= 1u8, "ExtOp(4) must reject flags > 1"),
            failure(_) => assert(flag > 1u8, "ExtOp(4) must accept flags 0..=1")
        }
    }
    // F41: Reject 128-bit atomic load.
    {
        var store = nylon_types.TypeStore.new()
        store.intern_native_views()
        let place128 = store.place(Pointee.Scalar(Scalar.U128), PointerAccess.Mut)
        let insts = alloc.vec.from_array([
            Instruction(Operation.Parameter(0usize), span),
            Instruction(Operation.AtomicOrder(nylon_types.AtomicOrdering.SeqCst), span),
            Instruction(Operation.AtomicLoad(0usize, 1usize), span)
        ])
        let block = Block(List<DataType>(), take insts, Terminator.Return(2usize), span)
        let func = Function(alloc.vec.from_array([place128]), DataType.from_scalar(Scalar.U128), alloc.vec.from_array([take block]), span,
            InlineHint.Default, false, false, none, none, none, List<OwnedRoot>())
        let prog = Program(alloc.vec.from_array([Module(alloc.vec.from_array([take func]), List<Product?>(), List<Enumeration?>())]),
            none, List<CallableSignature>(), List<StaticArray>(), List<StaticStorage>(), List<nylon_types.ErasedShape>(), take store)
        let failure(err) = take capture verify(take prog) else { core.panic.panic("128-bit atomic load must fail") }
        let Violation.Operand = err.violation else { core.panic.panic("expected Operand violation for 128-bit atomic") }
    }
    // F46: Reject ExtOp(17) field store with mismatched value type.
    {
        var store = nylon_types.TypeStore.new()
        let pid = ProductId(0usize, 0usize)
        let tid = store.declare_product(b"Boxed".to_vec(), true)
        store.register_native_product(pid, tid)
        store.intern_native_views()
        let products = alloc.vec.from_array([present(Product(alloc.vec.from_array([DataType.from_scalar(Scalar.I32)]),
            span, false, none, true, none))])
        let place = store.place(Pointee.Product(pid), PointerAccess.Mut)
        let insts = alloc.vec.from_array([
            Instruction(Operation.Parameter(0usize), span),
            Instruction(Operation.Boolean(true), span),
            Instruction(Operation.Ext(ExtOp(17u8, 0u8, 0u8, Scalar.Unit, 0usize, 0usize, 0usize, 1usize, 0usize)), span)
        ])
        let block = Block(List<DataType>(), take insts, Terminator.Return(2usize), span)
        let func = Function(alloc.vec.from_array([place]), unit, alloc.vec.from_array([take block]), span,
            InlineHint.Default, false, false, none, none, none, List<OwnedRoot>())
        let prog = Program(alloc.vec.from_array([Module(alloc.vec.from_array([take func]), take products, List<Enumeration?>())]),
            none, List<CallableSignature>(), List<StaticArray>(), List<StaticStorage>(), List<nylon_types.ErasedShape>(), take store)
        let failure(err) = take capture verify(take prog) else { core.panic.panic("ExtOp(17) mismatched field store must fail") }
        let Violation.Operand = err.violation else { core.panic.panic("expected Operand violation for mismatched field store") }
    }
    // F47: Reject ExtOp(8) fat pointer construction with non-usize length.
    {
        var store = nylon_types.TypeStore.new()
        store.intern_native_views()
        let ptr = store.thin_pointer(nylon_types.ThinPointer(PointerAccess.Read, Pointee.Scalar(Scalar.U8)))
        let slice_ty = store.text_data(SliceBacking.Anonymous)
        let insts = alloc.vec.from_array([
            Instruction(Operation.Parameter(0usize), span),
            Instruction(Operation.Integer(Scalar.I32, 4u128), span),
            Instruction(Operation.Ext(ExtOp.make(8u8, slice_ty, 0usize, 1usize)), span)
        ])
        let block = Block(List<DataType>(), take insts, Terminator.Return(2usize), span)
        let func = Function(alloc.vec.from_array([ptr]), slice_ty, alloc.vec.from_array([take block]), span,
            InlineHint.Default, false, false, none, none, none, List<OwnedRoot>())
        let prog = Program(alloc.vec.from_array([Module(alloc.vec.from_array([take func]), List<Product?>(), List<Enumeration?>())]),
            none, List<CallableSignature>(), List<StaticArray>(), List<StaticStorage>(), List<nylon_types.ErasedShape>(), take store)
        let failure(err) = take capture verify(take prog) else { core.panic.panic("ExtOp(8) with i32 length must fail") }
        let Violation.Operand = err.violation else { core.panic.panic("expected Operand violation for non-usize slice length") }
    }
}

@test
fn verify_ownership_hardening_slice_branch_join_ext_and_cell_coercion(): Unit {
    let span = Span(1u32, 0u32, 1u32)
    let unit = DataType.from_scalar(Scalar.Unit)
    // F22: Reject SliceLiteral duplicating the same owned operand slot.
    {
        var store = nylon_types.TypeStore.new()
        let pid = ProductId(0usize, 0usize)
        let tid = store.declare_product(b"OwnedItem".to_vec(), false)
        store.register_native_product(pid, tid)
        let _ = store.backing_view(SliceBacking.Anonymous, SliceElement.Product(pid))
        let owned_ty = store.product_data(pid)
        let products = alloc.vec.from_array([present(Product(alloc.vec.from_array([DataType.from_scalar(Scalar.I32)]),
            span, false, none, false, none))])
        let insts = alloc.vec.from_array([
            Instruction(Operation.MoveOwned(0usize), span),
            Instruction(Operation.SliceLiteral(SliceElement.Product(pid), alloc.vec.from_array([0usize, 0usize])), span),
            Instruction(Operation.Unit, span)
        ])
        let block = Block(List<DataType>(), take insts, Terminator.Return(2usize), span)
        let func = Function(alloc.vec.from_array([owned_ty]), unit, alloc.vec.from_array([take block]), span,
            InlineHint.Default, false, false, none, none, none, alloc.vec.from_array([OwnedRoot(owned_ty, present(0usize))]))
        let prog = Program(alloc.vec.from_array([Module(alloc.vec.from_array([take func]), take products, List<Enumeration?>())]),
            none, List<CallableSignature>(), List<StaticArray>(), List<StaticStorage>(), List<nylon_types.ErasedShape>(), take store)
        let failure(err) = take capture verify(take prog) else { core.panic.panic("SliceLiteral duplicating owned slot must fail") }
        let Violation.Ownership = err.violation else { core.panic.panic("expected Ownership violation for duplicate owned SliceLiteral") }
    }
    // F43: Reject Branch where one edge consumes owned SSA value and sibling edge leaks it.
    {
        var store = nylon_types.TypeStore.new()
        let pid = ProductId(0usize, 0usize)
        let tid = store.declare_product(b"OwnedItem".to_vec(), false)
        store.register_native_product(pid, tid)
        let owned_ty = store.product_data(pid)
        let products = alloc.vec.from_array([present(Product(alloc.vec.from_array([DataType.from_scalar(Scalar.I32)]),
            span, false, none, false, none))])
        let b0 = Block(List<DataType>(), alloc.vec.from_array([
            Instruction(Operation.Parameter(1usize), span),
            Instruction(Operation.MoveOwned(0usize), span)
        ]), Terminator.Branch(0usize, Edge(1usize, alloc.vec.from_array([1usize])), Edge(2usize, List<usize>())), span)
        let b1 = Block(alloc.vec.from_array([owned_ty]), alloc.vec.from_array([
            Instruction(Operation.Ext(ExtOp.make(24u8, owned_ty, 0usize)), span),
            Instruction(Operation.Unit, span)
        ]), Terminator.Return(2usize), span)
        let b2 = Block(List<DataType>(), alloc.vec.from_array([Instruction(Operation.Unit, span)]), Terminator.Return(0usize), span)
        let func = Function(alloc.vec.from_array([owned_ty, DataType.from_scalar(Scalar.Bool)]), unit,
            alloc.vec.from_array([take b0, take b1, take b2]), span, InlineHint.Default, false, false, none, none, none,
            alloc.vec.from_array([OwnedRoot(owned_ty, present(0usize))]))
        let prog = Program(alloc.vec.from_array([Module(alloc.vec.from_array([take func]), take products, List<Enumeration?>())]),
            none, List<CallableSignature>(), List<StaticArray>(), List<StaticStorage>(), List<nylon_types.ErasedShape>(), take store)
        let failure(err) = take capture verify(take prog) else { core.panic.panic("branch edge leaking owned SSA value must fail") }
        let Violation.Ownership = err.violation else { core.panic.panic("expected Ownership violation for leaked sibling edge") }
    }
    // F45: Reject double-consume via ExtOp(24) forget.
    {
        var store = nylon_types.TypeStore.new()
        let pid = ProductId(0usize, 0usize)
        let tid = store.declare_product(b"OwnedItem".to_vec(), false)
        store.register_native_product(pid, tid)
        let owned_ty = store.product_data(pid)
        let products = alloc.vec.from_array([present(Product(alloc.vec.from_array([DataType.from_scalar(Scalar.I32)]),
            span, false, none, false, none))])
        let block = Block(List<DataType>(), alloc.vec.from_array([
            Instruction(Operation.MoveOwned(0usize), span),
            Instruction(Operation.Ext(ExtOp.make(24u8, owned_ty, 0usize)), span),
            Instruction(Operation.Ext(ExtOp.make(24u8, owned_ty, 0usize)), span),
            Instruction(Operation.Unit, span)
        ]), Terminator.Return(3usize), span)
        let func = Function(alloc.vec.from_array([owned_ty]), unit, alloc.vec.from_array([take block]), span,
            InlineHint.Default, false, false, none, none, none, alloc.vec.from_array([OwnedRoot(owned_ty, present(0usize))]))
        let prog = Program(alloc.vec.from_array([Module(alloc.vec.from_array([take func]), take products, List<Enumeration?>())]),
            none, List<CallableSignature>(), List<StaticArray>(), List<StaticStorage>(), List<nylon_types.ErasedShape>(), take store)
        let failure(err) = take capture verify(take prog) else { core.panic.panic("double ExtOp(24) forget must fail") }
        let Violation.Ownership = err.violation else { core.panic.panic("expected Ownership violation for double forget") }
    }
    // F26: Reject passing Read optional_cell(P0) to Mut pointer *mut P0.
    {
        var store = nylon_types.TypeStore.new()
        let pid = ProductId(0usize, 0usize)
        let tid = store.declare_product(b"CellTarget".to_vec(), false)
        store.register_native_product(pid, tid)
        store.intern_native_views()
        let products = alloc.vec.from_array([present(Product(alloc.vec.from_array([DataType.from_scalar(Scalar.I32)]),
            span, false, none, false, none))])
        let cell_read = store.optional_cell(pid, PointerAccess.Read)
        let mut_ptr = store.thin_pointer(nylon_types.ThinPointer(PointerAccess.Mut, Pointee.Product(pid)))
        let callee_block = Block(List<DataType>(), alloc.vec.from_array([Instruction(Operation.Unit, span)]), Terminator.Return(0usize), span)
        let callee = Function(alloc.vec.from_array([mut_ptr]), unit, alloc.vec.from_array([take callee_block]), span,
            InlineHint.Default, false, false, none, none, none, List<OwnedRoot>())
        let caller_block = Block(List<DataType>(), alloc.vec.from_array([
            Instruction(Operation.Parameter(0usize), span),
            Instruction(Operation.Call(FunctionId(0usize, 0usize), alloc.vec.from_array([0usize])), span)
        ]), Terminator.Return(1usize), span)
        let caller = Function(alloc.vec.from_array([cell_read]), unit, alloc.vec.from_array([take caller_block]), span,
            InlineHint.Default, false, false, none, none, none, List<OwnedRoot>())
        let prog = Program(alloc.vec.from_array([Module(alloc.vec.from_array([take callee, take caller]), take products, List<Enumeration?>())]),
            none, List<CallableSignature>(), List<StaticArray>(), List<StaticStorage>(), List<nylon_types.ErasedShape>(), take store)
        let failure(err) = take capture verify(take prog) else { core.panic.panic("Read optional_cell coerced to Mut pointer must fail") }
        let Violation.ArgumentType = err.violation else { core.panic.panic("expected ArgumentType violation for Read cell -> Mut pointer") }
    }
    // F42: SplitOwned must not rebind a Direct BorrowOwned alias when blocks.len() < fields.len().
    {
        var store = nylon_types.TypeStore.new()
        let child_id = ProductId(0usize, 0usize)
        let child_tid = store.declare_product(b"ChildOwned".to_vec(), false)
        store.register_native_product(child_id, child_tid)
        let parent_id = ProductId(0usize, 1usize)
        let parent_tid = store.declare_product(b"ParentOwned".to_vec(), false)
        store.register_native_product(parent_id, parent_tid)
        store.intern_native_views()
        let child_ty = store.product_data(child_id)
        let parent_ty = store.product_data(parent_id)
        let products = alloc.vec.from_array([
            present(Product(alloc.vec.from_array([DataType.from_scalar(Scalar.I32)]), span, false, none, false, none)),
            present(Product(alloc.vec.from_array([child_ty, child_ty]), span, false, none, false, none))
        ])
        let block = Block(List<DataType>(), alloc.vec.from_array([
            Instruction(Operation.BorrowOwned(0usize, false), span),
            Instruction(Operation.SplitOwned(parent_id, 0usize, alloc.vec.from_array([present(1usize), present(2usize)])), span),
            Instruction(Operation.ProjectStorage(parent_id, 0usize, 0usize), span),
            Instruction(Operation.DropOwned(1usize), span),
            Instruction(Operation.DropOwned(2usize), span),
            Instruction(Operation.Unit, span)
        ]), Terminator.Return(5usize), span)
        let func = Function(alloc.vec.from_array([parent_ty]), unit, alloc.vec.from_array([take block]), span,
            InlineHint.Default, false, false, none, none, none,
            alloc.vec.from_array([OwnedRoot(parent_ty, present(0usize)), OwnedRoot(child_ty, none), OwnedRoot(child_ty, none)]))
        let prog = Program(alloc.vec.from_array([Module(alloc.vec.from_array([take func]), take products, List<Enumeration?>())]),
            none, List<CallableSignature>(), List<StaticArray>(), List<StaticStorage>(), List<nylon_types.ErasedShape>(), take store)
        let failure(err) = take capture verify(take prog) else { core.panic.panic("SplitOwned must keep direct borrow invalidated") }
        let Violation.Ownership = err.violation else { core.panic.panic("expected Ownership violation for stale direct borrow after SplitOwned") }
    }
    // F44: CFG join must preserve ambiguous owned alias roots rather than dropping them.
    {
        var store = nylon_types.TypeStore.new()
        let pid = ProductId(0usize, 0usize)
        let tid = store.declare_product(b"OwnedItem".to_vec(), false)
        store.register_native_product(pid, tid)
        store.intern_native_views()
        let owned_ty = store.product_data(pid)
        let borrow_ty = store.place(Pointee.Product(pid), PointerAccess.Read)
        let products = alloc.vec.from_array([present(Product(alloc.vec.from_array([DataType.from_scalar(Scalar.I32)]),
            span, false, none, false, none))])
        let b0 = Block(List<DataType>(), alloc.vec.from_array([
            Instruction(Operation.Parameter(2usize), span),
            Instruction(Operation.BorrowOwned(0usize, false), span),
            Instruction(Operation.BorrowOwned(1usize, false), span)
        ]), Terminator.Branch(0usize, Edge(2usize, alloc.vec.from_array([1usize])), Edge(1usize, alloc.vec.from_array([2usize]))), span)
        let b1 = Block(alloc.vec.from_array([borrow_ty]), alloc.vec.from_array([
            Instruction(Operation.DropOwned(0usize), span),
            Instruction(Operation.LoadField(pid, 0usize, 0usize), span),
            Instruction(Operation.DropOwned(1usize), span),
            Instruction(Operation.Unit, span)
        ]), Terminator.Return(4usize), span)
        let b2 = Block(alloc.vec.from_array([borrow_ty]), List<Instruction>(),
            Terminator.Jump(Edge(1usize, alloc.vec.from_array([0usize]))), span)
        let func = Function(alloc.vec.from_array([owned_ty, owned_ty, DataType.from_scalar(Scalar.Bool)]), unit,
            alloc.vec.from_array([take b0, take b1, take b2]), span, InlineHint.Default, false, false, none, none, none,
            alloc.vec.from_array([OwnedRoot(owned_ty, present(0usize)), OwnedRoot(owned_ty, present(1usize))]))
        let prog = Program(alloc.vec.from_array([Module(alloc.vec.from_array([take func]), take products, List<Enumeration?>())]),
            none, List<CallableSignature>(), List<StaticArray>(), List<StaticStorage>(), List<nylon_types.ErasedShape>(), take store)
        let failure(err) = take capture verify(take prog) else { core.panic.panic("join block dropping one aliased root must fail") }
        let Violation.Ownership = err.violation else { core.panic.panic("expected Ownership violation for ambiguous joined alias") }
    }
}

@test
fn verify_enum_union_layout_does_not_sum_variant_payloads(): Unit {
    let span = Span(1u32, 0u32, 1u32)
    var store = nylon_types.TypeStore.new()
    let eid = EnumId(0usize, 0usize)
    let etid = store.declare_product(b"BigUnion".to_vec(), true)
    store.register_native_enumeration(eid, etid)
    let half = store.array_data(ScalarArray(Scalar.U8, 5000000000000000000usize))
    var tags = Set<u128>()
    let _ = tags.insert(0u128)
    let _ = tags.insert(1u128)
    let variants = alloc.vec.from_array([
        VariantFields(1usize, alloc.vec.from_array([half])),
        VariantFields(2usize, alloc.vec.from_array([half]))
    ])
    let enums = alloc.vec.from_array([present(Enumeration(EnumRepresentation.Native, take tags, take variants, true, span))])
    let block = Block(List<DataType>(), alloc.vec.from_array([Instruction(Operation.Unit, span)]), Terminator.Return(0usize), span)
    let func = Function(List<DataType>(), DataType.from_scalar(Scalar.Unit), alloc.vec.from_array([take block]), span,
        InlineHint.Default, false, false, none, none, none, List<OwnedRoot>())
    let prog = Program(alloc.vec.from_array([Module(alloc.vec.from_array([take func]), List<Product?>(), take enums)]),
        none, List<CallableSignature>(), List<StaticArray>(), List<StaticStorage>(), List<nylon_types.ErasedShape>(), take store)
    match take capture verify(take prog) {
        success(_) => {},
        failure(_) => core.panic.panic("two-variant enum fitting union layout must not overflow as summed product")
    }
}

