import alloc.hash_map.{ Map, Set }
import alloc.vec.List
import nylon_frontend.{ ModuleLink, SourceFile, SourceModule }
import nylon_frontend as frontend
import nylon_foundation.Span
import nylon_ir.{ Arithmetic, Instruction, Operation, Terminator, VerifiedProgram }
import nylon_types.{ DataType, EffectPayload, Pointee, PointerAccess, ProductId, Scalar, SliceBacking, SliceElement }
import super.{ BorrowGap, BorrowGapKind, LoweringError, lower }
import super.initialization_checks.{ check_initialization_reporting, function_span, record_gap }
import super.operand_helpers.{ Operator, optional_operator, parse_operator }

@test
fn borrow_gaps_keep_typed_identity(): Unit {
    let span = nylon_foundation.Span(3u32, 7u32, 12u32)
    let missing = BorrowGap(span, BorrowGapKind.MissingBody, 2usize, 5usize)
    let unsupported = BorrowGap(span, BorrowGapKind.Unsupported(2363u32), 2usize, 5usize)
    assert(missing.code() == 0u32 && unsupported.code() == 2363u32, "gap codes must survive lowering")
    assert(missing.message() == b"checked function has no borrow lowering body" &&
        unsupported.message() == b"borrow lowering does not support this construct",
        "the two recording sites must identify their own reason")
    assert(missing.module_index == 2usize && missing.function_index == 5usize &&
        unsupported.span.source == 3u32 && unsupported.span.begin == 7u32 && unsupported.span.end == 12u32,
        "a gap must retain its source span and checked function identity")
    let error = LoweringError.BorrowGap(unsupported)
    if let LoweringError.BorrowGap(recorded) = error {
        if let BorrowGapKind.Unsupported(code) = recorded.kind {
            assert(code == 2363u32 && recorded.function_index == 5usize, "error payload must retain the typed gap")
        } else { panic("borrow error lost its unsupported gap kind") }
    } else { panic("borrow error lost its gap payload") }
}

@test
fn borrow_gap_records_checked_function_without_body(): Unit {
    let sources = alloc.vec.from_array([mounted_test_source(b"fn main(): i32 { 0 }", 0usize)])
    let mounts = alloc.vec.from_array([alloc.hash_map.Map<List<u8>, usize>()])
    var checked = match take capture frontend.check_modules(sources, mounts, true) {
        success(found) => found,
        failure(error) => core.panic.panic_fmt(f"{error.message()} at byte {error.span.begin}")
    }
    checked[0usize].bodies[0usize] = nylon_frontend.BodyFacts.empty()
    checked[0usize].body_states[0usize] = nylon_frontend.FunctionBodyState.Checked
    let failure(error) = take capture super.check_initialization(sources, mut checked) else {
        panic("a checked function without a borrow body must not pass silently")
    }
    let LoweringError.BorrowGap(gap) = error else { panic("expected a typed borrow gap") }
    assert(gap.module_index == 0usize && gap.function_index == 0usize && gap.code() == 0u32,
        "the missing-body recording site must retain the checked function and gap identity")
    let BorrowGapKind.MissingBody = gap.kind else { panic("expected the missing-body recording site") }
    assert(gap.span.source == 0u32 && gap.span.begin < gap.span.end, "the gap must retain its body span")
    checked[0usize].body_states[0usize] = nylon_frontend.FunctionBodyState.Cached
    let success(_) = take capture super.check_initialization(sources, mut checked) else {
        panic("a cached declaration must not be recorded as a missing checked body")
    }
}

@test
fn summary_remap_miss_retains_first_function_location(): Unit {
    let source = b"fn first(): i32 { 0 }\nfn second(): i32 { 1 }\nfn main(): i32 { first() + second() }"
    let sources = alloc.vec.from_array([mounted_test_source(source, 0usize)])
    let mounts = alloc.vec.from_array([Map<List<u8>, usize>()])
    var checked = match take capture frontend.check_modules(sources, mounts, true) {
        success(found) => found,
        failure(error) => core.panic.panic(error.message())
    }
    var reused = Set<(usize, usize)>()
    let _ = reused.insert((0usize, 0usize))
    let _ = reused.insert((0usize, 1usize))
    let specs = Map<(usize, usize), (usize, bool, usize, List<(usize, usize, usize)>)>()
    let cache = super.BorrowSummaryCache.new()
    let failure(error) = take capture super.check_initialization_with_queries(sources, mut checked, reused, specs, cache) else {
        panic("missing cached borrow summaries must reject")
    }
    let LoweringError.SummaryRemapMiss(present(at)) = error else { panic("remap miss must retain a source location") }
    let declaration = checked[0usize].functions[0usize].declaration.index as usize
    let present(expected) = function_span(sources, 0usize, declaration) else { panic("first function must have a source location") }
    assert(at.source == expected.source && at.begin == expected.begin && at.end == expected.end && at.begin < at.end,
        "the first missing function, not a fabricated source zero, must identify the remap miss")
    assert(function_span(sources, 0usize, 4294967295usize).is_none(), "an absent syntax node must not invent a span")
    assert(function_span(sources, 1usize, declaration).is_none(), "an absent module must not invent a span")
    let unavailable = LoweringError.SummaryRemapMiss(none)
    let LoweringError.SummaryRemapMiss(none) = unavailable else { panic("a remap miss must also represent no source") }
    assert(Span.no_source().has_source() == false && Span(0u32, 0u32, 0u32).has_source(),
        "explicit no source must differ from a valid empty source zero")
}

