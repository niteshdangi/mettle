import alloc.vec.{ List, from_array }
import nylon_backend_llvm.{ CallerSite, EmitError, LinkError, OverflowChecks, caller_spans, emit_error_message, emit_error_span, emit_ir, link_executable }
import nylon_foundation.Span
import nylon_ir.{ Arithmetic, Block, Comparison, Edge, Enumeration, Function, FunctionId, Instruction, Module, Product,
    Operation, Program, Terminator, verify }
import nylon_types.{ DataType, InlineHint, Pointee, PointerAccess, ProductId, Scalar, ScalarArray }
import std.env
import std.ffi.os_str_from_text
import std.io
import std.io.Writer
import std.path.path_from_os_str

fn main(): i32 {
    let args = env.args_os()
    if args.len() == 1 { return cross_module() }
    if args.len() == 6 && args[1].as_os_str().same(os_str_from_text("link")) {
        return match take capture link_executable(path_from_os_str(args[2].as_os_str()),
            path_from_os_str(args[3].as_os_str()), path_from_os_str(args[4].as_os_str()),
            path_from_os_str(args[5].as_os_str())) {
            success(_) => 0,
            failure(LinkError.Io(error)) => {
                assert(error.kind().is(io.ErrorKind.NotFound), "expected missing Clang or runtime")
                2
            },
            failure(LinkError.Failed(status)) =>
                if let present(code) = status.code() { code }
                else if let present(signal) = status.signal() { 128 + signal }
                else { core.panic.panic("missing tool exit status") },
            failure(LinkError.UnsupportedHost) => 3
        }
    }
    if args.len() != 3 { return 1 }
    let mode = args[1].as_os_str()
    let checks = if mode.same(os_str_from_text("on")) { OverflowChecks.On }
        else if mode.same(os_str_from_text("off")) { OverflowChecks.Off }
        else { return 1 }
    let case = args[2].as_os_str()
    if case.same(os_str_from_text("add")) { return arithmetic(Arithmetic.Add, 2147483647, 1, checks) }
    if case.same(os_str_from_text("sub")) { return arithmetic(Arithmetic.Subtract, -2147483648, 1, checks) }
    if case.same(os_str_from_text("mul")) { return arithmetic(Arithmetic.Multiply, 1073741824, 3, checks) }
    if case.same(os_str_from_text("div")) { return arithmetic(Arithmetic.Divide, -85, 2, checks) }
    if case.same(os_str_from_text("rem")) { return arithmetic(Arithmetic.Remainder, -87, 45, checks) }
    if case.same(os_str_from_text("div-zero")) { return arithmetic(Arithmetic.Divide, 17, 0, checks) }
    if case.same(os_str_from_text("rem-zero")) { return arithmetic(Arithmetic.Remainder, 17, 0, checks) }
    if case.same(os_str_from_text("div-min")) { return arithmetic(Arithmetic.Divide, -2147483648, -1, checks) }
    if case.same(os_str_from_text("rem-min")) { return arithmetic(Arithmetic.Remainder, -2147483648, -1, checks) }
    if case.same(os_str_from_text("safe")) { return cross_module_checked(checks) }
    if case.same(os_str_from_text("cfg")) { return guarded_join(checks) }
    if case.same(os_str_from_text("product-storage")) { return product_storage(checks) }
    if case.same(os_str_from_text("foreign-callback")) { return foreign_callback(checks) }
    if case.same(os_str_from_text("diagnostics")) { return diagnostics(checks) }
    1
}

