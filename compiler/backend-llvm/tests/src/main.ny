import alloc.vec.{ List, from_array }
import nylon_backend_llvm.{ CallerSite, EmitError, LinkError, OverflowChecks, caller_spans, emit_error_location, emit_error_message, emit_error_span, emit_ir, link_executable, target_named, target_triple }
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
            failure(LinkError.UnsupportedHost) => 3,
            failure(LinkError.UnsupportedTarget) => 3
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
    if case.same(os_str_from_text("target")) { return target_facts(checks) }
    1
}

fn target_facts(checks: OverflowChecks): i32 {
    let target = target_named(target_triple()).or_panic()
    assert(target.triple.as_bytes() == b"x86_64-unknown-linux-gnu" && target.pointer_bits == 64u32 && target.pointer_alignment == 8u64,
        "hosted target identity or pointer facts changed")
    assert(target.host_os.as_bytes() == b"linux" && target.host_arch.as_bytes() == b"x86_64",
        "hosted target execution host changed")
    assert(target.personality.as_bytes() == b"__gxx_personality_v0" && target.pointer_size() == 8u64 &&
        target.fat_pointer_layout() == (16u64, 8u64) && target.witness_layout() == (24u64, 8u64),
        "hosted runtime or pointer layout changed")
    let aarch64 = target_named("aarch64-unknown-linux-gnu").or_panic()
    assert(aarch64.is_aarch64() && aarch64.native() && !aarch64.is_hosted() &&
        aarch64.pointer_bits == 64u32 && aarch64.pointer_alignment == 8u64 &&
        aarch64.personality.as_bytes() == b"__gxx_personality_v0" &&
        aarch64.supports_feature(b"neon") && !aarch64.supports_feature(b"sse2"),
        "AArch64 target facts or baseline features changed")
    assert(target_named("").is_none() && target_named("wasm32-unknown-unknown").is_none(),
        "an unsupported target was accepted")
    let apple = target_named("arm64-apple-macosx15.0").or_panic()
    assert(!apple.native() && apple.is_aarch64(), "the Apple target must remain check-only")
    var aarch64_store = nylon_types.TypeStore.for_target(aarch64)
    let varargs = aarch64_store.structural(nylon_types.store.records.AggregateKind.VarArgs, List<nylon_types.TypeId>())
    let layout = nylon_types.store.layout.object_layout(aarch64_store, varargs).or_panic()
    assert(layout.size == 32u64 && layout.alignment == 8u64, "AArch64 variadic cursor layout changed")
    var store = nylon_types.TypeStore.new()
    assert(store.pointer_bits == target.pointer_bits && store.pointer_alignment == target.pointer_alignment,
        "type store did not inherit target pointer layout")
    let pointer = store.pointer_type(nylon_types.TypeId.u8(), nylon_types.store.records.ParameterMode.Mut)
    let word = nylon_types.store.layout.object_layout(store, nylon_types.TypeId.usize()).or_panic()
    let signed = nylon_types.store.layout.object_layout(store, nylon_types.TypeId.isize()).or_panic()
    let place = nylon_types.store.layout.object_layout(store, pointer).or_panic()
    assert(word.size == 8u64 && word.alignment == 8u64 && signed.size == 8u64 && signed.alignment == 8u64 &&
        place.size == 8u64 && place.alignment == 8u64, "target pointer widths did not reach type layout")
    let span = Span(1u32, 0u32, 1u32)
    let entry = straight_line(List<Scalar>(), Scalar.I32, from_array([Instruction(Operation.Call(FunctionId(0usize, 1usize), List<usize>()), span)]), 0usize, span)
    var boundary = straight_line(List<Scalar>(), Scalar.I32, from_array([Instruction(Operation.Integer(Scalar.I32, 0u128), span)]), 0usize, span)
    boundary.c_symbol = present(nylon_types.CSymbol(b"target_boundary".to_vec(), false, false))
    let input = Program(from_array([Module(from_array([take entry, take boundary]), List<Product?>(), List<Enumeration?>())]),
        present(FunctionId(0usize, 0usize)), List<nylon_types.CallableSignature>(), List<nylon_ir.StaticArray>(),
        List<nylon_ir.StaticStorage>(), List<nylon_types.ErasedShape>(), nylon_types.TypeStore.new())
    let verified = (capture verify(take input)).or_panic()
    let artifact = (capture emit_ir(verified, checks, List<List<u8>>(), List<CallerSite>())).or_panic()
    assert(artifact.as_text().find("target triple = \"x86_64-unknown-linux-gnu\"").is_present(),
        "emitted LLVM did not retain its target triple")
    assert(artifact.as_text().find("personality ptr @__gxx_personality_v0").is_present() &&
        artifact.as_text().find("declare i32 @__gxx_personality_v0(...)").is_present(),
        "emitted LLVM did not use the hosted exception personality")
    aarch64_assembly(checks)
    aarch64_c_abi(checks)
    c_homogeneous(checks, target_named("aarch64-unknown-linux-gnu").or_panic(), true, false)
    c_homogeneous(checks, target_named("x86_64-unknown-linux-gnu").or_panic(), false, false)
    c_homogeneous(checks, target_named("aarch64-unknown-linux-gnu").or_panic(), true, true)
    c_homogeneous(checks, target_named("x86_64-unknown-linux-gnu").or_panic(), false, true)
    fieldless_c_enum(checks)
    0
}