fn mounted_test_source(read bytes: [u8], index: usize): SourceModule {
    let syntax = nylon_syntax.parse(bytes, index as u32)
    let success(items) = capture frontend.active_items(bytes, syntax, List<alloc.string.String>()) else {
        core.panic.panic("could not select fixture declarations")
    }
    SourceModule(present(SourceFile(bytes.to_vec(), take syntax, List<(u32, usize)>())),
        index, alloc.hash_map.Map<List<u8>, ModuleLink>(), index, none, take items, 0u8)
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
    var checked = match take capture frontend.check_modules(sources, mounts, true) {
        success(checked) => checked,
        failure(error) => { core.panic.panic_fmt(f"{error.message()} at byte {error.span.begin}") }
    }
    try lower(sources, mut checked)
}

@test
fn lowering_mismatched_sources_keeps_a_module_location(): Unit {
    let source = b"fn main(): i32 { 0 }"
    let sources = alloc.vec.from_array([mounted_test_source(source, 0usize)])
    var checked = List<frontend.CheckedModule>()
    let failure(error) = take capture lower(sources, mut checked) else {
        core.panic.panic("accepted mismatched lowering inputs")
    }
    let LoweringError.Inconsistent(at) = error else { core.panic.panic("wrong lowering error") }
    assert(at.source == 0u32 && at.begin == 0u32 && at.end > at.begin,
        "module-level inconsistency must retain its source span")
}

@test
fn reporting_keeps_independent_borrow_failures(): Unit {
    let app = b"copy type R<region r> { value: read i32 from r }\nfn first(mut target: R) { let owned = 42; target.value = read owned }\nfn second(mut target: R) { let owned = 43; target.value = read owned }\nfn main() { 0 }"
    var sources = List<SourceModule>()
    sources.push(mounted_test_source(app, 0usize))
    var mounts = List<Map<List<u8>, usize>>()
    mounts.push(Map<List<u8>, usize>())
    var checked = match take capture frontend.check_modules(sources, mounts, true) {
        success(checked) => checked,
        failure(error) => core.panic.panic(error.message())
    }
    var reported = List<LoweringError>()
    let failure(LoweringError.Borrow(first, _, _)) = capture check_initialization_reporting(sources, mut checked, mut reported) else {
        core.panic.panic("expected the first borrow rejection")
    }
    assert(reported.len() == 2usize, "independent borrow rejections must both be reported")
    let LoweringError.Borrow(recorded, _, _) = reported[0usize] else { core.panic.panic("first report must be the primary rejection") }
    let LoweringError.Borrow(second, _, _) = reported[1usize] else { core.panic.panic("second report must be a borrow rejection") }
    assert(first.source == recorded.source && first.begin == recorded.begin && first.end == recorded.end,
        "the first report must retain the primary failure")
    assert(second.source == first.source && second.begin > first.begin, "the second report must retain its own source location")
}

@test
fn reporting_deduplicates_equal_gaps_only(): Unit {
    var reported = List<LoweringError>()
    record_gap(mut reported, BorrowGap(Span(1, 2, 3), BorrowGapKind.MissingBody, 0usize, 0usize))
    record_gap(mut reported, BorrowGap(Span(1, 2, 3), BorrowGapKind.MissingBody, 0usize, 0usize))
    record_gap(mut reported, BorrowGap(Span(2, 2, 3), BorrowGapKind.MissingBody, 0usize, 0usize))
    record_gap(mut reported, BorrowGap(Span(1, 3, 4), BorrowGapKind.MissingBody, 0usize, 0usize))
    assert(reported.len() == 3usize, "equal gaps must be suppressed without hiding distinct locations")
}

@test
fn coroutine_await_plans_only_preceding_arguments(): Unit throws LoweringError {
    let verified = try lower_mounted_test(
        b"fn combine(first: bool, second: i32, third: u8): i32 { if first { second + third as i32 } else { second } }\nasync fn later(): i32 { 1 }\nasync fn call(): i32 { combine(true, await later(), 3u8) }\nfn main(): i32 { let _ = call(); 0 }", b"")
    let program = verified.program()
    var found = false
    for index in 0usize..program.modules[0usize].products.len() {
        let present(item) = program.modules[0usize].products[index].as_view() else { continue }
        if item.fields.len() != 3usize || !item.fields[0usize].is_scalar(Scalar.I32) ||
            !item.fields[2usize].is_scalar(Scalar.Bool) { continue }
        let present(nylon_types.CopyPayload.Product(_)) = program.types.optional_payload_of(item.fields[1usize]) else { continue }
        found = true
    }
    assert(found, "an await must store the preceding argument, not its own output or the later argument")
}