fn diagnostics(checks: OverflowChecks): i32 {
    let at = Span(3u32, 17u32, 23u32)
    var function = straight_line(List<Scalar>(), Scalar.I32, from_array([Instruction(Operation.Integer(Scalar.I32, 0u128), at)]), 0usize, at)
    function.track_caller = true
    let input = Program(from_array([Module(from_array([take function]), List<Product?>(), List<Enumeration?>())]),
        present(FunctionId(0usize, 0usize)), List<nylon_types.CallableSignature>(), List<nylon_ir.StaticArray>(),
        List<nylon_ir.StaticStorage>(), List<nylon_types.ErasedShape>(), nylon_types.TypeStore.new())
    let verified = (capture verify(take input)).or_panic()
    let spans = caller_spans(verified)
    assert(spans.len() == 1usize && spans[0usize].begin == at.begin && spans[0usize].end == at.end,
        "entry caller must preserve its function span")
    let failure(error) = take capture emit_ir(verified, checks, List<List<u8>>(), List<CallerSite>()) else {
        core.panic.panic("accepted missing caller site")
    }
    let EmitError.MissingCallerSite(found) = error else { core.panic.panic("wrong emission error") }
    assert(found.source == at.source && found.begin == at.begin && found.end == at.end, "emission lost the caller span")
    assert(emit_error_span(error).begin == at.begin && emit_error_message(error) == "cannot resolve caller location in the original source",
        "emission diagnostic lost its location or message")
    0
}

fn cross_module(): i32 { emit_cross_module(2147483647, -40, OverflowChecks.Off) }

fn cross_module_checked(checks: OverflowChecks): i32 { emit_cross_module(5, -28, checks) }

fn straight_line(take parameters: List<Scalar>, result: Scalar,
    take instructions: List<Instruction>, returned: usize, span: Span): Function {
    var types = List<DataType>()
    for parameter in take parameters { types.push(DataType.from_scalar(parameter)) }
    Function(take types, DataType.from_scalar(result),
        from_array([Block(List<DataType>(), take instructions, Terminator.Return(returned), span)]), span, InlineHint.Default, false, false, none, none, none,
        List<nylon_ir.OwnedRoot>())
}

fn foreign_callback(checks: OverflowChecks): i32 {
    let span = Span(1, 0, 1)
    let narrow = DataType.from_scalar(Scalar.I8)
    let contract = nylon_types.CallableSignature(from_array([narrow]), DataType.from_scalar(Scalar.I8), none, none, false, true, false)
    var store = nylon_types.TypeStore.new()
    let _ = store.define_native_callable(0usize, contract)
    let callback = store.callable_data(0usize)
    let step = Function(from_array([narrow]), narrow, from_array([Block(List<DataType>(), from_array([
        Instruction(Operation.Parameter(0usize), span),
        Instruction(Operation.Integer(Scalar.I8, 1u128), span),
        Instruction(Operation.Arithmetic(Arithmetic.Add, Scalar.I8, 0usize, 1usize), span)
    ]), Terminator.Return(2usize), span)]), span, InlineHint.Never, false, false,
        present(nylon_types.CSymbol(b"step".to_vec(), false, false)), none, none, List<nylon_ir.OwnedRoot>())
    let apply = Function(from_array([callback, narrow]), narrow, from_array([Block(List<DataType>(), from_array([
        Instruction(Operation.Parameter(0usize), span),
        Instruction(Operation.Parameter(1usize), span),
        Instruction(Operation.IndirectCall(0usize, 0usize, from_array([1usize]), false), span)
    ]), Terminator.Return(2usize), span)]), span, InlineHint.Never, false, false,
        none, none, none, List<nylon_ir.OwnedRoot>())
    let entry = straight_line(List<Scalar>(), Scalar.I32, from_array([
        Instruction(Operation.FunctionAddress(FunctionId(0usize, 1usize), 0usize), span),
        Instruction(Operation.Integer(Scalar.I8, 41u128), span),
        Instruction(Operation.Call(FunctionId(0usize, 2usize), from_array([0usize, 1usize])), span),
        Instruction(Operation.Cast(Scalar.I8, Scalar.I32, 2usize), span)
    ]), 3usize, span)
    let modules = from_array([Module(from_array([take entry, take step, take apply]), List<Product?>(), List<Enumeration?>())])
    write_artifact(Program(take modules, present(FunctionId(0, 0)), from_array([take contract]),
        List<nylon_ir.StaticArray>(), List<nylon_ir.StaticStorage>(), List<nylon_types.ErasedShape>(), take store), checks)
}