fn aarch64_assembly(checks: OverflowChecks): Unit {
    let span = Span(1u32, 0u32, 1u32)
    let target = target_named("aarch64-unknown-linux-gnu").or_panic()
    let general = nylon_types.AssemblyRegister.Aarch64General(255u8)
    let assembly = nylon_ir.Assembly(from_array([
        nylon_types.AssemblyPiece.Operand(nylon_types.AssemblyOperand.Output(0usize), b'w')
    ]), from_array([(0usize, Scalar.I32, general, present(0usize))]),
        from_array([(Scalar.I32, general)]), nylon_types.AssemblyOptions(true, true, true, true, false, false, false))
    let function = straight_line(from_array([Scalar.I32]), Scalar.I32, from_array([
        Instruction(Operation.Parameter(0usize), span),
        Instruction(Operation.InlineAssembly(take assembly), span),
        Instruction(Operation.AssemblyOutput(1usize, 0usize), span)
    ]), 2usize, span)
    let input = Program(from_array([Module(from_array([take function]), List<Product?>(), List<Enumeration?>())]),
        none, List<nylon_types.CallableSignature>(), List<nylon_ir.StaticArray>(),
        List<nylon_ir.StaticStorage>(), List<nylon_types.ErasedShape>(), nylon_types.TypeStore.for_target(target))
    let verified = (capture verify(take input)).or_panic()
    let artifact = (capture emit_ir(verified, checks, List<List<u8>>(), List<CallerSite>())).or_panic()
    assert(artifact.as_text().find("target triple = \"aarch64-unknown-linux-gnu\"").is_present() &&
        artifact.as_text().find("asm sideeffect").is_none() &&
        artifact.as_text().find("inteldialect").is_none() && artifact.as_text().find("${0:w}").is_present() &&
        artifact.as_text().find("~{flags}").is_none(), "AArch64 assembly emitted x86 constraints or dialect")
}

fn aarch64_c_abi(checks: OverflowChecks): Unit {
    let span = Span(1u32, 0u32, 1u32)
    let target = target_named("aarch64-unknown-linux-gnu").or_panic()
    let id = ProductId(0usize, 0usize)
    var store = nylon_types.TypeStore.for_target(target)
    let ty = store.declare_product(b"LargeC".to_vec(), true)
    var layout = nylon_types.store.records.ProductLayout.new()
    layout.kind = nylon_types.store.records.LayoutKind.C
    store.set_product_layout(ty, take layout)
    let field = nylon_types.store.records.TypeField.named(b"field", nylon_types.TypeId.i64())
    store.define_product(ty, from_array([field.duplicate(), field.duplicate(), field]))
    store.register_native_product(id, ty)
    let aggregate = store.product_data(id)
    let fields = from_array([DataType.from_scalar(Scalar.I64), DataType.from_scalar(Scalar.I64), DataType.from_scalar(Scalar.I64)])
    let product = Product(take fields, span, false, none, true, none)
    let boundary = Function(from_array([DataType.from_scalar(Scalar.I8), aggregate, DataType.from_scalar(Scalar.I128)]),
        aggregate, List<Block>(), span, InlineHint.Default, false, false,
        present(nylon_types.CSymbol(b"aarch64_boundary".to_vec(), false, false)), none, none, List<nylon_ir.OwnedRoot>())
    let input = Program(from_array([Module(from_array([take boundary]), from_array([present(take product)]), List<Enumeration?>())]),
        none, List<nylon_types.CallableSignature>(), List<nylon_ir.StaticArray>(),
        List<nylon_ir.StaticStorage>(), List<nylon_types.ErasedShape>(), take store)
    let verified = (capture verify(take input)).or_panic()
    let artifact = (capture emit_ir(verified, checks, List<List<u8>>(), List<CallerSite>())).or_panic()
    assert(artifact.as_text().find("declare void @aarch64_boundary(ptr sret(%nylon.product.0.0) , i8 signext, ptr byval(%nylon.product.0.0), i128)").is_present(),
        "AArch64 C aggregate or narrow/128-bit integer ABI changed")
}