@test
fn coroutine_conditional_owned_carry_is_guarded(): Unit throws LoweringError {
    let verified = try lower_mounted_test(
        b"type Guard { value: i32; drop {} }\nasync fn later(): i32 { 1 }\nasync fn conditional(move: bool): i32 { let guard = Guard(0); if move { let _ = take guard } await later() }\nfn main(): i32 { let _ = conditional(false); 0 }", b"")
    let program = verified.program()
    var saved = false
    var restored = false
    for index in 0usize..program.modules[0usize].functions.len() {
        let present(function) = program.modules[0usize].functions[index].as_view() else { continue }
        for block in function.blocks.as_slice() {
            for instruction in block.instructions.as_slice() {
                if let Operation.Ext(ext) = instruction.operation, ext.kind == 56u8 {
                    assert(ext.b < function.owned.len() && ext.c < 3usize, "conditional carry must retain its root and field")
                    saved = true
                }
            }
            if let Terminator.SwitchOwnedOptional(_, _, _, yes, no) = block.terminator {
                if no.block < function.blocks.len(), let Terminator.Jump(edge) = function.blocks[no.block].terminator {
                    restored = edge.block == yes.block
                }
            }
        }
    }
    assert(saved && restored, "a local moved on only one path must be saved conditionally and restored without aborting the vacant path")
}

@test
fn parses_operator_spellings_and_compound_kinds(): Unit {
    let cases = [
        ("+", Operator.Add), ("-", Operator.Subtract), ("*", Operator.Multiply), ("/", Operator.Divide), ("%", Operator.Remainder),
        ("&", Operator.BitAnd), ("|", Operator.BitOr), ("^", Operator.BitXor), ("<<", Operator.ShiftLeft), (">>", Operator.ShiftRight),
        ("==", Operator.Equal), ("!=", Operator.NotEqual), ("<", Operator.Less), ("<=", Operator.LessEqual), (">", Operator.Greater), (">=", Operator.GreaterEqual),
        ("&&", Operator.ShortAnd), ("||", Operator.ShortOr), ("??", Operator.Coalesce),
        ("=", Operator.Assign), ("+=", Operator.AddAssign), ("-=", Operator.SubtractAssign), ("*=", Operator.MultiplyAssign), ("/=", Operator.DivideAssign),
        ("%=", Operator.RemainderAssign), ("&=", Operator.BitAndAssign), ("|=", Operator.BitOrAssign), ("^=", Operator.BitXorAssign),
        ("<<=", Operator.ShiftLeftAssign), (">>=", Operator.ShiftRightAssign),
        ("!", Operator.Complement), ("take", Operator.Take), ("read", Operator.Read), ("mut", Operator.Mut),
        ("let", Operator.Let), ("var", Operator.Var), ("..", Operator.Range), ("..=", Operator.InclusiveRange), ("as", Operator.As)
    ]
    for (spelling, expected) in cases {
        let present(kind) = parse_operator(spelling.as_bytes()) else { core.panic.panic(spelling) }
        assert(kind.is(expected), spelling)
    }
    for spelling in ["", "===", "&&=", "+==", ">>==", "<<<", "mutate", "letdown", " ..."] {
        assert(parse_operator(spelling.as_bytes()).is_none(), spelling)
    }
    let compounds = [
        (Operator.AddAssign, Operator.Add), (Operator.SubtractAssign, Operator.Subtract),
        (Operator.MultiplyAssign, Operator.Multiply), (Operator.DivideAssign, Operator.Divide),
        (Operator.RemainderAssign, Operator.Remainder), (Operator.BitAndAssign, Operator.BitAnd),
        (Operator.BitOrAssign, Operator.BitOr), (Operator.BitXorAssign, Operator.BitXor),
        (Operator.ShiftLeftAssign, Operator.ShiftLeft), (Operator.ShiftRightAssign, Operator.ShiftRight)
    ]
    for (compound, expected) in compounds {
        let present(kind) = compound.assignment_binary() else { core.panic.panic("missing compound binary") }
        assert(kind.is(expected) && !compound.comparison() && !compound.equality() && !compound.ordering(),
            "compound and ordinary operators must stay distinct")
    }
    assert(Operator.Assign.assignment_binary().is_none() && Operator.Add.assignment_binary().is_none(),
        "plain assignment and ordinary binary operators cannot read the destination")
    assert(Operator.Equal.equality() && Operator.NotEqual.equality() && !Operator.Less.equality() &&
        Operator.Less.ordering() && Operator.LessEqual.ordering() && Operator.Greater.ordering() &&
        Operator.GreaterEqual.ordering() && !Operator.Add.ordering() && Operator.Equal.comparison(),
        "comparison classification must include only the expected operators")
    let source = mounted_test_source(b"fn main(): i32 { var /* binding */ x = 1i32; let p = mut x as ptr<mut i32>; unsafe { -*p + 2 } }", 0usize)
    let present(file) = source.content.as_view() else { core.panic.panic("missing operator syntax") }
    var negated = false
    var dereferenced = false
    var added = false
    var mutable_binding = false
    var immutable_binding = false
    for item in file.syntax.nodes.as_slice() {
        if let present(Operator.Negate) = optional_operator(file, item) { negated = true }
        if let present(Operator.Dereference) = optional_operator(file, item) { dereferenced = true }
        if let present(Operator.Add) = optional_operator(file, item) { added = true }
        if item.kind.is(nylon_syntax.NodeKind.Binding) {
            if let present(Operator.Var) = optional_operator(file, item) { mutable_binding = true }
            if let present(Operator.Let) = optional_operator(file, item) { immutable_binding = true }
        }
    }
    assert(negated && dereferenced && added && mutable_binding && immutable_binding,
        "unary and binary uses of the same token and mutable and immutable bindings must stay distinct")
}