fn product_storage(checks: OverflowChecks): i32 {
    let span = Span(1, 0, 1)
    let id = ProductId(0usize, 0usize)
    let array = ScalarArray(Scalar.I32, 2usize)
    var store = nylon_types.TypeStore.new()
    let prod_tid = store.declare_product(b"Storage".to_vec(), true)
    store.register_native_product(id, prod_tid)
    let arr_dt = store.array_data(array)
    store.intern_native_views()
    let fields = from_array([arr_dt, DataType.from_scalar(Scalar.I32)])
    let products = from_array([present(Product(take fields, span, false, none, true, none))])
    let make_blocks = from_array([
        Block(List<DataType>(), from_array([
            Instruction(Operation.Parameter(0usize), span),
            Instruction(Operation.Parameter(1usize), span),
            Instruction(Operation.RepeatArray(array, 0usize), span),
            Instruction(Operation.InitializeResultField(id, 0usize, 2usize), span),
            Instruction(Operation.Compare(Comparison.Greater, Scalar.I32, 1usize, 0usize), span)
        ]), Terminator.Branch(4usize, Edge(1usize, List<usize>()), Edge(2usize, from_array([1usize]))), span),
        Block(List<DataType>(), from_array([
            Instruction(Operation.ReadResultField(id, 0usize), span),
            Instruction(Operation.Integer(Scalar.Usize, 1u128), span),
            Instruction(Operation.IndexArray(array, 0usize, 1usize, Scalar.Usize), span),
            Instruction(Operation.LoadStorage(2usize), span),
            Instruction(Operation.InitializeResultField(id, 1usize, 3usize), span),
            Instruction(Operation.FinishResult, span)
        ]), Terminator.Return(5usize), span),
        Block(from_array([DataType.from_scalar(Scalar.I32)]), from_array([
            Instruction(Operation.InitializeResultField(id, 1usize, 0usize), span),
            Instruction(Operation.FinishResult, span)
        ]), Terminator.Return(2usize), span)
    ])
    let make = Function(from_array([DataType.from_scalar(Scalar.I32), DataType.from_scalar(Scalar.I32)]),
        store.place(Pointee.Product(id), PointerAccess.Mut), take make_blocks,
        span, InlineHint.Never, false, false, none, none, none, List<nylon_ir.OwnedRoot>())
    let instructions = from_array([
        Instruction(Operation.Integer(Scalar.I32, 19u128), span),
        Instruction(Operation.Integer(Scalar.I32, 100u128), span),
        Instruction(Operation.Call(FunctionId(0usize, 1usize), from_array([0usize, 1usize])), span),
        Instruction(Operation.Integer(Scalar.I32, 50u128), span),
        Instruction(Operation.Integer(Scalar.I32, 23u128), span),
        Instruction(Operation.Call(FunctionId(0usize, 1usize), from_array([3usize, 4usize])), span),
        Instruction(Operation.ProjectStorage(id, 1usize, 2usize), span),
        Instruction(Operation.LoadStorage(6usize), span),
        Instruction(Operation.ProjectStorage(id, 1usize, 5usize), span),
        Instruction(Operation.LoadStorage(8usize), span),
        Instruction(Operation.Arithmetic(Arithmetic.Add, Scalar.I32, 7usize, 9usize), span)
    ])
    let entry = straight_line(List<Scalar>(), Scalar.I32, take instructions, 10usize, span)
    let modules = from_array([Module(from_array([take entry, take make]), take products, List<Enumeration?>())])
    write_artifact(Program(take modules, present(FunctionId(0, 0)),
        List<nylon_types.CallableSignature>(), List<nylon_ir.StaticArray>(), List<nylon_ir.StaticStorage>(), List<nylon_types.ErasedShape>(), take store), checks)
}