fn c_homogeneous(checks: OverflowChecks, target: nylon_types.target.Target, direct: bool, vector: bool): Unit {
    let span = Span(1u32, 0u32, 1u32)
    let id = ProductId(0usize, 0usize)
    var store = nylon_types.TypeStore.for_target(target)
    let ty = store.declare_product(b"FloatC".to_vec(), true)
    var layout = nylon_types.store.records.ProductLayout.new()
    layout.kind = nylon_types.store.records.LayoutKind.C
    store.set_product_layout(ty, take layout)
    let member = if vector { store.vector_type(b"Vector".to_vec(), nylon_types.TypeId.f64(), 2u32, 16u32) } else { nylon_types.TypeId.f64() }
    let field = nylon_types.store.records.TypeField.named(b"field", member)
    store.define_product(ty, from_array([field.duplicate(), field.duplicate(), field]))
    store.register_native_product(id, ty)
    let aggregate = store.product_data(id)
    let scalar = if vector { DataType.Store(member) } else { DataType.from_scalar(Scalar.F64) }
    let fields = from_array([scalar, scalar, scalar])
    let product = Product(take fields, span, false, none, true, none)
    let boundary = Function(from_array([aggregate]), aggregate, List<Block>(), span, InlineHint.Default, false, false,
        present(nylon_types.CSymbol(b"float_boundary".to_vec(), false, false)), none, none, List<nylon_ir.OwnedRoot>())
    let input = Program(from_array([Module(from_array([take boundary]), from_array([present(take product)]), List<Enumeration?>())]),
        none, List<nylon_types.CallableSignature>(), List<nylon_ir.StaticArray>(),
        List<nylon_ir.StaticStorage>(), List<nylon_types.ErasedShape>(), take store)
    let verified = (capture verify(take input)).or_panic()
    let artifact = (capture emit_ir(verified, checks, List<List<u8>>(), List<CallerSite>())).or_panic()
    if vector { assert(artifact.as_text().find("<2 x double>").is_present(), "homogeneous vector fields were not emitted as LLVM vectors") }
    if direct {
        assert(artifact.as_text().find("declare %nylon.product.0.0 @float_boundary(%nylon.product.0.0)").is_present() &&
            artifact.as_text().find("sret").is_none() && artifact.as_text().find("byval").is_none(),
            "AArch64 homogeneous floating-point aggregates must pass directly")
    } else {
        assert(artifact.as_text().find("declare void @float_boundary(ptr sret(%nylon.product.0.0) , ptr byval(%nylon.product.0.0))").is_present(),
            "x86-64 homogeneous floating-point aggregates must remain indirect above 16 bytes")
    }
}

fn fieldless_c_enum(checks: OverflowChecks): Unit {
    let span = Span(1u32, 0u32, 1u32)
    let id = nylon_types.EnumId(0usize, 0usize)
    var store = nylon_types.TypeStore.new()
    let ty = store.declare_product(b"FieldlessC".to_vec(), true, nylon_types.store.records.AggregateKind.Enumeration)
    var layout = nylon_types.store.records.ProductLayout.new()
    layout.kind = nylon_types.store.records.LayoutKind.C
    store.set_product_layout(ty, take layout)
    store.register_native_enumeration(id, ty)
    let optional = store.optional_data(nylon_types.CopyPayload.ReadEnumeration(id))
    let pointer = store.ensure_thin_pointer(nylon_types.ThinPointer(PointerAccess.Read, Pointee.Enumeration(id)))
    var tags = alloc.hash_map.Set<u128>()
    let _ = tags.insert(0u128)
    let _ = tags.insert(1u128)
    let variants = from_array([nylon_ir.VariantFields(1usize, List<DataType>()), nylon_ir.VariantFields(1usize, List<DataType>())])
    let enumeration = Enumeration(nylon_types.EnumRepresentation.Native, take tags, take variants, true, span)
    let entry = Function(List<DataType>(), DataType.from_scalar(Scalar.I32), from_array([
        Block(List<DataType>(), from_array([
            Instruction(Operation.ConstructVariant(id, 1usize, List<usize>()), span),
            Instruction(Operation.EnumTest(id, 1u128, 0usize), span),
            Instruction(Operation.Integer(Scalar.I32, 0u128), span)
        ]), Terminator.BranchVariant(id, 1usize, 0usize, Edge(1usize, List<usize>()), Edge(2usize, List<usize>())), span),
        Block(List<DataType>(), List<Instruction>(), Terminator.Return(2usize), span),
        Block(List<DataType>(), List<Instruction>(), Terminator.Return(2usize), span)
    ]), span, InlineHint.Default, false, false, none, none, none, List<nylon_ir.OwnedRoot>())
    let conversion = Function(from_array([pointer]), optional, from_array([Block(List<DataType>(), from_array([
        Instruction(Operation.Parameter(0usize), span),
        Instruction(Operation.Ext(nylon_ir.ExtOp(26u8, 1u8, 0u8, Scalar.Unit, 0usize, 0usize, 0usize, 0usize, 0usize)), span)
    ]), Terminator.Return(1usize), span)]), span, InlineHint.Default, false, false, none, none, none, List<nylon_ir.OwnedRoot>())
    let input = Program(from_array([Module(from_array([take entry, take conversion]), List<Product?>(), from_array([present(take enumeration)]))]),
        present(FunctionId(0usize, 0usize)), List<nylon_types.CallableSignature>(), List<nylon_ir.StaticArray>(),
        List<nylon_ir.StaticStorage>(), List<nylon_types.ErasedShape>(), take store)
    let verified = (capture verify(take input)).or_panic()
    let artifact = (capture emit_ir(verified, checks, List<List<u8>>(), List<CallerSite>())).or_panic()
    assert(artifact.as_text().find("%nylon.enum.0.0").is_none() &&
        artifact.as_text().find("add i32 0, 1").is_present() &&
        artifact.as_text().find("icmp eq i32").is_present() &&
        artifact.as_text().find("getelementptr { i32, i32 }").is_present(), "fieldless C enum did not emit scalar tag operations or optional storage")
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
    let present(located) = emit_error_location(error) else { core.panic.panic("missing located backend error") }
    assert(located.source == at.source && located.end == at.end, "located emission must retain the full source span")
    let absent = EmitError.InvalidIrNoSource
    assert(emit_error_location(absent).is_none() && !emit_error_span(absent).has_source(),
        "a backend error without source must not claim source zero")
    assert(emit_error_message(absent) == "cannot emit invalid verified IR as hosted LLVM IR",
        "source-less backend failure must retain its diagnostic")
    let invalid = EmitError.InvalidIr(at)
    let present(invalid_at) = emit_error_location(invalid) else { core.panic.panic("missing invalid IR location") }
    assert(invalid_at.source == at.source && invalid_at.begin == at.begin && invalid_at.end == at.end,
        "invalid IR diagnostics must retain their explicit location")
    erased_slot_diagnostic(false, checks)
    erased_slot_diagnostic(true, checks)
    0
}