@test
fn lowers_operator_assignment_and_indexing(): Unit throws LoweringError {
    let app = """
        fn indexed(mut values: [i32], index: usize): i32 {
            values[index + 1usize] += 3
            values[index] = 4
            values[index] - 1
        }
        fn main(): i32 {
            var values = [1i32, 2i32]
            if indexed(mut values[..], 0usize) == 3 && values[1usize] == 5 { 0 } else { 1 }
        }
        """
    let verified = try lower_mounted_test(app.as_bytes(), b"")
    let function = read verified.program().modules[0usize].functions[0usize]
    var added = false
    var subtracted = false
    var stored = false
    for block in function.blocks.as_slice() {
        for instruction in block.instructions.as_slice() {
            if let Operation.Arithmetic(Arithmetic.Add, Scalar.I32, _, _) = instruction.operation { added = true }
            if let Operation.Arithmetic(Arithmetic.Subtract, Scalar.I32, _, _) = instruction.operation { subtracted = true }
            if let Operation.Ext(op) = instruction.operation, op.kind == 6u8 { stored = true }
        }
    }
    assert(added && subtracted && stored, "indexed compound assignment and ordinary binary must lower distinctly")
}

@test
fn lower_union_storage_overlaps_fields(): Unit throws LoweringError {
    let verified = try lower_mounted_test(
        b"union Bits { integer: u32; real: f32 }\nunion Wide { small: u8; large: u64 }\nfn main(): i32 { 0 }", b"")
    let program = verified.program()
    let bits = nylon_ir.product(program, ProductId(0usize, 0usize)).or_panic()
    let wide = nylon_ir.product(program, ProductId(0usize, 1usize)).or_panic()
    assert(bits.fields.len() == 1usize && bits.fields[0usize].is_scalar(Scalar.U32),
        "equal-width union fields must share one physical slot")
    assert(wide.fields.len() == 1usize && wide.fields[0usize].is_scalar(Scalar.U64),
        "the widest union field must size the physical slot")
    assert(program.types.product(program.types.product_data(ProductId(0usize, 0usize)).id()).layout.union_type,
        "union overlap must remain visible to borrow and layout queries")
}

@test
fn lower_union_named_constructor_and_field_access(): Unit throws LoweringError {
    let verified = try lower_mounted_test(
        b"copy union Slot { unused: u8; value: u32 }\nfn main(): i32 { var slot = Slot(value: 41u32); slot.value = 42u32; if unsafe { slot.value } == 42u32 { 0 } else { 1 } }", b"")
    let program = verified.program()
    let function = read program.modules[0usize].functions[0usize]
    var constructed = false
    var stored = false
    var loaded = false
    for block in function.blocks.as_slice() {
        for instruction in block.instructions.as_slice() {
            if let Operation.Construct(id, _) = instruction.operation, id.is(ProductId(0usize, 0usize)) {
                constructed = true
            }
            if let Operation.Ext(op) = instruction.operation {
                if op.kind == 6u8 { stored = true }
                if op.kind == 5u8 { loaded = true }
            }
            if let Operation.StoreStorage(_, _) = instruction.operation { stored = true }
        }
    }
    assert(constructed, "a named union field must construct")
    assert(stored, "a named union field must write through storage")
    assert(loaded, "a named union field must read through storage")
}