fn emit_cross_module(left: i32, bias: i32, checks: OverflowChecks): i32 {
    let span = Span(1, 0, 1)
    var entry_ops = List<Instruction>()
    entry_ops.push(Instruction(Operation.Boolean(true), span))
    entry_ops.push(Instruction(Operation.Call(FunctionId(1, 0), from_array([0usize])), span))
    entry_ops.push(Instruction(Operation.Call(FunctionId(1, 1), List<usize>()), span))
    entry_ops.push(Instruction(Operation.Integer(Scalar.I32, left as u32 as u128), span))
    entry_ops.push(Instruction(Operation.Integer(Scalar.I32, 2), span))
    entry_ops.push(Instruction(Operation.Call(FunctionId(1, 2), from_array([2usize, 3, 1, 4])), span))

    var bool_ops = List<Instruction>()
    bool_ops.push(Instruction(Operation.Parameter(0), span))
    var unit_ops = List<Instruction>()
    unit_ops.push(Instruction(Operation.Unit, span))
    var scalar_ops = List<Instruction>()
    scalar_ops.push(Instruction(Operation.Parameter(1), span))
    scalar_ops.push(Instruction(Operation.Parameter(3), span))
    scalar_ops.push(Instruction(Operation.Arithmetic(Arithmetic.Add, Scalar.I32, 0, 1), span))
    scalar_ops.push(Instruction(Operation.Arithmetic(Arithmetic.Multiply, Scalar.I32, 2, 1), span))
    scalar_ops.push(Instruction(Operation.Integer(Scalar.I32, bias as u32 as u128), span))
    scalar_ops.push(Instruction(Operation.Arithmetic(Arithmetic.Subtract, Scalar.I32, 3, 4), span))

    var entry = List<Function>()
    entry.push(straight_line(List<Scalar>(), Scalar.I32, take entry_ops, 5, span))
    var helpers = List<Function>()
    helpers.push(straight_line(from_array([Scalar.Bool]), Scalar.Bool, take bool_ops, 0, span))
    helpers.push(straight_line(List<Scalar>(), Scalar.Unit, take unit_ops, 0, span))
    helpers.push(straight_line(from_array([Scalar.Unit, Scalar.I32, Scalar.Bool, Scalar.I32]),
        Scalar.I32, take scalar_ops, 5, span))
    var modules = List<Module>()
    modules.push(Module(take entry, List<Product?>(), List<Enumeration?>()))
    modules.push(Module(take helpers, List<Product?>(), List<Enumeration?>()))

    write_artifact(Program(take modules, present(FunctionId(0, 0)),
        List<nylon_types.CallableSignature>(), List<nylon_ir.StaticArray>(), List<nylon_ir.StaticStorage>(), List<nylon_types.ErasedShape>(), nylon_types.TypeStore.new()), checks)
}

fn write_artifact(take input: Program, checks: OverflowChecks): i32 {
    let program = (capture verify(take input)).or_panic()
    let artifact = (capture emit_ir(program, checks, List<List<u8>>(), List<CallerSite>())).or_panic()
    var stdout = io.stdout()
    (capture stdout.write_all(artifact.as_bytes())).or_panic();
    (capture stdout.flush()).or_panic();
    0
}