fn erased_slot_diagnostic(upcast: bool, checks: OverflowChecks): Unit {
    let at = Span(7u32, 31u32, 38u32)
    let elsewhere = Span(4u32, 8u32, 12u32)
    var store = nylon_types.TypeStore.new()
    let _ = store.register_native_erased(0usize)
    let _ = store.register_native_erased(1usize)
    let erased = store.erased_data(0usize)
    let _ = store.tracked_slice(nylon_types.SliceElement.Byte, nylon_types.SliceBacking.Static)
    var methods = List<nylon_types.ErasedMethod>()
    methods.push(nylon_types.ErasedMethod(b"method".to_vec(), false, List<DataType>(), DataType.from_scalar(Scalar.I32),
        List<u8>(), none))
    var parents = List<usize>()
    parents.push(1usize)
    let shapes = from_array([
        nylon_types.ErasedShape(b"Shape".to_vec(), take methods, take parents, List<u8>()),
        nylon_types.ErasedShape(b"Parent".to_vec(), List<nylon_types.ErasedMethod>(), List<usize>(), List<u8>())
    ])
    var instructions = List<Instruction>()
    instructions.push(Instruction(Operation.StaticView(b"".to_vec(), false), elsewhere))
    instructions.push(Instruction(Operation.Ext(nylon_ir.ExtOp.make(3u8, erased, 0usize)), elsewhere))
    if upcast { instructions.push(Instruction(Operation.ErasedUpcast(1usize, 0usize), at)) }
    else { instructions.push(Instruction(Operation.ErasedCall(1usize, 0usize, List<usize>()), at)) }
    instructions.push(Instruction(Operation.Integer(Scalar.I32, 0u128), elsewhere))
    let function = straight_line(List<Scalar>(), Scalar.I32, take instructions, 3usize, elsewhere)
    let input = Program(from_array([Module(from_array([take function]), List<Product?>(), List<Enumeration?>())]),
        present(FunctionId(0usize, 0usize)), List<nylon_types.CallableSignature>(), List<nylon_ir.StaticArray>(),
        List<nylon_ir.StaticStorage>(), take shapes, take store)
    let verified = (capture verify(take input)).or_panic()
    let failure(error) = take capture emit_ir(verified, checks, List<List<u8>>(), List<CallerSite>()) else {
        core.panic.panic("accepted non-erased slot behind an erased alias")
    }
    let EmitError.InvalidIr(found) = error else { core.panic.panic("wrong erased slot diagnostic") }
    assert(found.source == at.source && found.begin == at.begin && found.end == at.end,
        "erased slot diagnostic must locate the dispatch instruction")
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