@test
fn lower_dependent_copy_pointer_product(): Unit throws LoweringError {
    let app = b"copy type Handle<T: unsized> { pointer: ptr<mut T> }\nfn wrap<T: unsized>(p: ptr<mut T>): Handle<T> { Handle(p) }\nfn forward<T: unsized>(p: Handle<T>): Handle<T> { p }\nfn thin(p: Handle<u8>): Handle<u8> { forward<u8>(p) }\nfn wide(mut bytes: [u8]): i32 { let wrapped: Handle<[u8]> = wrap<[u8]>((mut bytes) as ptr<mut [u8]>); let returned = forward<[u8]>(wrapped); let view = unsafe { read *returned.pointer }; if view.len() == 2usize && view[1usize] == 22u8 { 0 } else { 1 } }\nfn main(): i32 { var bytes = [20u8, 22u8]; wide(mut bytes) }"
    let verified = try lower_mounted_test(app, b"")
    let program = verified.program()
    let unit = read program.modules[0usize]
    let present(thin) = program.types.product_of(unit.functions[0usize].result) else { core.panic.panic("expected nominal thin wrapper") }
    let wide_pointer = program.types.byte_slice_pointer(nylon_types.PointerAccess.Mut)
    var wide: ProductId? = none
    for function in unit.functions.as_slice() {
        if let present(id) = program.types.product_of(function.result), function.parameters.len() == 1usize,
            function.parameters[0usize].is(program.types.product_data(id)),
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
    let program = verified.program()
    let mut_bytes = program.types.byte_slice_pointer(nylon_types.PointerAccess.Mut)
    let mut_byte = program.types.thin_pointer(nylon_types.ThinPointer(nylon_types.PointerAccess.Mut, Pointee.Scalar(Scalar.U8)))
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
fn lower_partition_point_with_capture(): Unit {
    let verified = match take capture lower_mounted_test(
        b"fn boundary(read values: [u8], limit: u8): usize { values.partition_point(fn(read item: u8): bool { item <= limit }) }\nfn main(): i32 { if boundary(b\"abcd\", b'b') == 2usize { 0 } else { 1 } }",
        b"") {
        success(program) => take program,
        failure(LoweringError.Invalid(error)) =>
            core.panic.panic_fmt(f"invalid verified partition flow at {error.span.begin}, violation {error.violation as u32}"),
        failure(LoweringError.Inconsistent(span)) => core.panic.panic_fmt(f"inconsistent partition facts at {span.begin}"),
        failure(LoweringError.DelayedBinding(span, _, _)) => core.panic.panic_fmt(f"invalid delayed binding at {span.begin}"),
        failure(LoweringError.Uninitialized(span, _)) => core.panic.panic_fmt(f"uninitialized partition value at {span.begin}"),
        failure(LoweringError.Unsupported(span, reason)) => core.panic.panic_fmt(f"unsupported partition lowering at {span.begin}"),
        failure(LoweringError.Borrow(span, _, _)) => core.panic.panic_fmt(f"unexpected borrow error at {span.begin}"),
        failure(LoweringError.BorrowGap(gap)) => core.panic.panic_fmt(f"borrow lowering gap at {gap.span.begin}"),
        failure(LoweringError.SummaryRemapMiss(_)) => core.panic.panic("borrow summary remap miss")
    }
    let program = verified.program()
    let function = read program.modules[0usize].functions[0usize]
    var indexes = false
    var compares = false
    for block in function.blocks.as_slice() {
        for instruction in block.instructions.as_slice() {
            if let Operation.SliceIndex(_, _, _, _, _) = instruction.operation { indexes = true }
            if let Operation.Compare(nylon_ir.Comparison.LessEqual, Scalar.U8, _, _) = instruction.operation { compares = true }
        }
    }
    assert(indexes && compares, "the binary search must load an element and evaluate the capturing predicate")
}

@test
fn lower_owned_regional_cursor(): Unit throws LoweringError {
    let app = b"type Cursor<region r> { values: read [usize] from r; index: usize }\nextend<region r> Cursor<region r> { mut fn next(): usize { let value = self.values[self.index]; self.index += 1usize; value } }\nfn sum<region r>(read values: [usize] from r): usize { var cursor = Cursor(read values, 0usize); cursor.next() + cursor.next() }\nfn main(): i32 { let entries = [7usize, 11usize]; if sum(read entries[..]) == 18usize { 0 } else { 1 } }"
    let verified = try lower_mounted_test(app, b"")
    var keeps_region = false
    let program = verified.program()
    for function in program.modules[0usize].functions.as_slice() {
        for root in function.owned.as_slice() {
            if let present((_, backing)) = program.types.region_product_of(root.value_type),
                let nylon_types.SliceBacking.Parameter(0usize) = backing {
                keeps_region = true
            }
        }
    }
    assert(keeps_region, "owned cursor storage must keep the incoming slice region")
}

@test
fn lower_readonly_regional_product_fields(): Unit throws LoweringError {
    let verified = try lower_mounted_test(
        b"type Entry { value: usize; drop {} }\ntype Views<region r> { bytes: read [u8] from r; entries: read [Entry] from r }\ntype Cursor<region r> { views: Views<region r>; offset: usize; entry: read Entry from r }\nfn size<region r>(read cursor: Cursor<region r>): usize { cursor.views.bytes.len() + cursor.views.entries[cursor.offset].value + cursor.entry.value }\nfn main(): i32 { 0 }",
        b"")
    let program = verified.program()
    let size = read program.modules[0usize].functions[0usize]
    let present(cursor) = program.types.read_product_place(size.parameters[0usize]) else {
        core.panic.panic("regional owner must enter the function as a readonly place")
    }
    let present(id) = program.types.product_of(nylon_ir.nominal_product(program, cursor).or_panic().fields[0usize]) else {
        core.panic.panic("the nested storage must retain its product identity")
    }
    assert(nylon_ir.nominal_product(program, cursor).or_panic().fields[2usize].is(program.types.place(Pointee.Product(ProductId(0usize, 0usize)), PointerAccess.Read)),
        "a stored readonly reference must retain its pointee identity")
    let fields = read nylon_ir.nominal_product(program, id).or_panic().fields
    let present((el1, sb1)) = program.types.tracked_slice_of(fields[1usize]) else {
        core.panic.panic("the non-Copy slice element must keep its nominal identity")
    }
    let SliceElement.Product(entry) = el1 else { core.panic.panic("the non-Copy slice element must keep its nominal identity") }
    let SliceBacking.Anonymous = sb1 else { core.panic.panic("the non-Copy slice element must keep its nominal identity") }
    assert(fields[0usize].is(program.types.find_tracked_slice(SliceElement.Byte, SliceBacking.Anonymous).or_panic()) && entry.is(ProductId(0usize, 0usize)),
        "both readonly fields must retain their element types")
}

@test
fn lower_concrete_specialized_destructor(): Unit throws LoweringError {
    let verified = try lower_mounted_test(
        b"import dependency.Guard32\nfn dispose(take guard: Guard32): Unit { let _ = take guard }\nfn main(): i32 { 42 }",
        b"copy type T {}\npub type Guard<T> { value: T; other: usize; drop { self.other = core.mem.size_of<T>() + core.mem.size_of<Self>() } }\npub alias Guard32 = Guard<i32>")
    let program = verified.program()
    let user = read program.modules[0usize].functions[0usize]
    let present(product) = program.types.product_of(user.parameters[0usize]) else { core.panic.panic("expected an owned specialized parameter") }
    let specialized = nylon_ir.product(program, product).or_panic()
    let destructor_id = specialized.destructor
    let destructor = destructor_id.or_panic()
    assert(destructor.module_index == product.module_index && !specialized.copyable,
        "specialization must retain its owned destructor from the declaring module")
    let body = read program.modules[destructor.module_index].functions[destructor.index]
    var element_size = false
    var guard_size = false
    for block in body.blocks.as_slice() {
        for instruction in block.instructions.as_slice() {
            if let Operation.Integer(Scalar.Usize, 4) = instruction.operation { element_size = true }
            if let Operation.Integer(Scalar.Usize, 16) = instruction.operation { guard_size = true }
        }
    }
    assert(element_size && guard_size, "destructor must use the concrete layouts of T and Self")
    for block in user.blocks.as_slice() {
        for instruction in block.instructions.as_slice() {
            if let Operation.DropOwned(_) = instruction.operation { return }
        }
    }
    core.panic.panic("owned specialized argument was not dropped")
}

@test
fn specialized_destructor_cannot_escape_place_authority(): Unit {
    let cases = [
        ("type Guard<T> { value: T; drop { self.value = 42 } }\nfn bad(read guard: Guard<i32>): Unit { guard.value = 0 }",
            "cannot write through a read parameter"),
        ("type Guard<T> { value: T; drop { let _ = take self } }\nfn consume(take guard: Guard<i32>): Unit { let _ = take guard }",
            "cannot move out of a viewed place")
    ]
    let mounts = alloc.vec.from_array([Map<List<u8>, usize>()])
    for (source, message) in cases {
        let sources = alloc.vec.from_array([mounted_test_source(source.as_bytes(), 0usize)])
        let failure(error) = take capture frontend.check_modules(sources, mounts, false) else {
            core.panic.panic("accepted an operation outside the specialized owner's place authority")
        }
        let frontend.CheckPhase.Ownership = error.phase else { core.panic.panic(error.message()) }
        assert(error.message() == message, "unexpected ownership diagnostic")
    }
}

@test
fn forward_nominal_raw_pointer(): Unit throws LoweringError {
    let verified = try lower_mounted_test(
        b"import dependency.Bucket\nfn pass(p: ptr<mut Bucket<u8>>): ptr<mut Bucket<u8>> { p }\nfn bytes(p: ptr<mut Bucket<u8>>): ptr<mut u8> { let q = pass(p); q.cast<u8>() }\nfn main(): i32 { 42 }",
        b"pub copy type Bucket<T> { value: T }")
    let program = verified.program()
    let output = program.modules[0usize].functions[0usize].result
    let present(pointer) = program.types.pointer_of(output) else { core.panic.panic("expected a raw pointer return") }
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
    let present(pointer) = program.types.pointer_of(function.result) else { core.panic.panic("expected a pointer result") }
    let Pointee.Product(node) = pointer.pointee else { core.panic.panic("expected a nominal pointee") }
    let layout = nylon_ir.product(program, node).or_panic()
    let exact = program.types.thin_pointer(nylon_types.ThinPointer(nylon_types.PointerAccess.Mut, Pointee.Product(node)))
    assert(node.module_index == 1usize && layout.fields[0usize].is(exact) &&
        function.parameters[0usize].is(exact) && function.result.is(exact),
        "recursive pointer must retain exact access and pointee in storage and transport")
    let present(guard) = program.types.product_of(program.modules[0usize].functions[1usize].parameters[0usize]) else {
        core.panic.panic("expected a specialized owner")
    }
    assert(nylon_ir.product(program, guard).or_panic().destructor.is_present(),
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
        let frontend.CheckPhase.Type = error.phase else { core.panic.panic(error.message()) }
        if error.message() != message { core.panic.panic(error.message()) }
    }
}

@test
fn unsupported_pointer_pointee_keeps_products_layout_only(): Unit throws LoweringError {
    let verified = try lower_mounted_test(
        b"@layout(C)\ncopy type Foreign { value: u32 }\ncopy type Link { payload: ptr<mut Foreign>; next: ptr<mut Node> }\ncopy type Node { link: Link }\ncopy type Root { next: ptr<mut Node> }\nfn main(): i32 { core.mem.size_of<Root>() as i32 }",
        b"")
    let program = verified.program()
    assert(nylon_ir.product(program, nylon_types.ProductId(0usize, 3usize)).is_none(),
        "a transitively unsupported pointee must not materialize its containers")
}

@test
fn lower_throwing_copy_tuple(): Unit throws LoweringError {
    let verified = try lower_mounted_test(
        b"import dependency.{Layout, Pair, extent}\nfn readback(fail: bool): i32 throws i32 { let pair: Pair = try extent<u8>(fail); (pair.0.size + pair.1) as i32 }\nfn main(): i32 { 0 }",
        b"pub copy type Layout { pub size: usize }\npub alias Pair = (Layout, usize)\npub fn extent<T>(fail: bool): (Layout, usize) throws i32 { if fail { throw 7i32 } else { (Layout(16usize), 26usize) } }")
    let program = verified.program()
    let present(product) = program.types.product_of(program.modules[1usize].functions[0usize].result) else {
        core.panic.panic("expected a structural tuple result")
    }
    let tuple = nylon_ir.product(program, product).or_panic()
    let present(layout) = program.types.product_of(tuple.fields[0usize]) else { core.panic.panic("lost the nominal tuple element") }
    assert(layout.module_index == 1usize && tuple.copyable && tuple.fields[1usize].is(DataType.from_scalar(Scalar.Usize)),
        "throwing specialization must preserve ordered element identities")
    let mounts = alloc.vec.from_array([Map<List<u8>, usize>()])
    let source = b"copy type Layout { size: usize }\ncopy type Other { size: usize }\nfn wrong<T>(): (Layout, usize) throws i32 { (Other(16usize), 26usize) }"
    let sources = alloc.vec.from_array([mounted_test_source(source, 0usize)])
    let failure(error) = take capture frontend.check_modules(sources, mounts, false) else {
        core.panic.panic("accepted a different nominal tuple element")
    }
    let frontend.CheckPhase.Type = error.phase else { core.panic.panic(error.message()) }
    assert(error.message() == "expression does not match the generic signature", "unexpected tuple element diagnostic")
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
                    if let EffectPayload.Value(nylon_types.CopyPayload.Product(tuple)) = outcome.ok {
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
        if error.message() != message { core.panic.panic(error.message()) }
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
    let present(product) = program.types.product_of(expected) else { core.panic.panic("expected a concrete owner result") }
    let owner = nylon_ir.product(program, product).or_panic()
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
        Terminator.Invoke(nylon_ir.InvokeTarget.DirectOwned(target, present(root), none), _, _, _, _) => (target, root),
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
    let frontend.CheckPhase.Type = error.phase else { core.panic.panic(error.message()) }
    assert(error.message() == "expression does not match the generic signature", "unexpected constructor mismatch diagnostic")
}

@test
fn lower_new_dependent_owner_with_destructor(): Unit throws LoweringError {
    let verified = try lower_mounted_test(
        b"copy type Global {}\ntype Guard<A> { pointer: ptr<mut A>; drop { let _ = core.mem.size_of<A>() } }\nunsafe const fn make<A>(p: ptr<mut A>): Guard<A> { Guard(p) }\nfn consume(p: ptr<mut Global>): Unit { let guard = unsafe { make(p) }; let _ = take guard }\nfn main(): i32 { 0 }", b"")
    let program = verified.program()
    let consumer = read program.modules[0usize].functions[0usize]
    for block in consumer.blocks.as_slice() {
        for instruction in block.instructions.as_slice() {
            if let Operation.DropOwned(root) = instruction.operation {
                let present(product) = program.types.product_of(consumer.owned[root].value_type) else {
                    core.panic.panic("expected the inferred owner")
                }
                let destructor_id = nylon_ir.product(program, product).or_panic().destructor
                let destructor = destructor_id.or_panic()
                assert(!program.modules[destructor.module_index].functions[destructor.index].blocks.is_empty(),
                    "the inferred owner must have a checked destructor body")
                return
            }
        }
    }
    core.panic.panic("the inferred owner was not dropped by the caller")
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
        let frontend.CheckPhase.Type = error.phase else { core.panic.panic(error.message()) }
        if error.message() != message { core.panic.panic(error.message()) }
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
    let frontend.CheckPhase.Type = error.phase else { core.panic.panic(error.message()) }
    if error.message() != "argument does not match the parameter type" { core.panic.panic(error.message()) }
}

@test
fn lower_destructor_raw_witness_call(): Unit throws LoweringError {
    let verified = try lower_mounted_test(
        b"import dependency.{Global, Guard, Layout, make}\nfn dispose(p: ptr<mut u8>, layout: Layout, allocator: ptr<mut Global>): Unit { let guard = unsafe { make<Global>(p, layout, allocator) }; let _ = take guard }\nfn register(take guard: Guard<Global>): Unit { let _ = take guard }\nfn main(): i32 { 42 }",
        b"pub copy type Layout { size: usize }\npub unsafe interface Allocator { mut unsafe fn deallocate(p: ptr<mut u8>, layout: Layout): Unit; }\npub copy type Global { count: usize }\nunsafe extend Global implements Allocator { mut unsafe fn deallocate(p: ptr<mut u8>, layout: Layout): Unit { self.count = layout.size } }\npub type Guard<A: Allocator> { p: ptr<mut u8>; layout: Layout; a: ptr<mut A>; drop { if self.layout.size != 0usize { unsafe { (*self.a).deallocate(self.p, self.layout) } } } }\npub unsafe const fn make<A: Allocator>(p: ptr<mut u8>, layout: Layout, a: ptr<mut A>): Guard<A> { Guard(p, layout, a) }")
    let program = verified.program()
    let present(guard) = program.types.product_of(program.modules[0usize].functions[1usize].parameters[0usize]) else {
        core.panic.panic("expected a specialized owner")
    }
    let product = nylon_ir.product(program, guard).or_panic()
    let present(destructor_id) = product.destructor else { core.panic.panic("expected a registered destructor") }
    let destructor = read program.modules[destructor_id.module_index].functions[destructor_id.index]
    for block in destructor.blocks.as_slice() {
        for instruction in block.instructions.as_slice() {
            match read instruction.operation {
                Operation.RawWitnessCall(target, field, arguments) => {
                    let witness = read program.modules[target.module_index].functions[target.index]
                    let present(allocator) = program.types.mut_product_place(witness.parameters[0usize]) else {
                        core.panic.panic("expected a mutable witness receiver")
                    }
                    assert(field == 2usize && arguments.len() == 3usize && witness.unsafe_call &&
                        product.fields[field].is(program.types.thin_pointer(nylon_types.ThinPointer(nylon_types.PointerAccess.Mut, Pointee.Product(allocator)))),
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
        if error.phase as u32 != phase as u32 || error.message() != message { core.panic.panic(error.message()) }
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
    let program = verified.program()
    let function = read program.modules[0usize].functions[1usize]
    for block in function.blocks.as_slice() {
        if let Terminator.BranchReadVariant(_, 2usize, _, yes, _) = block.terminator {
            let present(_) = program.types.read_product_place(function.blocks[yes.block].parameters[0usize]) else {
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
        Terminator.Invoke(nylon_ir.InvokeTarget.DirectOwned(_, present(_), present(_)), _, _, _, _) => {},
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
        Terminator.Invoke(nylon_ir.InvokeTarget.DirectOwned(_, present(_), none), _, _, _, _) => {},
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
        failure(error) => core.panic.panic(error.message())
    }
    checked[0usize].products[0usize].copyable = false
    checked[0usize].products[0usize].destructor = present(frontend.FunctionId(0usize, 0usize))
    let verified = try lower(sources, mut checked)
    let program = verified.program()
    assert(program.modules[0usize].functions[3usize].owned.len() == 2usize, "default helpers did not materialize both owned roots")
}