fn arithmetic(operation: Arithmetic, left: i32, right: i32, checks: OverflowChecks): i32 {
    let span = Span(1, 0, 1)
    var entry_ops = List<Instruction>()
    entry_ops.push(Instruction(Operation.Integer(Scalar.I32, left as u32 as u128), span))
    entry_ops.push(Instruction(Operation.Integer(Scalar.I32, right as u32 as u128), span))
    entry_ops.push(Instruction(Operation.Call(FunctionId(1, 0), from_array([0usize, 1])), span))
    var helper_ops = List<Instruction>()
    helper_ops.push(Instruction(Operation.Parameter(0), span))
    helper_ops.push(Instruction(Operation.Parameter(1), span))
    helper_ops.push(Instruction(Operation.Arithmetic(operation, Scalar.I32, 0, 1), span))
    let returned = match operation {
        Arithmetic.Divide | Arithmetic.Remainder => 2usize,
        _ => {
            helper_ops.push(Instruction(Operation.Integer(Scalar.I32, 1000000000), span))
            helper_ops.push(Instruction(Operation.Arithmetic(Arithmetic.Divide, Scalar.I32, 2, 3), span))
            4usize
        }
    }
    var entries = List<Function>()
    entries.push(straight_line(List<Scalar>(), Scalar.I32, take entry_ops, 2, span))
    var helpers = List<Function>()
    helpers.push(straight_line(from_array([Scalar.I32, Scalar.I32]), Scalar.I32, take helper_ops, returned, span))
    write_artifact(Program(from_array([Module(take entries, List<Product?>(), List<Enumeration?>()),
        Module(take helpers, List<Product?>(), List<Enumeration?>())]),
        present(FunctionId(0, 0)), List<nylon_types.CallableSignature>(), List<nylon_ir.StaticArray>(), List<nylon_ir.StaticStorage>(), List<nylon_types.ErasedShape>(), nylon_types.TypeStore.new()), checks)
}

fn guarded_join(checks: OverflowChecks): i32 {
    let span = Span(1, 0, 1)
    let start = Block(List<DataType>(), from_array([
        Instruction(Operation.Boolean(false), span),
        Instruction(Operation.Boolean(true), span),
        Instruction(Operation.Compare(Comparison.Less, Scalar.Bool, 0, 1), span),
        Instruction(Operation.Integer(Scalar.I32, 38), span),
        Instruction(Operation.Integer(Scalar.I32, 43), span),
        Instruction(Operation.Unit, span)
    ]), Terminator.Branch(2, Edge(1, from_array([3usize, 5])), Edge(2, from_array([4usize, 5]))), span)
    let guarded = Block(from_array([DataType.from_scalar(Scalar.I32), DataType.from_scalar(Scalar.Unit)]), from_array([
        Instruction(Operation.Integer(Scalar.I32, 2), span),
        Instruction(Operation.Arithmetic(Arithmetic.Add, Scalar.I32, 0, 2), span),
        Instruction(Operation.Integer(Scalar.I32, 1), span),
        Instruction(Operation.Arithmetic(Arithmetic.Divide, Scalar.I32, 3, 4), span),
        Instruction(Operation.Compare(Comparison.GreaterEqual, Scalar.Unit, 1, 1), span)
    ]), Terminator.Branch(6, Edge(3, from_array([5usize, 1])), Edge(2, from_array([0usize, 1]))), span)
    let alternate = Block(from_array([DataType.from_scalar(Scalar.I32), DataType.from_scalar(Scalar.Unit)]), List<Instruction>(),
        Terminator.Jump(Edge(3, from_array([0usize, 1]))), span)
    let junction = Block(from_array([DataType.from_scalar(Scalar.I32), DataType.from_scalar(Scalar.Unit)]), from_array([
        Instruction(Operation.Integer(Scalar.I32, 42), span),
        Instruction(Operation.Compare(Comparison.Less, Scalar.I32, 0, 2), span)
    ]), Terminator.Branch(3, Edge(1, from_array([0usize, 1])), Edge(4, from_array([0usize]))), span)
    let exit = Block(from_array([DataType.from_scalar(Scalar.I32)]), List<Instruction>(), Terminator.Return(0), span)
    let function = Function(List<DataType>(), DataType.from_scalar(Scalar.I32),
        from_array([take start, take guarded, take alternate, take junction, take exit]), span, InlineHint.Default, false, false, none, none, none,
        List<nylon_ir.OwnedRoot>())
    write_artifact(Program(from_array([Module(from_array([take function]), List<Product?>(), List<Enumeration?>())]),
        present(FunctionId(0, 0)), List<nylon_types.CallableSignature>(), List<nylon_ir.StaticArray>(), List<nylon_ir.StaticStorage>(), List<nylon_types.ErasedShape>(), nylon_types.TypeStore.new()), checks)
}
