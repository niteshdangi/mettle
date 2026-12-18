import alloc.hash_map.Map
import alloc.string.String
import alloc.vec.List
import core.iter.Iterator
import nylon_foundation.Span
import nylon_syntax.{ Kind, NodeId, NodeKind, Parsed }
import nylon_types.{ DataType, EnumRepresentation, FieldType, Pointee, PointerAccess, ProductId, Scalar }
import super.{ ActiveItem, Binding, BodyFacts, CheckError, CheckPhase, CheckReason, CheckedModule, ModuleLink, ModuleVisibility, MutArgument, SourceFile, SourceModule, active_items, check_modules, child, expand_modules, name, node, prepare_test_functions, unsupported }
import super.error_reporting.{ record_error, same_error }

fn check_test_source(read source: [u8], read assemblies: [u32] = []): (Parsed, CheckedModule) throws CheckError {
    let parsed = if assemblies.is_empty() { nylon_syntax.parse(source, 0u32) }
        else { nylon_syntax.parse_expanded(source, 0u32, assemblies) }
    let items = try active_items(source, parsed, List<String>())
    var sources = List<SourceModule>()
    sources.push(SourceModule(present(SourceFile(source.to_vec(), take parsed, List<(u32, usize)>())),
        0usize, Map<List<u8>, ModuleLink>(), 0usize, none, take items, 0u8))
    var mounts = List<Map<List<u8>, usize>>()
    mounts.push(Map<List<u8>, usize>())
    var checked = try check_modules(sources, mounts, false)
    let input = sources.pop().or_panic()
    let content = (take input.content).or_panic()
    (take content.syntax, checked.pop().or_panic())
}

fn check_import_source(read source: [u8], mode: u8): Unit throws CheckError {
    let parsed = nylon_syntax.parse(source, 0u32)
    let items = try active_items(source, parsed, List<String>())
    var root_modules = Map<List<u8>, ModuleLink>()
    var mounts = List<Map<List<u8>, usize>>()
    var package_mounts = Map<List<u8>, usize>()
    var libraries = Map<List<u8>, usize>()
    var sources = List<SourceModule>()
    if mode == 2u8 { let _ = package_mounts.insert(b"std".to_vec(), 1usize) }
    if mode == 3u8 { let _ = root_modules.insert(b"std".to_vec(), ModuleLink(1usize, ModuleVisibility.Private)) }
    sources.push(SourceModule(present(SourceFile(source.to_vec(), take parsed, List<(u32, usize)>())),
        0usize, take root_modules, 0usize, none, take items, 0u8))
    mounts.push(take package_mounts)
    if mode != 0u8 {
        if mode == 1u8 { let _ = libraries.insert(b"std".to_vec(), 1usize) }
        let root = b"pub module fs;\npub fn answer(): i32 { 42 }"
        let file = b"pub fn answer(): i32 { 42 }"
        let root_parsed = nylon_syntax.parse(root, 1u32)
        let file_parsed = nylon_syntax.parse(file, 2u32)
        let root_items = try active_items(root, root_parsed, List<String>())
        let file_items = try active_items(file, file_parsed, List<String>())
        var modules = Map<List<u8>, ModuleLink>()
        let _ = modules.insert(b"fs".to_vec(), ModuleLink(2usize, ModuleVisibility.Public))
        sources.push(SourceModule(present(SourceFile(root.to_vec(), take root_parsed, List<(u32, usize)>())),
            1usize, take modules, 1usize, none, take root_items, 0u8))
        sources.push(SourceModule(present(SourceFile(file.to_vec(), take file_parsed, List<(u32, usize)>())),
            2usize, Map<List<u8>, ModuleLink>(), 1usize, present(1usize), take file_items, 0u8))
        mounts.push(Map<List<u8>, usize>())
    }
    let _ = try check_modules(sources, mounts, false, libraries)
}

@test
fn unmounted_standard_imports_report_the_unavailable_symbol(): Unit {
    let absent = [
        ("import std.fs as alias;", 0u32, "import std.fs as alias"),
        ("import std.{fs as alias, answer};", 12u32, "fs"),
        ("import alloc.{missing};", 14u32, "missing"),
        ("import std;", 0u32, "import std"),
        ("import std.*;", 0u32, "import std"),
        ("import unknown;", 0u32, "import unknown")
    ]
    for (source, begin, lexeme) in read absent {
        let failure(error) = capture check_import_source(source.as_bytes(), 0u8) else {
            panic("accepted an unmounted standard library import")
        }
        let CheckPhase.Name = error.phase else { panic("unmounted import was a feature error") }
        assert(error.message() == "unresolved or inaccessible import" && error.span.begin == begin, "wrong unmounted import diagnostic")
        let bytes = source.as_bytes()
        assert(read bytes[begin as usize..begin as usize + lexeme.as_bytes().len()] == lexeme.as_bytes(),
            "wrong unmounted import symbol")
    }
    for mode in [1u8, 2u8] {
        let _ = (capture check_import_source(b"import std.{fs as alias, answer};\nfn main(): i32 { alias.answer() + answer() }", mode)).or_panic()
        let _ = (capture check_import_source(b"import std.fs.answer;\nfn main(): i32 { answer() }", mode)).or_panic()
        let failure(error) = capture check_import_source(b"import std.{fs, missing};", mode) else {
            panic("accepted a missing symbol from a mounted standard library")
        }
        let CheckPhase.Name = error.phase else { panic("missing mounted import was not a name error") }
        assert(error.span.begin == 16u32 && error.message() == "unresolved or inaccessible import",
            "wrong mounted import selector")
    }
    let _ = (capture check_import_source(b"module std;\nimport std.fs.answer;\nfn main(): i32 { answer() }", 3u8)).or_panic()
}

@test
fn diagnostic_reasons_separate_recovery_from_unsupported(): Unit {
    let span = nylon_foundation.Span(3u32, 10u32, 15u32)
    let moved = nylon_foundation.Span(3u32, 20u32, 25u32)
    let several = super.several_errors(span)
    let fallback = super.error_reporting.unsupported_constant_expression(span)
    let non_const = super.error_reporting.non_const_call_in_constant(span)
    let unsupported = unsupported(span)
    let feature = CheckError(CheckPhase.Feature, span, "unsupported operator in native required constant")
    assert(several.reason.is(CheckReason.SeveralErrors) && super.is_several_errors(several), "missing several-errors reason")
    assert(fallback.reason.is(CheckReason.UnsupportedConstantExpression) && super.error_reporting.is_constant_fallback(fallback), "missing constant fallback reason")
    assert(non_const.reason.is(CheckReason.NonConstCall) && super.error_reporting.is_constant_fallback(non_const), "missing non-const fallback reason")
    assert(unsupported.reason.is(CheckReason.Unsupported) && !super.error_reporting.is_constant_fallback(unsupported) &&
        !super.is_several_errors(unsupported), "unsupported feature was classified as recovery")
    assert(feature.reason.is(CheckReason.UnsupportedFeature) && !super.error_reporting.is_constant_fallback(feature),
        "true unsupported operator was classified as recovery")
    assert(!super.error_reporting.is_constant_fallback(several) && !super.is_several_errors(fallback), "recovery reasons overlap")
    let legacy = CheckError(CheckPhase.Name, span, "ambiguous import")
    assert(legacy.reason.is(CheckReason.AmbiguousImport), "legacy site did not acquire its migration reason")
    assert(legacy.at(moved).reason.is(CheckReason.AmbiguousImport) && legacy.at(moved).span.begin == moved.begin, "relocating lost the reason")
    let distinct = CheckError(CheckPhase.Feature, span, "several errors were reported", CheckReason.Unsupported)
    assert(!super.is_several_errors(distinct), "diagnostic decisions still depend on message wording")
    let same_message = CheckError(CheckPhase.Feature, span, unsupported.message(), CheckReason.SeveralErrors)
    assert(!super.error_reporting.same_error(unsupported, same_message), "distinct reasons with the same message were collapsed")
    let required = super.syntax_access.unsupported_reason(span, CheckReason.UnsupportedRequiredConstant)
    let pointer = super.syntax_access.unsupported_reason(span, CheckReason.UnsupportedPointerCast)
    let foreign = super.syntax_access.unsupported_reason(span, CheckReason.UnsupportedForeignCall)
    let callable = super.syntax_access.unsupported_reason(span, CheckReason.UnsupportedCallableValue)
    assert(required.reason.is(CheckReason.UnsupportedRequiredConstant) && pointer.reason.is(CheckReason.UnsupportedPointerCast) &&
        foreign.reason.is(CheckReason.UnsupportedForeignCall) && callable.reason.is(CheckReason.UnsupportedCallableValue),
        "unsupported value sites lost their specific reasons")
    assert(required.message() == unsupported.message() && !super.error_reporting.same_error(required, pointer),
        "specific unsupported reasons must remain distinct without changing the displayed text")
}

@test
fn statement_unsupported_reasons_preserve_the_generic_diagnostic(): Unit {
    let required = b"const VALUE: i32 = { return 1 }"
    let failure(error) = take capture check_test_source(required) else { panic("accepted a return in a required constant") }
    assert(error.reason.is(CheckReason.UnsupportedRequiredConstant) && error.phase as u32 == CheckPhase.Feature as u32 &&
        error.message() == unsupported(error.span).message() && read required[error.span.begin as usize..error.span.end as usize] == b"return 1",
        "required-constant return lost its reason, message, or span")
    let assembly = b"fn main(): i32 { var n = 1; let alias = mut n; unsafe { asm!(\"nop\", out = out(reg) alias) }; 0 }"
    var opening = 0u32
    for index in 0usize..assembly.len() - 5usize {
        if read assembly[index..index + 5usize] == b"asm!(" { opening = (index + 4usize) as u32; break }
    }
    assert(opening != 0u32, "missing assembly opening in statement diagnostic test")
    let failure(output) = take capture check_test_source(assembly, [opening]) else { panic("accepted an unsupported assembly output binding") }
    assert(output.reason.is(CheckReason.Assembly) && output.phase as u32 == CheckPhase.Feature as u32 &&
        output.message() == unsupported(output.span).message() && read assembly[output.span.begin as usize..output.span.end as usize] == b"alias",
        "unsupported assembly output lost its reason, message, or span")
}

@test
fn syntax_and_generic_demand_reasons_preserve_diagnostic_identity(): Unit {
    let span = Span(4u32, 7u32, 14u32)
    let moved = Span(4u32, 9u32, 16u32)
    let failure(scalar) = capture super.syntax_access.scalar_spelling(b"invalid", span) else {
        panic("accepted an unknown scalar spelling")
    }
    assert(scalar.reason.is(CheckReason.ScalarSpelling) && scalar.phase as u32 == CheckPhase.Feature as u32 &&
        scalar.span.begin == span.begin && scalar.span.end == span.end && scalar.message() == unsupported(span).message(),
        "unknown scalar spelling lost its reason, phase, span, or message")
    let array = super.syntax_access.unsupported_reason(span, CheckReason.GenericArrayDemand)
    let outcome = super.syntax_access.unsupported_reason(span, CheckReason.GenericOutcomeDemand)
    let product = super.syntax_access.unsupported_reason(span, CheckReason.GenericProductDemand)
    assert(array.reason.is(CheckReason.GenericArrayDemand) && outcome.reason.is(CheckReason.GenericOutcomeDemand) &&
        product.reason.is(CheckReason.GenericProductDemand) && product.at(moved).reason.is(CheckReason.GenericProductDemand),
        "generic demands lost their distinct or relocated reasons")
    assert(array.message() == outcome.message() && array.message() == product.message() &&
        !same_error(array, outcome) && !same_error(outcome, product), "generic demands lost diagnostic identity")
}

@test
fn missing_syntax_root_keeps_available_source_or_explicit_no_source(): Unit {
    let parsed = nylon_syntax.parse_assembly_arguments(b"", Span(7u32, 1u32, 2u32), false)
    let failure(error) = capture super.syntax_access.root_node(parsed) else { panic("accepted a missing syntax root") }
    assert(error.reason.is(CheckReason.SyntaxRoot) && error.span.has_source() && error.span.source == 7u32 &&
        error.span.begin == 1u32 && error.span.end == 2u32, "missing syntax root lost the parser's source location")
    var token_only = nylon_syntax.parse(b"fn f() {}", 7u32)
    token_only.root = none
    let failure(token) = capture super.syntax_access.root_node(token_only) else { panic("accepted a missing token-backed root") }
    assert(token.span.has_source() && token.span.source == 7u32 && token.span.begin == 0u32 && token.span.end == 2u32,
        "missing syntax root lost the first token's source location")
    let empty = Parsed(List<nylon_syntax.Token>(), List<nylon_syntax.SyntaxNode>(), List<NodeId>(), none, nylon_foundation.Diagnostics())
    let failure(absent) = capture super.syntax_access.root_node(empty) else { panic("accepted an empty syntax root") }
    assert(absent.reason.is(CheckReason.SyntaxRoot) && !absent.span.has_source(),
        "a missing syntax root without source must not point at source zero")
}

@test
fn unsupported_binding_and_borrow_reasons_keep_their_recovery_roles(): Unit {
    let array = b"fn f(): i32 { let [first] = [1]; first }"
    let failure(pattern) = take capture check_test_source(array) else { panic("accepted an unsupported array binding pattern") }
    assert(pattern.reason.is(CheckReason.UnsupportedPatternShape) && pattern.phase as u32 == CheckPhase.Feature as u32 &&
        pattern.message() == unsupported(pattern.span).message() && read array[pattern.span.begin as usize..pattern.span.end as usize] == b"[first]",
        "unsupported array binding lost its reason, message, or span")
    let tuple = b"fn f(): i32 { var (left, right) = (1, 2); left }"
    let failure(binding) = take capture check_test_source(tuple) else { panic("accepted a writable tuple binding") }
    assert(binding.reason.is(CheckReason.UnsupportedPatternBinding) && binding.phase as u32 == CheckPhase.Feature as u32 &&
        binding.message() == unsupported(binding.span).message() && read tuple[binding.span.begin as usize..binding.span.end as usize] == b"(left, right)",
        "unsupported tuple binding lost its reason, message, or span")
    let span = Span(3u32, 7u32, 12u32)
    let failure(borrow) = capture super.require_borrow_field(super.ValueType.Concrete(Scalar.Unit), span) else {
        panic("accepted a non-storable borrowed field")
    }
    assert(borrow.reason.is(CheckReason.GenericPrecheck) && borrow.phase as u32 == CheckPhase.Feature as u32 &&
        borrow.message() == unsupported(span).message() && borrow.span.begin == span.begin && borrow.span.end == span.end &&
        !super.error_reporting.is_constant_fallback(borrow),
        "borrowed field must retain the generic precheck fallback without changing its diagnostic")
}

@test
fn diagnostic_phase_fallbacks_and_relocation_keep_typed_reasons(): Unit {
    let span = Span(3u32, 10u32, 15u32)
    let moved = Span(3u32, 20u32, 25u32)
    let ordinary = CheckError(CheckPhase.Type, span, "an ordinary type diagnostic")
    assert(ordinary.text == "an ordinary type diagnostic" && ordinary.message() == ordinary.text &&
        ordinary.at(moved).message() == ordinary.text, "diagnostic text accessor or relocation lost its message")
    assert(ordinary.reason.is(CheckReason.TypeChecking) && ordinary.at(moved).reason.is(CheckReason.TypeChecking),
        "ordinary type errors lost their phase reason during relocation")
    let explicit = CheckError(CheckPhase.Type, span, "an ordinary type diagnostic", CheckReason.ScalarMismatch)
    assert(explicit.at(moved).reason.is(CheckReason.ScalarMismatch) && !same_error(ordinary, explicit),
        "explicit reasons must override phase fallback and remain distinct")
    let feature = CheckError(CheckPhase.Feature, span, "another unsupported feature")
    assert(feature.reason.is(CheckReason.UnsupportedFeature) && !super.error_reporting.is_constant_fallback(feature) &&
        !super.is_several_errors(feature), "ordinary feature diagnostics must not become recovery")
    for (phase, reason) in [(CheckPhase.CapturedFormat, CheckReason.CapturedFormat), (CheckPhase.Lex, CheckReason.Lexical),
        (CheckPhase.Name, CheckReason.NameResolution), (CheckPhase.Signature, CheckReason.Signature),
        (CheckPhase.Attribute, CheckReason.Attribute), (CheckPhase.Macro, CheckReason.Macro), (CheckPhase.Parse, CheckReason.Parse),
        (CheckPhase.Limit, CheckReason.LimitExceeded), (CheckPhase.Unsafe, CheckReason.UnsafeOperation),
        (CheckPhase.Ownership, CheckReason.Ownership), (CheckPhase.Effects, CheckReason.Effects), (CheckPhase.Region, CheckReason.Region),
        (CheckPhase.Assembly, CheckReason.Assembly), (CheckPhase.Alignment, CheckReason.Alignment)] {
        let diagnostic = CheckError(phase, span, "ordinary phase diagnostic")
        assert(diagnostic.reason.is(reason), "missing phase fallback reason")
    }
    let non_const = ["non-const function cannot be called in a constant expression",
        "only const functions can be called in a constant expression", "call to non-const function in a constant expression",
        "call to non-const function 'deref' in a constant expression", "call to non-const function 'deref_mut' in a constant expression"]
    for message in read non_const {
        let diagnostic = CheckError(CheckPhase.Constant, span, message)
        assert(diagnostic.reason.is(CheckReason.NonConstCall) && super.error_reporting.is_constant_fallback(diagnostic),
            "non-const call spelling lost its recovery reason")
    }
    let mismatches = ["expected i32, found bool", "expected i32, found Unit", "expected bool, found i32",
        "expected bool, found Unit", "expected Unit, found i32", "expected Unit, found bool",
        "scalar type does not match the expected type"]
    for message in read mismatches {
        assert(CheckError(CheckPhase.Type, span, message).reason.is(CheckReason.ScalarMismatch),
            "scalar mismatch spelling lost its reason")
    }
    assert(CheckError(CheckPhase.Constant, span, "division by zero in constant expression").reason.is(CheckReason.ConstantEvaluation),
        "an ordinary constant failure must not become a recovery sentinel")
}

@test
fn constant_recovery_keeps_its_diagnostic_reason(): Unit {
    let valid = b"const fn value(): i32 { 42 }\nconst VALUE: i32 = value()"
    let _ = (capture check_test_source(valid)).or_panic()
    let failure(invalid) = take capture check_test_source(b"fn value(): i32 { 42 }\nconst VALUE: i32 = value()") else {
        panic("accepted a non-const call in a constant initializer")
    }
    assert(invalid.reason.is(CheckReason.InvalidConstantInitializer), "invalid initializer lost its public reason")
    assert(invalid.message().ends_with("requires a validated constant expression"), "invalid initializer diagnostic changed")
}

@test
fn foreign_callable_contract_checks_abi_and_safety(): Unit {
    let c_source = """
        extern "C" { unsafe fn accept(callback: extern "C" fn(i8): i8): Unit; }
        extern "C" fn increment(value: i8): i8 { value + 1i8 }
        fn run(): Unit {
            let callback: extern "C" fn(i8): i8 = increment
            let _ = callback(41i8)
            unsafe { accept(callback) }
        }
        """
    let _ = (capture check_test_source(c_source.as_bytes())).or_panic()

    let unwind_source = """
        extern "C-unwind" { unsafe fn accept(callback: unsafe extern "C-unwind" fn(i8): i8): Unit; }
        unsafe extern "C-unwind" fn increment(value: i8): i8 { value + 1i8 }
        fn run(): Unit {
            let callback: unsafe extern "C-unwind" fn(i8): i8 = increment
            let _ = unsafe { callback(41i8) }
            unsafe { accept(callback) }
        }
        """
    let _ = (capture check_test_source(unwind_source.as_bytes())).or_panic()

    let failure(unwind_abi) = take capture check_test_source("""
        extern "C" fn ordinary(value: i8): i8 { value }
        fn run(): Unit { let callback: unsafe extern "C-unwind" fn(i8): i8 = ordinary }
        """.as_bytes()) else { panic("converted an ordinary C callback to C-unwind") }
    let CheckPhase.Type = unwind_abi.phase else { panic("expected a distinct unwind ABI error") }

    let failure(abi) = take capture check_test_source("""
        extern "C" { unsafe fn accept(callback: extern "C" fn(i8): i8): Unit; }
        fn increment(value: i8): i8 { value + 1i8 }
        fn run(): Unit { unsafe { accept(increment) } }
        """.as_bytes()) else { panic("accepted a native function as a C callback") }
    let CheckPhase.Type = abi.phase else { panic("expected a callable ABI error") }

    let failure(typed_abi) = take capture check_test_source("""
        extern "C" { unsafe fn accept(callback: extern "C" fn(i8): i8): Unit; }
        fn increment(value: i8): i8 { value + 1i8 }
        fn run(): Unit {
            let callback: fn(i8): i8 = increment
            unsafe { accept(callback) }
        }
        """.as_bytes()) else { panic("converted a typed native function pointer to the C ABI") }
    let CheckPhase.Type = typed_abi.phase else { panic("expected a typed callable ABI error") }

    let failure(safety) = take capture check_test_source("""
        fn run(callback: unsafe extern "C" fn(i8): i8): i8 { callback(1i8) }
        """.as_bytes()) else { panic("accepted a call through an unsafe C callback outside unsafe") }
    let CheckPhase.Unsafe = safety.phase else { panic("expected an unsafe call error") }
}

@test
fn never_failure_propagates_and_captures(): Unit {
    let source = """
        fn value(): i32 throws Never { 42 }
        fn forward(): i32 throws Never { try value() }
        fn run(): i32 { match capture forward() { success(result) => result } }
        """
    let _ = (capture check_test_source(source.as_bytes())).or_panic()
}

@test
fn repeat_length_reports_excessive_evaluation_depth(): Unit {
    var source = b"fn run(): Unit { let _ = [0u8; 1".to_vec()
    for _ in 0usize..160usize { source.extend_from_slice(b" + 1") }
    source.extend_from_slice(b"] }")
    let failure(error) = take capture check_test_source(source.as_slice()) else {
        panic("repeat length exceeded the evaluation depth without a diagnostic")
    }
    let CheckPhase.Limit = error.phase else { panic("expected an array length limit error") }
    assert(error.message() == "array length evaluation depth limit exceeded", "wrong repeat length diagnostic")
}

@test
fn sourced_optional_cell_parameter(): Unit {
    let prefix = """
        type State { count: i32 }
        static SLOT: core.cell.UnsafeCell<State?> = core.cell.UnsafeCell.new(none)
        fn state(read cell: core.cell.UnsafeCell<State?>, read other: core.cell.UnsafeCell<State?>): read State from cell {
        """
    let suffix = """
                present(payload) => read payload,
                none => core.intrinsics.abort()
            }
        }
        fn main(): i32 {
            unsafe { *SLOT.get() = present(State(42i32)) }
            state(SLOT, SLOT).count
        }
        """
    for form in [(false, true), (true, true), (false, false)] {
        let (explicit_return, valid) = form
        let spelling = if valid { "cell" } else { "other" }
        var bytes = prefix.as_bytes().to_vec()
        if explicit_return { bytes.extend_from_slice(b"return ") }
        bytes.extend_from_slice(b"match unsafe { read *")
        bytes.extend_from_slice(spelling.as_bytes())
        bytes.extend_from_slice(b".get() } {\n")
        bytes.extend_from_slice(suffix.as_bytes())
        let parsed = nylon_syntax.parse(bytes.as_slice(), 0u32)
        let items = (capture active_items(bytes.as_slice(), parsed, List<String>())).or_panic()
        var sources = List<SourceModule>()
        sources.push(SourceModule(present(SourceFile(take bytes, take parsed, List<(u32, usize)>())),
            0usize, Map<List<u8>, ModuleLink>(), 0usize, none, take items, 0u8))
        sources.push(SourceModule(present(SourceFile(List<u8>(), nylon_syntax.parse(b"", 1u32), List<(u32, usize)>())),
            1usize, Map<List<u8>, ModuleLink>(), 1usize, none, List<ActiveItem>(), 0u8))
        var mounts = List<Map<List<u8>, usize>>()
        mounts.push(Map<List<u8>, usize>())
        mounts.push(Map<List<u8>, usize>())
        var libraries = Map<List<u8>, usize>()
        let _ = libraries.insert(b"core".to_vec(), 1usize)
        let result = take capture check_modules(sources, mounts, true, libraries)
        if valid {
            let _ = (take result).or_panic()
        } else {
            let failure(error) = take result else { panic("accepted a payload from the wrong cell") }
            let CheckPhase.Region = error.phase else { core.panic.panic_fmt(f"{error.message()} at byte {error.span.begin}") }
            assert(error.message() == "returned cell payload must come from the declared input source", "wrong cell provenance diagnostic")
        }
    }
}

@test
fn harness_collects_active_package_entries(): Unit {
    var entry = b"module nested\nfn main(): i32 { 0 }\n".to_vec()
    let cutoff = entry.len() as u32
    entry.extend_from_slice(b"fn main(): i32 { nested.deep.exercise(); 42 }")
    let nested = b"module deep"
    let deep = b"@cfg(feature = \"disabled\")\n@test\nfn excluded(): Unit {}\n@test\n@ignore(\"slow\")\n@should_panic(\"expected\")\nfn exercise(): Unit {}\n@bench\nfn sample(): i32 { 42 }"
    let parsed = nylon_syntax.parse(entry.as_slice(), 0u32)
    let nested_parsed = nylon_syntax.parse(nested, 1u32)
    let deep_parsed = nylon_syntax.parse(deep, 2u32)
    let items = (capture active_items(entry.as_slice(), parsed, List<String>())).or_panic()
    let nested_items = (capture active_items(nested, nested_parsed, List<String>())).or_panic()
    let deep_items = (capture active_items(deep, deep_parsed, List<String>())).or_panic()
    var links = Map<List<u8>, ModuleLink>()
    let _ = links.insert(b"nested".to_vec(), ModuleLink(1usize, ModuleVisibility.Private))
    var nested_links = Map<List<u8>, ModuleLink>()
    let _ = nested_links.insert(b"deep".to_vec(), ModuleLink(2usize, ModuleVisibility.Private))
    var sources = List<SourceModule>()
    sources.push(SourceModule(present(SourceFile(take entry, take parsed, List<(u32, usize)>())),
        0usize, take links, 0usize, none, take items, 0u8))
    sources.push(SourceModule(present(SourceFile(nested.to_vec(), take nested_parsed, List<(u32, usize)>())),
        1usize, take nested_links, 0usize, present(0usize), take nested_items, 0u8))
    sources.push(SourceModule(present(SourceFile(deep.to_vec(), take deep_parsed, List<(u32, usize)>())),
        2usize, Map<List<u8>, ModuleLink>(), 0usize, present(1usize), take deep_items, 0u8))
    let tests = (capture prepare_test_functions(mut sources, 0usize, present(cutoff))).or_panic()
    assert(tests.len() == 2usize, "inactive test was collected")
    let test = read tests[0usize]
    assert(test.path.len() == 3usize && test.path[0usize].as_slice() == b"nested" && test.path[1usize].as_slice() == b"deep" &&
        test.path[2usize].as_slice() == b"exercise" &&
        !test.bench && test.ignored && test.should_panic && test.ignore_reason.as_slice() == b"slow" &&
        test.panic_message.as_slice() == b"expected" && tests[1usize].bench, "harness metadata does not match the active declarations")
    var mounts = List<Map<List<u8>, usize>>()
    mounts.push(Map<List<u8>, usize>())
    let _ = (capture check_modules(sources, mounts, true)).or_panic()
}

@test
fn black_box_preserves_type_and_consumes_places(): Unit {
    let result = take capture check_test_source(
        b"type Owner { value: i32 }\ncopy type Fault { code: i32 }\nfn scalar(): u8 { core.hint.black_box<u8>(7u8) }\nfn move(take owner: Owner): Unit { let _ = core.hint.black_box(take owner) }\nfn attempt(): u8 throws Fault { 7u8 }\nfn roundtrip(): u8 { core.hint.black_box(()); match core.hint.black_box(capture attempt()) { success(value) => value, failure(_) => 0u8 } }"
    )
    let (_, checked) = match take result {
        success(value) => take value,
        failure(error) => core.panic.panic_fmt(f"{error.message()} at byte {error.span.begin}")
    }
    let scalar_body = read checked.bodies[0usize]
    let owner_body = read checked.bodies[1usize]
    var scalar = false
    var owned = false
    for expression in scalar_body.expressions.as_slice() {
        if let present(fact) = expression, let present(Binding.BlackBox(operand)) = fact.binding {
            let present(input) = scalar_body.expression(operand) else { panic("missing black_box operand") }
            scalar = if let present(Scalar.U8) = fact.scalar, let present(Scalar.U8) = input.scalar { true } else { false }
        }
    }
    for expression in owner_body.expressions.as_slice() {
        if let present(fact) = expression, let present(Binding.BlackBox(operand)) = fact.binding {
            let present(input) = owner_body.expression(operand) else { panic("missing black_box operand") }
            if let present(Binding.TakeOwned(parameter, slot)) = input.binding,
                let present(result) = fact.product, let present(source) = input.product {
                owned = parameter && slot == 0usize && result.is(source)
            }
        }
    }
    assert(scalar && owned, "black_box must retain the operand type and consume owned storage")
    let failure(error) = take capture check_test_source(
        b"type Owner { value: i32 }\nfn borrowed(read owner: Owner): Unit { let _ = core.hint.black_box(take owner) }"
    ) else { panic("black_box consumed borrowed storage") }
    let CheckPhase.Ownership = error.phase else { core.panic.panic_fmt(f"{error.message()} at byte {error.span.begin}") }
}

@test
fn generic_consuming_direct_callback(): Unit {
    let accepted = b"fn once<F: take fn(): i32>(take operation: F): i32 { operation() }\nfn answer(): i32 { 42 }\nfn run(): i32 { once(answer) + once(take fn(): i32 { 7 }) }"
    let _ = (capture check_test_source(accepted)).or_panic()
    let rejected = b"fn twice<F: take fn(): i32>(take operation: F): i32 { operation() + operation() }\nfn answer(): i32 { 42 }\nfn run(): i32 { twice(answer) }"
    let failure(error) = take capture check_test_source(rejected) else { panic("accepted repeated invocation of a consuming callable") }
    let CheckPhase.Ownership = error.phase else { core.panic.panic_fmt(f"{error.message()} at byte {error.span.begin}") }
    assert(error.message() == "consuming callable may have been moved", "wrong consumed callable diagnostic")
}

@test
fn generic_scoped_capture(): Unit {
    let prefix = """
        copy type Value { code: i32 }
        copy type Error { code: i32 }
        fn choose(flag: bool): Value throws Error {
            if flag { Value(42) } else { throw Error(7) }
        }
        fn plain(flag: bool): bool { flag }
        """
    let cases = [
        ("\nfn checked<T>(flag: bool): Value { let result = capture choose(flag); match take result { success(value) => { let flag = value; flag }, failure(_) => Value(7) } }\nfn call(): Value { checked<bool>(true) }", ""),
        ("\nfn checked<T>(flag: bool): Value { let result = capture choose(flag); match take result { success(value) => value, failure(error) => error } }",
            "expression does not match the generic signature"),
        ("\nfn checked<T>(flag: bool): bool { if flag { let hidden = flag; hidden } else { flag }; hidden }",
            "unresolved value in generic function"),
        ("\nfn checked<T>(flag: bool): bool { let result = capture plain(flag); flag }",
            "try/capture requires a typed throwing expression")
    ]
    for (suffix, message) in cases {
        var source = prefix.as_bytes().to_vec()
        source.extend_from_slice(suffix.as_bytes())
        let result = take capture check_test_source(source.as_slice())
        if message.is_empty() {
            if let failure(error) = take result { core.panic.panic_fmt(f"{error.message()} at byte {error.span.begin}") }
        } else {
            let failure(error) = take result else { panic("accepted an invalid generic block") }
            assert(error.message() == message, "unexpected scoped capture diagnostic")
        }
    }
}

@test
fn generic_direct_application_capture(): Unit {
    let prefix = """
        copy type Value { flag: bool }
        copy type Error { flag: bool }
        fn value<T>(flag: bool): Value { Value(flag) }
        fn select<T, E>(take yes: T, take no: E, flag: bool): T throws E {
            if flag { take yes } else { throw take no }
        }
        """
    let cases = [
        ("\nfn invoke<A, B>(flag: bool): Value throws Error { let result = capture select<Value, Error>(value<u8>(flag), Error(flag), flag); match take result { success(yes) => yes, failure(no) => throw no } }\nfn call(): Value throws Error { try invoke<bool, u8>(true) }", ""),
        ("\nfn invoke<E, T>(take yes: T, take no: E, flag: bool): T throws E { let result = capture select<T, E>(take yes, take no, flag); match take result { success(out) => take out, failure(problem) => throw take problem } }", ""),
        ("\nfn invoke<E, T>(take yes: T, take no: E, flag: bool): T throws T { let result = capture select<T, E>(take yes, take no, flag); match take result { success(out) => take out, failure(problem) => throw take problem } }",
            "expression does not match the generic signature"),
        ("\nfn wrong(flag: bool): Value throws Error { try select<Value, Error>(Error(flag), Error(flag), flag) }",
            "argument does not match the parameter type"),
        ("\nfn invoke<T: unsized>(flag: bool): Value { value<T>(flag) }", "generic type argument must be sized"),
        ("\nfn invoke(): Value { value<u32?>(true) }", ""),
        ("\nfn invoke(): Value { value<[u8]?>(true) }", "Optional payload requires a sized type"),
        ("\nfn invoke<T>(flag: bool): Value { let result = capture value<T>(flag); Value(flag) }",
            "try/capture requires a typed throwing expression")
    ]
    for (suffix, message) in cases {
        var source = prefix.as_bytes().to_vec()
        source.extend_from_slice(suffix.as_bytes())
        let result = take capture check_test_source(source.as_slice())
        if message.is_empty() {
            if let failure(error) = take result { core.panic.panic_fmt(f"{error.message()} at byte {error.span.begin}") }
        } else {
            let failure(error) = take result else { panic("accepted an invalid generic application") }
            assert(error.message() == message, "unexpected generic application diagnostic")
        }
    }
}

fn check_unwind_marker_test(read source: [u8]): Unit throws CheckError {
    let files = [source.to_vec(), b"pub module marker\n".to_vec(),
        b"pub interface UnwindSafe {}\npub interface RefUnwindSafe {}\n".to_vec()]
    var sources = List<SourceModule>()
    for index in 0usize..files.len() {
        let bytes = files[index].as_slice()
        let parsed = nylon_syntax.parse(bytes, index as u32)
        let items = try active_items(bytes, parsed, List<String>())
        var modules = Map<List<u8>, ModuleLink>()
        if index == 1usize {
            let _ = modules.insert(b"marker".to_vec(), ModuleLink(2usize, ModuleVisibility.Public))
        }
        sources.push(SourceModule(present(SourceFile(bytes.to_vec(), take parsed, List<(u32, usize)>())),
            index, take modules, if index == 0usize { 0usize } else { 1usize },
            if index == 2usize { present(1usize) } else { none }, take items, 0u8))
    }
    let mounts = alloc.vec.from_array([Map<List<u8>, usize>(), Map<List<u8>, usize>()])
    var libraries = Map<List<u8>, usize>()
    let _ = libraries.insert(b"core".to_vec(), 1usize)
    let _ = try check_modules(sources, mounts, false, libraries)
}

@test
fn structural_unwind_marker_denials(): Unit {
    let prefix = """
        type Leaf { value: i32 }
        type Outer { leaf: Leaf }
        fn unwind<T: core.marker.UnwindSafe>(): bool { true }
        fn ref_unwind<T: core.marker.RefUnwindSafe>(): bool { true }
        """
    let calls = "\nfn run(): bool { unwind<Outer>() && ref_unwind<Outer>() }"
    var positive = prefix.as_bytes().to_vec()
    positive.extend_from_slice(calls.as_bytes())
    let accepted = take capture check_unwind_marker_test(positive.as_slice())
    if let failure(error) = take accepted { core.panic.panic_fmt(f"{error.message()} at byte {error.span.begin}") }

    for (declaration, message) in [
        ("\nextend Leaf not core.marker.UnwindSafe;\n", "unsatisfied interface bound 'core.marker.UnwindSafe'"),
        ("\nextend Leaf not core.marker.RefUnwindSafe;\n", "unsatisfied interface bound 'core.marker.RefUnwindSafe'")
    ] {
        var denied_source = positive.as_slice().to_vec()
        denied_source.extend_from_slice(declaration.as_bytes())
        let failure(denied) = take capture check_unwind_marker_test(denied_source.as_slice()) else {
            panic("nested unwind opt-out was ignored")
        }
        assert(denied.message == message, "the wrong canonical marker was denied")
    }

    let lookalike = """
        type Wrapper<T> { inner: T }
        interface UnwindSafe {
            take fn wrap(): Wrapper<Self> where Self: Sized { Wrapper(self) }
        }
        extend i32 not UnwindSafe;
        """
    let failure(error) = take capture check_unwind_marker_test(lookalike.as_bytes()) else {
        panic("a local interface was treated as a structural marker")
    }
    let CheckPhase.Feature = error.phase else { panic("expected a feature diagnostic for a negative lookalike") }
    let start = error.span.begin as usize
    assert(read lookalike.as_bytes()[start..start + 6usize] == b"extend",
        "a negative lookalike was used to materialize a consuming witness")
}

@test
fn unsafe_generic_call_policy(): Unit {
    let prefix = """
        copy type Global {}
        unsafe const fn forward<A>(a: ptr<mut A>): ptr<mut A> { a }
        """
    let cases = [
        ("""
        const fn relay<A>(a: ptr<mut A>): ptr<mut A> { unsafe { forward<A>(a) } }
        unsafe const fn inherited<A>(a: ptr<mut A>): ptr<mut A> { forward<A>(a) }
        fn run(a: ptr<mut Global>): ptr<mut Global> { unsafe { inherited<Global>(relay<Global>(a)) } }
        """, true),
        ("\nfn run(a: ptr<mut Global>): ptr<mut Global> { forward<Global>(a) }", false),
        ("\nconst fn uncalled<A>(flag: bool, a: ptr<mut A>): ptr<mut A> { if unsafe { flag } { forward<A>(a) } else { a } }", false)
    ]
    for (suffix, accepted) in cases {
        var source = prefix.as_bytes().to_vec()
        source.extend_from_slice(suffix.as_bytes())
        let result = take capture check_test_source(source.as_slice())
        if accepted {
            let (_, checked) = match take result {
                success(value) => take value,
                failure(error) => { core.panic.panic_fmt(f"{error.message()} at byte {error.span.begin}") }
            }
            var unsafe_count = 0usize
            for function in checked.functions.as_slice() {
                if function.unsafe_call { unsafe_count += 1usize }
            }
            assert(unsafe_count == 2usize, "unsafe specializations must preserve their contracts")
        } else {
            let failure(error) = take result else { panic("accepted an unguarded unsafe generic call") }
            let CheckPhase.Unsafe = error.phase else { core.panic.panic_fmt(f"{error.message()} at byte {error.span.begin}") }
        }
    }
}

@test
fn dependent_pointer_specialization(): Unit {
    let prefix = """
        copy type Layout { size: usize }
        copy type Global {}
        copy type Other {}
        const fn forward<A>(p: ptr<mut u8>, layout: Layout, a: ptr<mut A>): ptr<mut A> { a }
        const fn relay<A>(p: ptr<mut u8>, layout: Layout, a: ptr<mut A>): ptr<mut A> { forward<A>(p, layout, a) }
        """
    let cases = [
        ("\nfn run(p: ptr<mut u8>, l: Layout, a: ptr<mut Global>): ptr<mut Global> { relay<Global>(p, l, a) }", true),
        ("\nfn run(p: ptr<mut u8>, l: Layout, a: ptr<mut Other>): ptr<mut Global> { relay<Global>(p, l, a) }", false),
        ("\nfn run(p: ptr<mut u8>, l: Layout, a: ptr<read Global>): ptr<mut Global> { relay<Global>(p, l, a) }", false)
    ]
    for (suffix, accepted) in cases {
        var source = prefix.as_bytes().to_vec()
        source.extend_from_slice(suffix.as_bytes())
        let result = take capture check_test_source(source.as_slice())
        if accepted {
            if let failure(error) = take result { core.panic.panic_fmt(f"{error.message()} at byte {error.span.begin}") }
        } else {
            let failure(error) = take result else { panic("accepted a pointer with the wrong pointee or access") }
            assert(error.message() == "argument does not match the parameter type", "unexpected pointer mismatch diagnostic")
        }
    }
}

@test
fn generic_call_failure_keeps_the_call_location(): Unit {
    let source = b"unsafe fn forward<T>(value: T): T { value }\nfn run(): i32 { forward<i32>(42) }"
    let failure(error) = take capture check_test_source(source) else { panic("accepted an unsafe generic call") }
    let CheckPhase.Unsafe = error.phase else { core.panic.panic(error.message()) }
    let at = b"unsafe fn forward<T>(value: T): T { value }\nfn run(): i32 { ".len() as u32
    assert(error.span.source == 0u32 && error.span.begin == at && error.span.end > at,
        "unsafe specialization must report its call, not the declaration or a spanless fallback")
}

@test
fn dependent_copy_pointer_product_identity(): Unit {
    let source = b"copy type Handle<T: unsized> { pointer: ptr<mut T> }\ncopy type Other<T: unsized> { pointer: ptr<mut T> }\nfn forward<T: unsized>(p: Handle<T>): Handle<T> { p }\nfn reject(p: Other<[u8]>): Handle<[u8]> { forward<[u8]>(p) }"
    let failure(error) = take capture check_test_source(source) else { panic("accepted a different nominal pointer wrapper") }
    assert(error.message() == "argument does not match the parameter type", "wrong nominal wrapper diagnostic")
}

@test
fn dependent_byte_slice_pointer_access(): Unit {
    let mismatch = b"fn forward<T: unsized>(p: ptr<mut T>): ptr<mut T> { p }\nfn run(p: ptr<read [u8]>): ptr<mut [u8]> { forward<[u8]>(p) }"
    let failure(error) = take capture check_test_source(mismatch) else { panic("accepted a read pointer as mutable") }
    let CheckPhase.Type = error.phase else { core.panic.panic_fmt(f"{error.message()} at byte {error.span.begin}") }
    let safe_read = b"fn run(p: ptr<mut [u8]>): usize { (read *p).len() }"
    let failure(error) = take capture check_test_source(safe_read) else { panic("allowed safe raw-pointer dereference") }
    let CheckPhase.Unsafe = error.phase else { core.panic.panic_fmt(f"{error.message()} at byte {error.span.begin}") }
}

@test
fn raw_mutable_byte_slice_preserves_write_access(): Unit {
    let source = b"fn fill(mut bytes: [u8]): Unit { () }\nfn run(p: ptr<mut u8>): Unit { let bytes = unsafe { core.slice.from_raw_parts_mut(p, 1usize) }; fill(mut bytes) }"
    if let failure(error) = capture check_test_source(source) {
        core.panic.panic_fmt(f"{error.message()} at byte {error.span.begin}")
    }
}

fn check_alias_test_modules(read entry: [u8], read origin: [u8]): List<CheckedModule> throws CheckError {
    let entry_syntax = nylon_syntax.parse(entry, 0u32)
    let origin_syntax = nylon_syntax.parse(origin, 1u32)
    let entry_items = try active_items(entry, entry_syntax, List<String>())
    let origin_items = try active_items(origin, origin_syntax, List<String>())
    var modules = Map<List<u8>, ModuleLink>()
    let _ = modules.insert(b"origin".to_vec(), ModuleLink(1usize, ModuleVisibility.Private))
    var sources = List<SourceModule>()
    sources.push(SourceModule(present(SourceFile(entry.to_vec(), take entry_syntax, List<(u32, usize)>())),
        0usize, take modules, 0usize, none, take entry_items, 0u8))
    sources.push(SourceModule(present(SourceFile(origin.to_vec(), take origin_syntax, List<(u32, usize)>())),
        1usize, Map<List<u8>, ModuleLink>(), 0usize, present(0usize), take origin_items, 0u8))
    var mounts = List<Map<List<u8>, usize>>()
    mounts.push(Map<List<u8>, usize>())
    try check_modules(sources, mounts, false)
}

@test
fn transparent_scalar_tuple_aliases(): Unit {
    let entry = b"module origin\nimport origin.Pair as PublicPair\nalias Element = u8\nalias Same = (i32, Element)\nalias Swapped = (Element, i32)\ncopy type Holder { first: Same; second: Swapped }\nfn pass(x: PublicPair): Same { x }\nfn borrow(read x: PublicPair): Unit {}"
    let origin = b"alias Element = i32\npub alias Pair = (Element, u8)"
    let checked = (capture check_alias_test_modules(entry, origin)).or_panic()
    let entry = read checked[0usize]
    let holder = read entry.products[0usize]
    let ft0 = holder.fields[0usize].field_type.id()
    let present(first) = entry.types.product_of(DataType.Store(ft0)) else { panic("expected scalar tuple field") }
    let ft1 = holder.fields[1usize].field_type.id()
    let present(swapped) = entry.types.product_of(DataType.Store(ft1)) else { panic("expected reordered tuple field") }
    let present(result) = entry.types.product_of(entry.functions[0usize].result) else { panic("expected scalar tuple result") }
    let present(parameter) = entry.types.read_product_place(entry.functions[1usize].parameters[0usize]) else { panic("expected borrowed tuple") }
    assert(first.is(result) && first.is(parameter) && !first.is(swapped), "tuple identity must depend on ordered resolved types")
    let tuple = read checked[first.module_index].products[first.index]
    let reordered = read checked[swapped.module_index].products[swapped.index]
    let present(layout) = tuple.layout else { panic("expected a scalar tuple layout") }
    assert(layout.size == 8u64 && layout.alignment == 4u64 && tuple.copyable &&
        tuple.fields[1usize].offset == 4u64 && reordered.fields[1usize].offset == 4u64,
        "scalar tuple storage must use the component layouts")
}

@test
fn unused_type_alias_errors(): Unit {
    let failure(cycle) = take capture check_test_source(b"alias First = (i32, Second)\nalias Second = First") else {
        panic("accepted an unused alias cycle")
    }
    let CheckPhase.Type = cycle.phase else { panic("alias cycle must be a type error") }
    assert(cycle.span.begin == 0u32 && cycle.message == "cyclic type alias has no concrete target", "wrong alias cycle diagnostic")
    let failure(missing) = take capture check_test_source(b"alias Unused = (bool, Missing)") else {
        panic("accepted an unused unresolved alias")
    }
    let CheckPhase.Name = missing.phase else { panic("unresolved alias target must be a name error") }
    assert(missing.span.begin == 22u32 && missing.message == "unresolved type alias target", "wrong alias target diagnostic")
    let source = b"alias Key = (bool, usize, usize, [u32])"
    let failure(application) = take capture check_test_source(source) else { panic("accepted an unchecked tuple component") }
    let CheckPhase.Feature = application.phase else { panic("unimplemented alias target must be a feature error") }
    assert(read source[application.span.begin as usize..application.span.end as usize] == b"[u32]",
        "must reject the unsupported component rather than the alias declaration")
}

@test
fn scoped_byte_slice_access_and_overlap(): Unit {
    let prefix = b"fn mutate(mut buf: [u8]): Unit { buf[0] = 7u8 }\nfn inspect(read buf: [u8]): u8 { buf[0] }\nfn mixed(mut first: [u8], read second: [u8]): Unit {}\n"
    let cases = [
        ("fn run(): Unit { let buf = [0u8; 1]; mutate(mut buf) }", "mut view requires a mutable place"),
        ("fn run(mut buf: [u8]): Unit { mutate(read buf) }", "mut view requires a mutable place"),
        ("fn run(read buf: [u8]): Unit { buf[0] = 7u8 }", "cannot write through a read slice"),
        ("fn run(mut buf: [u8]): Unit { let another = buf }", "mutable byte slice requires a scoped reborrow"),
        ("fn run(mut buf: [u8]): Unit { mixed(mut buf, read buf) }", "access or storage conflicts with a live exclusive loan"),
        ("fn run(): Unit { var buf = [0u8; 1]; mixed(mut buf, read buf) }", "access or storage conflicts with a live exclusive loan")
    ]
    for (suffix, message) in cases {
        var source = prefix.to_vec()
        source.extend_from_slice(suffix.as_bytes())
        let failure(error) = take capture check_test_source(source.as_slice()) else { panic("accepted an invalid byte-slice access") }
        let CheckPhase.Ownership = error.phase else { core.panic.panic_fmt(f"{error.message()} at byte {error.span.begin}") }
        assert(error.message() == message, "wrong byte-slice ownership diagnostic")
    }
}

@test
fn safe_interface_typed_witness_and_default(): Unit {
    let source = b"copy enum Position { Start(u64), Current(i64) }\ncopy type Fault { code: i32 }\ninterface Seek {\nmut fn seek(pos: Position): u64 throws Fault;\nmut fn position(): u64 throws Fault { try self.seek(Position.Current(0i64)) }\nmut fn rewind(): Unit throws Fault { let _ = try self.seek(Position.Start(0u64)) }\nmut fn relative(offset: i64): Unit throws Fault { let _ = try self.seek(Position.Current(offset)) }\n}\ncopy type File { offset: u64 }\nextend File { mut fn seek(pos: Position): u64 { 0u64 } }\nextend File implements Seek { mut fn seek(pos: Position): u64 throws Fault { self.offset }; mut fn rewind(): Unit throws Fault {} }\nfn run(): i32 { var file = File(42u64); match capture File.(Seek).position(mut file) { success(value) => value as i32, failure(_) => 1 } }"
    let (parsed, checked) = match take capture check_test_source(source) {
        success(value) => take value,
        failure(error) => { core.panic.panic_fmt(f"{error.message()} at byte {error.span.begin}") }
    }
    var forwarding = 0usize
    for facts in checked.bodies.as_slice() {
        for expression in facts.expressions.as_slice() {
            if let present(fact) = expression, let present(Binding.ThrowingCall(target, _, _)) = fact.binding {
                let called = node(parsed, checked.functions[target.index].body)
                assert(read source[called.span.begin as usize..called.span.end as usize] == b"{ self.offset }",
                    "default must dispatch to the witness, not the inherent method")
                forwarding += 1usize
            }
        }
    }
    assert(forwarding == 2usize, "both omitted defaults must have checked witness calls")
}

@test
fn safe_interface_rejects_bad_contracts_and_unused_defaults(): Unit {
    let cases = [
        ("interface Seek { mut fn rewind(): Unit { self.unknown() } }", "method is not declared by this interface"),
        ("copy type Fault { code: i32 }\ncopy type Other { code: i32 }\ninterface Seek { mut fn seek(): u64 throws Fault; mut fn position(): u64 throws Other { try self.seek() } }",
            "propagated error must match the declared throws type"),
        ("copy type Fault { code: i32 }\ncopy type Other { code: i32 }\ninterface Seek { mut fn seek(): u64 throws Fault; }\ncopy type File {}\nextend File implements Seek { mut fn seek(): u64 throws Other { 42u64 } }",
            "method signature does not match the interface"),
        ("copy type Error { code: i32 }\ninterface Seek { mut fn seek(): u64 throws Error; }\ncopy type File {}\nextend File implements Seek {}",
            "implementation is missing an interface method"),
        ("interface Seek { mut fn seek(): u64 throws Missing; }", "native semantic checking does not support this construct yet")
    ]
    for (source, message) in cases {
        let failure(error) = take capture check_test_source(source.as_bytes()) else { panic("accepted an invalid safe interface") }
        assert(error.message() == message, "wrong safe interface diagnostic")
    }
}

@test
fn tuple_alias_does_not_create_a_distinct_implementation_target(): Unit {
    let source = b"alias Key = (i32, bool)\ninterface Marker {}\nextend Key implements Marker {}\nextend (i32, bool) implements Marker {}"
    let failure(error) = take capture check_test_source(source) else { panic("accepted overlapping tuple implementations") }
    let CheckPhase.Type = error.phase else { core.panic.panic(error.message()) }
    assert(error.message() == "overlapping interface implementation", "wrong tuple overlap diagnostic")
}

@test
fn aliases_and_applications_share_identity(): Unit {
    let entry = b"module origin\nalias Element = u8\nalias Same = origin.Box<u32, u32>\nalias Outer = origin.Box<origin.Item>\nfn exact(value: origin.Item): Same { value }\nfn nested(value: Outer): origin.Box<Same, u32> { value }"
    let origin = b"alias Element = u32\npub copy type Box<T, U = Element> { first: T; second: U }\npub alias Item = Box<Element>"
    let checked = (capture check_alias_test_modules(entry, origin)).or_panic()
    let nested = read checked[0usize].functions[1usize]
    let present(result) = checked[0usize].types.product_of(nested.result) else { panic("expected nested concrete product") }
    let present(layout) = checked[result.module_index].products[result.index].layout else { panic("expected nested layout") }
    assert(layout.size == 12u64 && layout.alignment == 4u64, "default must resolve in the template's definition scope")

    let failure(error) = take capture check_test_source(
        b"copy type Box<T> { value: T }\nalias Unsigned = Box<u32>\nalias Signed = Box<i32>\nfn wrong(x: Unsigned): Signed { x }") else {
        panic("equal layout must not collapse distinct generic arguments")
    }
    let CheckPhase.Type = error.phase else { panic("expected a type mismatch for distinct specializations") }
}

@test
fn alias_application_dependency_cycles(): Unit {
    let (_, checked) = (capture check_test_source(
        b"type Link<T> { next: ptr<mut Node>; value: T }\nalias Node = Link<u32>\nfn size(): usize { core.mem.size_of<Node>() }")).or_panic()
    let link = read checked.products[1usize]
    let present(layout) = link.layout else { panic("expected recursive pointer layout") }
    let present(link_pt) = checked.types.field_pointer_of(link.fields[0usize].field_type) else {
        panic("expected a pointer back to the resolved alias")
    }
    let Pointee.Product(target) = link_pt.pointee else {
        panic("expected a pointer back to the resolved alias")
    }
    assert(target.is(ProductId(0usize, 1usize)) && layout.size == 16u64, "pointer recursion must not re-enter alias expansion")
    let failure(cycle) = take capture check_test_source(b"copy type Box<T> { value: T }\nalias Loop = Box<Loop>") else {
        panic("accepted an alias cycle through a generic argument")
    }
    assert(cycle.message == "cyclic type alias has no concrete target", "wrong alias/application cycle diagnostic")
    let failure(layout_cycle) = take capture check_test_source(b"type Link<T> { next: Node; value: T }\nalias Node = Link<u32>") else {
        panic("accepted recursive by-value layout through an alias")
    }
    assert(layout_cycle.message == "recursive by-value product has no finite layout", "wrong by-value recursion diagnostic")
}

@test
fn aliases_of_owned_tuple_layouts(): Unit {
    let source = b"type Buffer<T> { value: T; drop {} }\nalias Buffer32 = Buffer<u32>\nalias Key = (bool, usize, usize, Buffer32)\nalias Same = (bool, usize, usize, Buffer<u32>)\nfn size(): usize { core.mem.size_of<Key>() + core.mem.size_of<Same>() }\nfn read_key(read key: Key): usize { key.1 }"
    let (_, checked) = (capture check_test_source(source)).or_panic()
    assert(checked.products.len() == 3usize, "equivalent application spellings must use one tuple layout")
    let tuple = read checked.products[2usize]
    let present(layout) = tuple.layout else { panic("expected a tuple layout") }
    assert(layout.size == 32u64 && tuple.fields[3usize].offset == 24u64 &&
        !tuple.copyable && !tuple.value_eligible && tuple.read_eligible,
        "a readable tuple with owned fields must retain its non-Copy layout")
    assert(checked.functions[1usize].parameters[0usize].is(checked.types.place(Pointee.Product(ProductId(0usize, 2usize)), PointerAccess.Read)),
        "borrowed tuple argument must retain the concrete tuple identity")
}

@test
fn nominal_raw_pointer_signatures(): Unit {
    let invalid = b"copy type Bucket<T> { value: T }\nfn wrong(p: ptr<mut Bucket<u8>>): ptr<mut Bucket<i8>> { p }"
    let failure(error) = take capture check_test_source(invalid) else { panic("accepted a different nominal pointee") }
    let CheckPhase.Type = error.phase else { panic("expected nominal pointer type mismatch") }
}

@test
fn mutable_product_places(): Unit {
    let source = b"copy type Pair { left: i32; right: i32 }\ncopy type Outer { pair: Pair }\nfn set(mut a: i32, n: i32, mut b: i32): Unit { a = n; b += 1 }\nfn replace(mut p: Outer): Unit { p = Outer(Pair(40, 0)); p.pair = Pair(40, 0); p.pair.left += 1; set(mut p.pair.left, p.pair.right + 40, (p.pair).right); p.pair.right += 1 }\nfn main(): i32 { var p = Outer(Pair(0, 0)); p.pair.left = 1; replace(mut p); p.pair.left + p.pair.right }"
    let (parsed, checked) = (capture check_test_source(source)).or_panic()
    let replace = read checked.bodies[1usize]
    let main = read checked.bodies[2usize]
    assert(main.local_is_addressed(0usize), "product mutation must use addressable storage")
    let present(product) = checked.types.mut_product_place(checked.functions[1usize].parameters[0usize]) else { panic("expected a product place parameter") }
    assert(product.index == 1usize, "mut parameter lost its nominal product")
    var projected = 0usize
    for position in replace.first..(replace.first + replace.expressions.len()) {
        let id = NodeId(position as u32)
        if let present(MutArgument.Projected(field)) = replace.mutable_argument(id) {
            assert(parsed.nodes[field.index as usize].kind.is(NodeKind.Field), "loan must reference the terminal field")
            let present(fact) = replace.expression(field) else { panic("missing projected place") }
            let present(Binding.ProjectPlace(owner, member)) = fact.binding else { panic("not a storage projection") }
            let present(scalar) = fact.scalar else { panic("expected a scalar field") }
            assert(owner.index == 0usize && member == projected && scalar.is(Scalar.I32),
                "wrong nominal field in projected loan")
            projected += 1usize
        }
    }
    assert(projected == 2usize, "expected both sibling field loans")
}

@test
fn mutable_product_loan_conflicts(): Unit {
    let cases = [
        ("fn main(): Unit { var p = Outer(Pair(0, 0)); mix(mut p.pair.left, mut p.pair.left) }",
            CheckPhase.Ownership, "access or storage conflicts with a live exclusive loan"),
        ("fn main(): Unit { var p = Outer(Pair(0, 0)); read_pair(mut p.pair.left, p.pair) }",
            CheckPhase.Ownership, "access or storage conflicts with a live exclusive loan"),
        ("fn main(): Unit { var p = Outer(Pair(0, 0)); overwrite(mut p.pair, { p.pair.right = 2; 0 }) }",
            CheckPhase.Ownership, "access or storage conflicts with a live exclusive loan"),
        ("fn main(): Unit { var p = Outer(Pair(0, 0)); read_outer(mut p.pair.left, p) }",
            CheckPhase.Ownership, "access or storage conflicts with a live exclusive loan"),
        ("fn main(): Unit { let p = Outer(Pair(0, 0)); mix(mut p.pair.left, 0) }",
            CheckPhase.Ownership, "mut view requires a mutable place")
    ]
    for (body, phase, message) in read cases {
        var source = b"copy type Pair { left: i32; right: i32 }\ncopy type Outer { pair: Pair }\nfn mix(mut a: i32, mut b: i32): Unit { () }\nfn read_pair(mut a: i32, b: Pair): Unit { () }\nfn overwrite(mut a: Pair, n: i32): Unit { () }\nfn read_outer(mut a: i32, b: Outer): Unit { () }\n".to_vec()
        for byte in body.as_bytes() { source.push(byte) }
        let failure(error) = capture check_test_source(source.as_slice()) else { panic("invalid product access was accepted") }
        assert((error.phase as u32) == (phase as u32) && error.message() == message, "wrong product access diagnostic")
    }
}

@test
fn inherent_static_call_identity(): Unit {
    let source = b"copy type First { value: i32 }\ncopy type Second { value: i32 }\nfn run(): i32 { First.make(40).value + Second.make(2).value }\nextend First { static fn make(n: i32): First { First(n) } }\nextend Second { static fn make(n: i32): Second { Second(n) } }"
    let (parsed, checked) = (capture check_test_source(source)).or_panic()
    let run = read checked.bodies[0usize]
    var count = 0usize
    for position in run.first..(run.first + run.expressions.len()) {
        if !parsed.nodes[position].kind.is(NodeKind.Call) { continue }
        let present(fact) = run.expression(NodeId(position as u32)) else { panic("static call has no expression fact") }
        let present(Binding.Function(target)) = fact.binding else { panic("static call did not resolve to a function") }
        let present(result) = checked.types.product_of(checked.functions[target.index].result) else { panic("static call lost its nominal result") }
        assert(result.index == count, "same-named static methods resolved to the wrong product")
        count += 1usize
    }
    assert(count == 2usize, "did not resolve both static calls")
}

@test
fn inherent_static_diagnostics(): Unit {
    let cases = [
        ("copy type X { n: i32 }\nextend X { static fn f(): i32 { 0 } }\nextend X { static fn f(n: i32): i32 { n } }",
            CheckPhase.Type, "overlapping inherent method declarations"),
        ("copy type X { n: i32 }\nextend X { static fn f(): i32 { 0 } }\nfn main(): i32 { let X = X(1); X.f() }",
            CheckPhase.Feature, "native semantic checking does not support this construct yet")
    ]
    for (source, phase, message) in read cases {
        let failure(error) = capture check_test_source(source.as_bytes()) else { panic("invalid inherent method accepted") }
        assert((error.phase as u32) == (phase as u32) && error.message() == message, "wrong inherent method diagnostic")
    }
    let _ = (capture check_test_source(b"copy type X { n: i32 }\nextend X { take fn get(): i32 { self.n } }\nfn run(): i32 { X(1).get() }")).or_panic()
}

@test
fn inherent_static_visibility(): Unit {
    let child_source = b"pub copy type Item { value: i32 }\nextend Item { pub static fn public_value(): i32 { 40 }; static fn hidden(): i32 { 2 } }"
    let cases = [
        ("module items\nimport items.Item as Alias\nextend Alias { static fn local_value(): i32 { 2 } }\nfn run(): i32 { Alias.public_value() + items.Item.local_value() }", true),
        ("module items\nimport items.Item as Alias\nfn run(): i32 { Alias.hidden() }", false)
    ]
    for (entry, accepts) in cases {
        let entry_bytes = entry.as_bytes()
        let entry_syntax = nylon_syntax.parse(entry_bytes, 0u32)
        let child_syntax = nylon_syntax.parse(child_source, 1u32)
        let entry_items = (take capture active_items(entry_bytes, entry_syntax, List<String>())).or_panic()
        let child_items = (take capture active_items(child_source, child_syntax, List<String>())).or_panic()
        var modules = Map<List<u8>, ModuleLink>()
        let _ = modules.insert(b"items".to_vec(), ModuleLink(1usize, ModuleVisibility.Private))
        var sources = List<SourceModule>()
        sources.push(SourceModule(present(SourceFile(entry_bytes.to_vec(), take entry_syntax, List<(u32, usize)>())),
            0usize, take modules, 0usize, none, take entry_items, 0u8))
        sources.push(SourceModule(present(SourceFile(child_source.to_vec(), take child_syntax, List<(u32, usize)>())),
            1usize, Map<List<u8>, ModuleLink>(), 0usize, present(0usize), take child_items, 0u8))
        var mounts = List<Map<List<u8>, usize>>()
        mounts.push(Map<List<u8>, usize>())
        let result = take capture check_modules(sources, mounts, false)
        if accepts {
            assert(result.is_success(), "public and colocally declared static methods must resolve through a type alias")
        } else {
            let failure(error) = take result else { panic("private inherent method passed checking") }
            let CheckPhase.Name = error.phase else { panic("wrong phase for private inherent method") }
            assert(error.message() == "inherent static method is private", "wrong private inherent method diagnostic")
        }
    }
}

@test
fn generic_call_facts_are_instance_specific(): Unit {
    let (_, checked) = (capture check_test_source(
        b"fn identity<T>(again: bool, take x: T): T { if again { identity<T>(false, take x) } else { take x } }\nfn run(): i32 { let a = identity<u8>(true, 42u8); let b = identity<bool>(false, true); if b { a as i32 } else { 0 } }")).or_panic()
    assert(checked.functions.len() == 3usize, "recursion must reuse its existing specialization")
    assert(checked.functions[1usize].result.is_scalar(Scalar.U8) &&
        checked.functions[2usize].result.is_scalar(Scalar.Bool), "each specialization has its own scalar result")
    assert(checked.functions[1usize].body.index == checked.functions[2usize].body.index, "instances share their syntax body")
}

@test
fn generic_nominal_obligations(): Unit {
    let prefix = """
        unsafe interface Storage {}
        interface Other {}
        copy type Global {}
        copy type Lookalike {}
        unsafe extend Global implements Storage {}
        extend Lookalike implements Other {}
        fn owns<A: Storage>(): bool { true }
        """
    let cases = [
        ("\nfn relay<A: Storage>(): bool { owns<A>() }\nfn run(): bool { relay<Global>() }", ""),
        ("\nfn run(): bool { owns<Lookalike>() }", "type does not implement this interface"),
        ("\nfn relay<A: Other>(): bool { owns<A>() }", "generic type argument does not satisfy the required interface")
    ]
    for (suffix, message) in cases {
        var source = prefix.as_bytes().to_vec()
        source.extend_from_slice(suffix.as_bytes())
        let result = take capture check_test_source(source.as_slice())
        if message.is_empty() {
            if let failure(error) = take result { core.panic.panic_fmt(f"{error.message()} at byte {error.span.begin}") }
        } else {
            let failure(error) = take result else { panic("generic obligation was ignored") }
            let CheckPhase.Type = error.phase else { panic("expected a type diagnostic for generic obligation") }
            assert(error.message() == message, "unexpected nominal generic obligation diagnostic")
        }
    }
}

@test
fn nominal_superinterfaces(): Unit {
    let prefix = """
        interface Root { fn value(): i32; }
        interface Left: Root {}
        interface Right: Root {}
        interface Diamond: Left + Right {}
        copy type Number { value: i32 }
        extend Number implements Diamond {}
        extend Number implements Left {}
        extend Number implements Right {}
        """
    let cases = [
        ("""
        extend Number implements Root { fn value(): i32 { self.value } }
        fn inherited(read number: Diamond): i32 { number.value() }
        fn parent<T: Root>(): bool { true }
        fn forward<T: Diamond>(): bool { parent<T>() }
        fn check_forwarding(): bool { forward<Number>() }
        fn run(): i32 { let n = Number(42); inherited(read n) }
        """, ""),
        ("", "type does not implement this interface"),
        ("\ninterface Cycle: Loop {}\ninterface Loop: Cycle {}", "cyclic superinterface bounds")
    ]
    for (suffix, message) in cases {
        var source = prefix.as_bytes().to_vec()
        source.extend_from_slice(suffix.as_bytes())
        let result = take capture check_test_source(source.as_slice())
        if message.is_empty() {
            if let failure(error) = take result { core.panic.panic_fmt(f"{error.message()} at byte {error.span.begin}") }
        } else {
            let failure(error) = take result else { panic("accepted an invalid superinterface hierarchy") }
            let CheckPhase.Type = error.phase else { panic("expected a superinterface type diagnostic") }
            assert(error.message() == message, "unexpected superinterface diagnostic")
        }
    }
}

@test
fn generic_associated_type_obligations(): Unit {
    let prefix = """
        interface Source { type Item; type Marker }
        copy type Good {}
        copy type Split {}
        @fallback
        extend Good implements Source { type Item = i32; type Marker = bool }
        extend Good implements Source { type Item = bool; type Marker = bool }
        @fallback
        extend Split implements Source { type Item = i32; type Marker = i32 }
        extend Split implements Source { type Item = bool; type Marker = bool }
        fn collect<I: Source<Item = i32, Marker = bool>>(): bool { true }
        """
    let cases = [
        ("\nfn relay<I: Source<type Item = i32, Marker = bool>>(): bool { collect<I>() }\nfn separate<I: Source<Item = i32> + Source<Marker = bool>>(): bool { true }\nfn run(): bool { relay<Good>() && separate<Split>() }", ""),
        ("\nfn run(): bool { collect<Split>() }", "interface witness does not satisfy the required associated type equality"),
        ("\nfn relay<I: Source<Item = bool, Marker = bool>>(): bool { collect<I>() }", "generic type argument does not satisfy the required associated type equality"),
        ("\nfn relay<I: Source>(): bool { collect<I>() }", "generic type argument does not satisfy the required associated type equality")
    ]
    for (suffix, message) in cases {
        var source = prefix.as_bytes().to_vec()
        source.extend_from_slice(suffix.as_bytes())
        let result = take capture check_test_source(source.as_slice())
        if message.is_empty() {
            if let failure(error) = take result { core.panic.panic_fmt(f"{error.message()} at byte {error.span.begin}") }
        } else {
            let failure(error) = take result else { panic("associated type equality was ignored") }
            let CheckPhase.Type = error.phase else { panic("expected a type diagnostic for associated type equality") }
            assert(error.message() == message, "unexpected associated type equality diagnostic")
        }
    }
}

@test
fn generic_implementation_associated_bounds(): Unit {
    let prefix = """
        interface Source { type Item; }
        interface Mark {}
        copy type Good {}
        copy type Wrong {}
        type Box<T> { value: T }
        type Linked<T, U> { value: T; item: U }
        extend Good implements Source { type Item = i32 }
        extend Wrong implements Source { type Item = bool }
        extend<T: Source<Item = i32>> Box<T> implements Mark {}
        extend<T: Source<Item = U>, U> Linked<T, U> implements Mark {}
        fn marked<T: Mark>(read value: T): bool { true }
        """
    for (tail, valid) in [
        ("\nfn run(): bool { marked(Box(Good())) && marked(Linked(Good(), 42)) }", true),
        ("\nfn run(): bool { marked(Box(Wrong())) }", false),
        ("\nfn run(): bool { marked(Linked(Good(), true)) }", false)
    ] {
        var source = prefix.as_bytes().to_vec()
        source.extend_from_slice(tail.as_bytes())
        let result = take capture check_test_source(source.as_slice())
        if valid {
            if let failure(error) = take result { core.panic.panic_fmt(f"{error.message()} at byte {error.span.begin}") }
        } else {
            let failure(error) = take result else { panic("accepted an implementation with an unsatisfied associated bound") }
            let CheckPhase.Type = error.phase else { panic("expected a type diagnostic for an implementation bound") }
            assert(error.message().contains("no implementation of") ||
                error.message() == "unsatisfied interface obligation: type does not implement this interface" ||
                error.message() == "type does not implement this interface", "wrong implementation bound diagnostic")
        }
    }
    let direct = b"interface Source { type Item; }\ninterface Mark { fn accepts(): bool; }\ncopy type Wrong {}\ntype Box<T> { value: T }\nextend Wrong implements Source { type Item = bool }\nextend<T: Source<Item = i32>> Box<T> implements Mark { fn accepts(): bool { true } }\nfn run(): bool { Box(Wrong()).accepts() }"
    let failure(error) = take capture check_test_source(direct) else { panic("accepted a method on an unsatisfied implementation") }
    let CheckPhase.Name = error.phase else { panic("expected a name diagnostic for an unavailable method") }
    assert(error.message() == "unresolved or inaccessible function", "wrong unavailable method diagnostic")
    let linked = """
        interface Source { type Item; }
        interface Mark { fn accepts(): bool; }
        copy type Good {}
        type Linked<T, U> { value: T; item: U }
        extend Good implements Source { type Item = i32 }
        extend<T: Source<Item = U>, U> Linked<T, U> implements Mark { fn accepts(): bool { true } }
        """
    for (tail, valid) in [
        ("\nfn run(): bool { Linked(Good(), 42).accepts() }", true),
        ("\nfn run(): bool { Linked(Good(), true).accepts() }", false)
    ] {
        var source = linked.as_bytes().to_vec()
        source.extend_from_slice(tail.as_bytes())
        let result = take capture check_test_source(source.as_slice())
        if valid {
            if let failure(error) = take result { core.panic.panic_fmt(f"{error.message()} at byte {error.span.begin}") }
        } else {
            let failure(error) = take result else { panic("accepted a method on an unsatisfied generic associated bound") }
            let CheckPhase.Name = error.phase else { panic("expected a name diagnostic for an unavailable generic method") }
            assert(error.message() == "unresolved or inaccessible function", "wrong unavailable generic method diagnostic")
        }
    }
}

@test
fn bounded_associated_type_witnesses(): Unit {
    let prefix = """
        interface Iterator { type Item }
        interface Source { type IntoIter: Iterator<Item = Self.Item>; type Item }
        copy type Value {}
        copy type Other {}
        copy type Cursor {}
        copy type Collection {}
        extend Collection implements Source { type Item = Value; type IntoIter = Cursor }
        """
    let cases = [
        ("\nextend Cursor implements Iterator { type Item = Value }", ""),
        ("\nextend Cursor implements Iterator { type Item = Other }",
            "interface witness does not satisfy the required associated type equality"),
        ("", "type does not implement this interface")
    ]
    for (suffix, message) in cases {
        var source = prefix.as_bytes().to_vec()
        source.extend_from_slice(suffix.as_bytes())
        let result = take capture check_test_source(source.as_slice())
        if message.is_empty() {
            if let failure(error) = take result { core.panic.panic_fmt(f"{error.message()} at byte {error.span.begin}") }
        } else {
            let failure(error) = take result else { panic("associated type bound was ignored") }
            let CheckPhase.Type = error.phase else { panic("expected a type diagnostic for an associated type bound") }
            assert(error.message() == message, "unexpected associated type bound diagnostic")
        }
    }
}

@test
fn taking_associated_product_result(): Unit {
    let prefix = """
        pub interface Iterator: Sized { type Item; }
        pub interface OwnedIterable: Sized {
            type Item;
            type IntoIter: Iterator<Item = Self.Item>;
            fn into_iter(receiver take self: Self): Self.IntoIter;
        }
        type Collection { value: i32 }
        type Cursor { value: i32 }
        type Other { value: i32 }
        extend Cursor implements Iterator { type Item = i32 }
        """
    let cases = [
        ("\nextend Collection implements OwnedIterable { type Item = i32; type IntoIter = Cursor; fn into_iter(receiver take self: Self): Cursor { Cursor(self.value) } }\nfn run(): i32 { let value = Collection(42); let cursor = value.into_iter(); cursor.value }", ""),
        ("\nextend Collection implements OwnedIterable { type Item = i32; type IntoIter = Cursor; fn into_iter(receiver take self: Self): Other { Other(self.value) } }",
            "method signature does not match the interface")
    ]
    for (suffix, message) in cases {
        var source = prefix.as_bytes().to_vec()
        source.extend_from_slice(suffix.as_bytes())
        let result = take capture check_test_source(source.as_slice())
        if message.is_empty() {
            if let failure(error) = take result { core.panic.panic_fmt(f"{error.message()} at byte {error.span.begin}") }
        } else {
            let failure(error) = take result else { panic("accepted a different nominal result") }
            let CheckPhase.Type = error.phase else { panic("expected a type diagnostic for a witness result") }
            assert(error.message() == message, "unexpected taking witness diagnostic")
        }
    }
}

@test
fn generic_region_associated_type_obligations(): Unit {
    let prefix = """
        pub interface OwnedIterable: Sized { type Item; }
        fn consume<region r, I: OwnedIterable<Item = read char from r>>(take items: I): bool { true }
        """
    let cases = [
        ("\nfn relay<region other, region outer, I: OwnedIterable<Item = read char from outer>>(take items: I): bool { consume<region outer, I>(take items) }", ""),
        ("\nfn relay<region other, region outer, I: OwnedIterable<Item = read char from outer>>(take items: I): bool { consume<region other, I>(take items) }",
            "generic type argument does not satisfy the required associated type equality"),
        ("\nfn relay<region outer, I: OwnedIterable<Item = read char from missing>>(take items: I): bool { true }",
            "unknown generic region")
    ]
    for (suffix, message) in cases {
        var source = prefix.as_bytes().to_vec()
        source.extend_from_slice(suffix.as_bytes())
        let result = take capture check_test_source(source.as_slice())
        if message.is_empty() {
            if let failure(error) = take result { core.panic.panic_fmt(f"{error.message()} at byte {error.span.begin}") }
        } else {
            let failure(error) = take result else { panic("accepted an invalid region equality") }
            assert(error.message() == message, "unexpected region equality diagnostic")
        }
    }
}

@test
fn mixed_product_region_storage_declarations(): Unit {
    let prefix = b"interface Writer {}\n"
    let cases = [
        ("type Slot<region r, T> { value: T }", ""),
        ("type Slot<region r, W: Writer + unsized> { inner: mut W from r }", ""),
        ("type Slot<region r, W: Writer + unsized> { inner: mut W from missing }", "unknown region or view source"),
        ("copy type Slot<region r, W: Writer + unsized> { inner: mut W from r }",
            "a Copy product cannot store an exclusive view")
    ]
    for (declaration, message) in cases {
        var source = prefix.to_vec()
        source.extend_from_slice(declaration.as_bytes())
        let result = take capture check_test_source(source.as_slice())
        if message.is_empty() {
            if let failure(error) = take result { core.panic.panic_fmt(f"{error.message()} at byte {error.span.begin}") }
        } else {
            let failure(error) = take result else { panic("accepted an invalid region-bearing product") }
            assert(error.message() == message, "unexpected region-bearing product diagnostic")
        }
    }
}

@test
fn check_multiple_regional_slice_fields(): Unit {
    let source = b"copy type Views<region r> { first: read [u8] from r; second: read [u8] from r }\nfn split<region r>(read bytes: [u8] from r): Views<region r> { Views(bytes, bytes) }\nfn size(read views: Views): usize { views.first.len() + views.second.len() }"
    let (_, checked) = (capture check_test_source(source)).or_panic()
    let present((result, res_backing)) =
        checked.types.region_product_of(checked.functions[0usize].result) else { panic("construction lost its declared backing") }
    let nylon_types.SliceBacking.Parameter(0usize) = res_backing else { panic("construction lost its declared backing") }
    let present(parameter) =
        checked.types.read_product_place(checked.functions[1usize].parameters[0usize]) else { panic("readonly parameter lost place access") }
    assert(result.is(parameter) && checked.products[result.index].fields.len() == 2usize,
        "both slice fields must share the same regional product")
}

@test
fn generic_region_text_identity(): Unit {
    let prefix = """
        import core.text.Text as CanonicalText
        type Text { bytes: [u8] }
        pub interface OwnedIterable: Sized { type Item; }
        fn consume<region r, I: OwnedIterable<Item = read CanonicalText from r>>(take items: I): bool { true }
        """
    let cases = [
        ("\nfn relay<region other, region outer, I: OwnedIterable<Item = read core.text.Text from outer>>(take items: I): bool { consume<region outer, I>(take items) }", true),
        ("\nfn relay<region other, region outer, I: OwnedIterable<Item = read Text from outer>>(take items: I): bool { consume<region outer, I>(take items) }", false),
        ("\nfn relay<region other, region outer, I: OwnedIterable<Item = read core.text.Text from outer>>(take items: I): bool { consume<region other, I>(take items) }", false)
    ]
    for (suffix, accepted) in cases {
        var source = prefix.as_bytes().to_vec()
        source.extend_from_slice(suffix.as_bytes())
        let result = take capture check_text_bound_modules(source.as_slice())
        if accepted {
            if let failure(error) = take result { core.panic.panic_fmt(f"{error.message()} at byte {error.span.begin}") }
        } else {
            let failure(error) = take result else { panic("accepted a different associated Text identity") }
            let CheckPhase.Type = error.phase else { core.panic.panic_fmt(f"{error.message()} at byte {error.span.begin}") }
            assert(error.message() == "generic type argument does not satisfy the required associated type equality",
                "unexpected associated Text identity diagnostic")
        }
    }
}

fn check_text_bound_modules(read entry: [u8]): Unit throws CheckError {
    try check_text_modules(entry, b"pub type Text { bytes: [u8] }")
}

fn check_text_modules(read entry: [u8], read text_source: [u8]): Unit throws CheckError {
    var libraries = Map<List<u8>, usize>()
    let _ = libraries.insert(b"core".to_vec(), 1usize)
    var mounts = List<Map<List<u8>, usize>>()
    mounts.push(Map<List<u8>, usize>())
    var sources = List<SourceModule>()
    let core_source: read [u8] = b"pub module text\npub module iter"
    let iter_source: read [u8] = b"pub interface Iterator { type Item; mut fn next(): Self.Item?; }"
    for index in 0usize..4usize {
        let bytes = if index == 0usize { read entry } else if index == 1usize { core_source }
            else if index == 2usize { read text_source } else { iter_source }
        let parent = if index >= 2usize { present(1usize) } else { none }
        let parsed = nylon_syntax.parse(bytes, index as u32)
        let items = try active_items(bytes, parsed, List<String>())
        var modules = Map<List<u8>, ModuleLink>()
        if index == 1usize {
            let _ = modules.insert(b"text".to_vec(), ModuleLink(2usize, ModuleVisibility.Public))
            let _ = modules.insert(b"iter".to_vec(), ModuleLink(3usize, ModuleVisibility.Public))
        }
        sources.push(SourceModule(present(SourceFile(bytes.to_vec(), take parsed, List<(u32, usize)>())),
            index, take modules, 0usize, parent, take items, 0u8))
    }
    let _ = try check_modules(sources, mounts, false, libraries)
}

@test
fn native_text_patterns_accept_borrowed_text_and_char(): Unit {
    let text = b"pub type Text { bytes: [u8] }\npub interface Pattern {}\ninterface DoubleEndedPattern: Pattern {}\nextend Text { pub fn starts_with<P: Pattern>(take pattern: P): bool { true } pub fn strip_prefix<P: Pattern>(take pattern: P): (read Text from self)? { none } pub fn find<P: Pattern>(take pattern: P): usize? { none } pub fn trim_matches<P: DoubleEndedPattern>(take pattern: P): read Text from self { self } }"
    let source = b"import core.text.Text\nfn patterns(read text: Text, read prefix: Text): bool { let found = text.strip_prefix(read prefix); let bare = text.strip_prefix(prefix); let at = text.find(\"x\"); let trimmed = text.trim_matches(' '); text.starts_with(\"dep:\") && found.is_present() && bare.is_present() && at.is_present() && trimmed.is_empty() }"
    if let failure(error) = take capture check_text_modules(source, text) {
        core.panic.panic_fmt(f"{error.message()} at source {error.span.source}, byte {error.span.begin}")
    }
}

@test
fn tuple_interface_methods_do_not_shadow_inherent_methods(): Unit {
    let source = """
        interface Other<Rhs: unsized = Self> { fn eq(read other: Rhs): bool; }
        extend<A: unsized, A2: unsized> (A,) implements Other<(A2,)> {
            fn eq(read other: (A2,)): bool { false }
        }
        extend<A: unsized> (A,) {
            fn eq(read other: (A,)): bool { true }
        }
        fn run(): bool { (1i32,).eq((1i32,)) }
        """
    let _ = (capture check_test_source(source.as_bytes())).or_panic()
}

@test
fn generic_static_unsized_exact_specialization(): Unit {
    let (_, checked) = match take capture check_test_source(
        b"copy type First {}\ncopy type Second {}\ncopy type Result { tag: bool }\nconst fn token<T: Static + unsized>(): Result { Result(true) }\nconst fn relay<T: Static + unsized>(): Result { token<T>() }\nfn run(): bool { token<First>().tag && token<Second>().tag && relay<[u8]>().tag && token<First>().tag }"
    ) {
        success(result) => take result,
        failure(error) => { core.panic.panic_fmt(f"{error.message()} at byte {error.span.begin}") }
    }
    assert(checked.functions.len() == 5usize, "distinct nominal and slice arguments must not share an instance")
    let present(result) = checked.types.product_of(checked.functions[1usize].result) else { panic("expected a nominal generic result") }
    assert(result.index == 2usize, "generic result must keep its declared type")
}

@test
fn generic_static_unsized_obligations(): Unit {
    let cases = [
        ("fn sized<T>(): bool { true }\nfn run(): bool { sized<[u8]>() }", "generic type argument must be sized"),
        ("fn native<T: Static>(): bool { true }\nfn relay<T>(): bool { native<T>() }", "generic type argument does not satisfy Static"),
        ("fn runtime<T>(): bool { true }\nconst fn evaluate<T: Static + unsized>(): bool { runtime<T>() }", "const function requires a const callee")
    ]
    for (source, message) in cases {
        let failure(error) = take capture check_test_source(source.as_bytes()) else { panic("invalid generic bound accepted") }
        if error.message() != message { core.panic.panic_fmt(f"{error.message()} at byte {error.span.begin}; expected {message}") }
    }
    let _ = (capture check_test_source(b"interface Static {}\nfn native<T: Static + unsized>(): bool { true }")).or_panic()
}

@test
fn check_generic_mutable_scalar_local(): Unit {
    let good = b"interface Input { fn width(): usize }\ncopy type File { width: usize }\nextend File implements Input { fn width(): usize { self.width } }\ninterface Sink { mut fn push(read bytes: [u8]): Unit throws i32; mut fn set_input(read source: Input): Unit throws i32 }\nfn next_index(read bytes: [u8]): usize? { if bytes.is_empty() { none } else { present(0usize) } }\nfn count(mut sink: Sink, read file: File, read bytes: [u8], read widths: [usize]): usize throws i32 { try sink.set_input(file); var n = 0usize; while let present(index) = next_index(read bytes[n..]) { try sink.push(read bytes[n..]); n += index + 1usize }; for byte in bytes[..n] { if (byte & 128u8) != 0u8 { n += widths[0usize]; try sink.push([b'a']) } }; n }"
    let _ = (capture check_test_source(good)).or_panic()
    let forwarding = b"interface Sink { mut fn push(read bytes: [u8]): Unit throws i32 }\nfn send(mut sink: Sink, read data: [u8]): Unit throws i32 { try sink.push(data) }\nfn offset(read data: [u8]): u32? { if data.is_empty() { none } else { present(0u32) } }\nfn relay(mut sink: Sink, read data: [u8]): Unit throws i32 { if let present(n) = offset(data), n as usize <= data.len() { try send(mut sink, data); return }; try send(mut sink, data) }"
    let _ = (capture check_test_source(forwarding)).or_panic()
    let range = b"fn count<T>(take item: T): usize { var n = 0usize; for index in 0usize..4usize { if index < 2usize { continue }; n += index }; n }"
    let _ = (capture check_test_source(range)).or_panic()
    let bad = b"fn count<T>(take value: T): usize { let n = 0usize; n += 1usize; n }"
    let failure(error) = take capture check_test_source(bad) else { panic("accepted assignment to an immutable generic local") }
    let CheckPhase.Ownership = error.phase else { panic("expected an ownership diagnostic") }
}

@test
fn check_generic_continue_preserves_moves(): Unit {
    let source = b"fn repeat<T>(take value: T): Unit { loop { let consumed = take value; continue } }"
    let failure(error) = take capture check_test_source(source) else { panic("accepted a repeated move through continue") }
    let CheckPhase.Ownership = error.phase else { panic("expected a move diagnostic") }
}

@test
fn check_generic_mutable_array_split(): Unit {
    let good = b"interface Reader { mut fn fill(mut bytes: [u8]): usize throws i32 }\nfn load(mut input: Reader, limit: usize): usize throws i32 { var buffer = [0u8; 8]; try input.fill(buffer.split_at_mut(limit).0) }"
    match take capture check_test_source(good) {
        success(_) => {},
        failure(error) => core.panic.panic_fmt(f"{error.message()} at byte {error.span.begin}")
    }
    let bad = b"interface Reader { mut fn fill(mut bytes: [u8]): usize throws i32 }\nfn load(mut input: Reader, limit: usize): usize throws i32 { let buffer = [0u8; 8]; try input.fill(buffer.split_at_mut(limit).0) }"
    let failure(error) = take capture check_test_source(bad) else { panic("accepted a mutable slice of an immutable array") }
    let CheckPhase.Ownership = error.phase else { panic("expected an ownership diagnostic") }
}

@test
fn check_generic_read_outcome_keeps_its_owner(): Unit {
    let good = b"interface Probe { fn sample(): usize }\ncopy type Entry { value: usize }\ncopy type Container { item: Entry }\nextend Container { fn view(): read Entry from self { read self.item } }\nfn create(): Container throws i32 { Container(Entry(7usize)) }\nfn scan(read probe: Probe): usize { let stored = capture create(); let selected = match read stored { success(value) => value.view(), failure(_) => { return 0usize } }; selected.value }"
    match take capture check_test_source(good) {
        success(_) => {},
        failure(error) => core.panic.panic_fmt(f"{error.message()} at byte {error.span.begin}")
    }
    let bad = b"interface Probe { fn sample(): usize }\ncopy type Entry { value: usize }\nfn create(): Entry throws i32 { Entry(7usize) }\nfn scan(read probe: Probe): usize { let stored = capture create(); let selected = match read stored { success(value) => value, failure(_) => { return 0usize } }; let moved = take stored; selected.value }"
    let failure(error) = take capture check_test_source(bad) else { panic("accepted a view of a moved outcome") }
    if let CheckPhase.Region = error.phase {} else { core.panic.panic_fmt(f"{error.message()} at byte {error.span.begin}") }
}

@test
fn generic_text_view_keeps_its_receiver(): Unit {
    let source = b"import core.text.Text\ninterface Probe { fn sample(): usize }\ncopy type Label { text: read Text from static }\nextend Label { fn view(): read Text from self { self.text } }\nfn scan(read probe: Probe, read owner: Label): usize { owner.view().as_bytes().len() }"
    if let failure(error) = take capture check_text_bound_modules(source) {
        core.panic.panic_fmt(f"{error.message()} at byte {error.span.begin}")
    }
}

@test
fn generic_scalar_match_infers_optional_payload(): Unit {
    let source = b"interface Probe { fn sample(): usize }\nfn scan(read probe: Probe, byte: u8): u8 { let selected = match byte { b'a' => present(b'b'), _ => none }; if let present(value) = selected { return value }; 0u8 }"
    if let failure(error) = take capture check_test_source(source) {
        core.panic.panic_fmt(f"{error.message()} at byte {error.span.begin}")
    }
}

@test
fn generic_capture_block_infers_its_error(): Unit {
    let source = b"interface Probe { fn sample(): usize }\nfn step(): usize throws u8 { 3usize }\nfn scan(read probe: Probe): usize { let result = capture { let value = try step(); value + 1usize }; match take result { success(value) => value, failure(code) => code as usize } }"
    if let failure(error) = take capture check_test_source(source) {
        core.panic.panic_fmt(f"{error.message()} at byte {error.span.begin}")
    }
}

@test
fn unused_generic_body_requires_owned_abstract_values(): Unit {
    let failure(error) = take capture check_test_source(b"fn bad<T>(x: T): T { x }\nfn run(): i32 { 42 }") else {
        panic("accepted an invalid unused generic")
    }
    let CheckPhase.Type = error.phase else { panic("expected a type diagnostic") }
}

@test
fn scalar_associated_type_selection(): Unit {
    let source = b"const OFFSET: i32 = 0\nfn keep(value: i32.(Pick<bool>).Output): i32.(Pick<bool>).Output { value }\ntype Flag { value: i32.(Pick<i32>).Output }\ninterface Pick<T> { static fn make(): Self.Output; type Output }\n@fallback\nextend i32 implements Pick<bool> { static fn make(): Self.Output { true }; type Output = bool }\nextend i32 implements Pick<bool> { type Output = i32; static fn make(): Self.Output { 7 } }\n@fallback\nextend i32 implements Pick<i32> { type Output = bool; static fn make(): bool { true } }\nfn run(): i32 { let n: i32.(Pick<bool>).Output = i32.(Pick<bool>).make(); if i32.(Pick<i32>).make() { keep(n + OFFSET) } else { 0 } }"
    let (parsed, checked) = (capture check_test_source(source)).or_panic()
    let ft0 = checked.products[0usize].fields[0usize].field_type.id()
    if !DataType.Store(ft0).is_scalar(Scalar.Bool) {
        panic("field did not use the fallback's associated type")
    }
    let expected = ["{ 7 }", "{ true }", "{ value }"]
    var index = 0usize
    let run = read checked.bodies[1usize]
    for position in run.first..(run.first + run.expressions.len()) {
        if !parsed.nodes[position].kind.is(NodeKind.Call) { continue }
        let present(fact) = run.expression(NodeId(position as u32)) else { panic("call has no expression fact") }
        let present(Binding.Function(target)) = fact.binding else { panic("call has no selected function") }
        let span = node(parsed, checked.functions[target.index].body).span
        assert(read source[span.begin as usize..span.end as usize] == expected[index].as_bytes(),
            "associated projection did not match the selected method")
        index += 1usize
    }
    assert(index == expected.len(), "associated type fixture did not check all calls")
}

@test
fn typed_unsafe_interface_contract(): Unit {
    let prefix = b"copy type Layout { size: usize }\ncopy type Fault { size: usize }\ncopy type Other { size: usize }\ncopy type Global {}\npub unsafe interface Allocator {\nfn compatible(read other: Self): bool { false }\nmut unsafe fn grow(p: ptr<mut u8>, layout: Layout): ptr<mut u8> throws Fault;\n}\n"
    let witness = b"unsafe extend Global implements Allocator {\nfn compatible(read other: Global): bool { true }\n@inline(never)\nmut unsafe fn grow(p: ptr<mut u8>, layout: Layout): ptr<mut u8> throws Fault { p }\n}"
    var valid = prefix.to_vec()
    valid.extend_from_slice(witness)
    let (_, checked) = (capture check_test_source(valid.as_slice())).or_panic()
    let grow = read checked.functions[1usize]
    let present(_) = checked.types.mut_product_place(grow.parameters[0usize]) else { panic("lost the mutable receiver") }
    let present(_) = checked.types.pointer_of(grow.result) else { panic("lost the raw pointer result") }
    assert(grow.error.is_present() && grow.unsafe_call, "lost the typed error or unsafe function contract")
    let cases = [
        "fn compatible(mut other: Global): bool { true }\nmut unsafe fn grow(p: ptr<mut u8>, layout: Layout): ptr<mut u8> throws Fault { p }",
        "fn compatible(read other: Global): bool { true }\nunsafe fn grow(p: ptr<mut u8>, layout: Layout): ptr<mut u8> throws Fault { p }",
        "fn compatible(read other: Global): bool { true }\nmut unsafe fn grow(p: ptr<mut u8>, layout: Layout): ptr<mut u8> throws Other { p }",
        "fn compatible(read other: Global): bool { true }\nmut unsafe fn grow(p: ptr<read u8>, layout: Layout): ptr<read u8> throws Fault { p }"
    ]
    for methods in cases {
        var source = prefix.to_vec()
        source.extend_from_slice(b"unsafe extend Global implements Allocator {\n")
        source.extend_from_slice(methods.as_bytes())
        source.extend_from_slice(b"\n}")
        let failure(error) = take capture check_test_source(source.as_slice()) else { panic("invalid unsafe witness was accepted") }
        let CheckPhase.Type = error.phase else { panic("expected a type diagnostic for an invalid witness") }
        assert(error.message() == "method signature does not match the interface", "wrong witness diagnostic")
    }
}

@test
fn unsafe_interface_implementation_contract(): Unit {
    let _ = (capture check_test_source(
        b"pub unsafe interface Storage { static fn tag(): u8 }\ncopy type Global {}\nunsafe extend Global implements Storage { static fn tag(): u8 { 0u8 } }\ntype Buffer<A: Storage = Global> { allocator: A }\nfn run(): usize { core.mem.size_of<Buffer<Global>>() }"
    )).or_panic()
    let cases = [
        ("unsafe interface Storage {}\nextend u8 implements Storage {}",
            CheckPhase.Unsafe, "unsafe interface implementation requires an unsafe extend"),
        ("interface Storage {}\nunsafe extend u8 implements Storage {}",
            CheckPhase.Type, "unsafe extend requires an unsafe interface or native property")
    ]
    for (source, phase, message) in cases {
        let failure(error) = take capture check_test_source(source.as_bytes()) else {
            panic("incorrectly marked interface implementation was accepted")
        }
        assert((error.phase as u32) == (phase as u32) && error.message() == message,
            "wrong unsafe implementation diagnostic")
    }
}

@test
fn scalar_associated_type_diagnostics(): Unit {
    let cases = [
        ("interface A { type Output }\nextend i32 implements A {}",
            CheckPhase.Type, "implementation is missing associated types"),
        ("interface A { type Output }\nextend i32 implements A { type Output = i32; type Output = i32 }",
            CheckPhase.Name, "duplicate associated type definition")
    ]
    for (source, phase, message) in read cases {
        let failure(error) = capture check_test_source(source.as_bytes()) else { panic("invalid associated type accepted") }
        assert((error.phase as u32) == (phase as u32) && error.message() == message, "wrong associated type diagnostic")
    }
    let _ = (capture check_test_source(b"interface A { type Output = i32 }")).or_panic()
}

@test
fn cfg_excludes_unsupported_attributes(): Unit {
    let (_, checked) = (capture check_test_source(
        b"@layout(i8) @cfg(target_os = \"windows\")\npub copy enum Hidden { Off; On }\nfn main(): i32 { 42 }"
    )).or_panic()
    assert(checked.functions.len() == 1usize, "inactive enum affected the active function")
}

@test
fn required_scalar_constant_diagnostics(): Unit {
    let cases = [
        ("const UNUSED: u16 = 65535 + 1", CheckPhase.Constant, "65535 + 1", "required integer constant overflows"),
        ("const UNUSED: u16 = 1 + (65535 + 1)", CheckPhase.Constant, "65535 + 1", "required integer constant overflows"),
        ("const UNUSED: u16 = 65536", CheckPhase.Type, "65536", "integer literal is outside the u16 range"),
        ("const BIG: u64 = 18446744073709551615u64 * 18446744073709551615u64", CheckPhase.Constant, "18446744073709551615u64 * 18446744073709551615u64", "required integer constant overflows"),
        ("const LOW: i64 = -9223372036854775808; const BAD: i64 = LOW % -1", CheckPhase.Constant, "LOW % -1", "required integer constant overflows"),
        ("const SHIFT: u8 = 1 << -1", CheckPhase.Constant, "1 << -1", "invalid shift in constant expression"),
        ("const BAD: i32 = 1 / 0", CheckPhase.Constant, "1 / 0", "division by zero in constant expression"),
        ("const FIRST: i32 = NEXT; const NEXT: i32 = FIRST", CheckPhase.Constant, "FIRST", "cycle"),
        ("const BAD: u32 = 1u8", CheckPhase.Type, "1u8", "scalar type does not match"),
        ("const BAD: bool = false < true", CheckPhase.Constant, "false < true", "ordering operator"),
        ("const BAD: i32 = f(); fn f(): i32 { 1 }", CheckPhase.Constant, "f()", "non-const")
    ]
    for (source, phase, spelling, reason) in cases {
        let bytes = source.as_bytes()
        let failure(error) = take capture check_test_source(bytes) else { panic("accepted an invalid required constant") }
        assert((error.phase as u32) == (phase as u32), "unexpected constant diagnostic phase")
        assert(read bytes[error.span.begin as usize..error.span.end as usize] == spelling.as_bytes(), "unexpected constant diagnostic location")
        assert(error.message().starts_with(reason), "unexpected constant diagnostic")
    }
    let _ = (capture check_test_source(b"const EMPTY: Unit = ()")).or_panic()
}

@test
fn required_constant_recovery_diagnostic_identity(): Unit {
    let span = Span(3u32, 7u32, 12u32)
    let first = CheckError(CheckPhase.Constant, span, "same diagnostic")
    assert(same_error(first, first), "an identical diagnostic must be deduplicated")
    assert(!same_error(first, CheckError(CheckPhase.Type, span, "same diagnostic")), "a diagnostic phase is part of its identity")
    assert(!same_error(first, CheckError(CheckPhase.Constant, Span(4u32, 7u32, 12u32), "same diagnostic")), "a diagnostic source is part of its identity")
    assert(!same_error(first, CheckError(CheckPhase.Constant, Span(3u32, 8u32, 12u32), "same diagnostic")), "a diagnostic start is part of its identity")
    assert(!same_error(first, CheckError(CheckPhase.Constant, Span(3u32, 7u32, 13u32), "same diagnostic")), "a diagnostic end is part of its identity")
    assert(!same_error(first, CheckError(CheckPhase.Constant, span, "another diagnostic")), "a diagnostic message is part of its identity")
    var reported = List<super.ReportedError>()
    var detail = alloc.string.from_text("first detail")
    record_error(mut reported, first, mut detail)
    detail.push_str("second detail")
    record_error(mut reported, first, mut detail)
    assert(reported.len() == 1usize && reported[0usize].detail.as_text() == "first detail", "duplicate diagnostics must retain the first detail")
    detail.push_str("distinct phase")
    record_error(mut reported, CheckError(CheckPhase.Type, span, "same diagnostic"), mut detail)
    assert(reported.len() == 2usize && reported[1usize].detail.as_text() == "distinct phase", "distinct diagnostic phases must keep their detail")
}

@test
fn c_product_field_layout(): Unit {
    let (_, checked) = (capture check_test_source(
        b"@layout( C )\npub copy type Packet { pub tag: u8; payload: ptr<mut Packet>; length: Length }\ncopy type Length { value: u32 }\ntype Empty {}"
    )).or_panic()
    let packet = read checked.products[0usize]
    assert(packet.c_layout && packet.copyable && packet.exported && packet.fields[0usize].exported,
        "product declaration lost its representation or modifiers")
    let present(packet_pt) = checked.types.field_pointer_of(packet.fields[1usize].field_type) else {
        panic("pointer field lost its access or pointee type")
    }
    let PointerAccess.Mut = packet_pt.access else {
        panic("pointer field lost its access or pointee type")
    }
    let Pointee.Product(pointee) = packet_pt.pointee else {
        panic("pointer field lost its access or pointee type")
    }
    let ft2 = packet.fields[2usize].field_type.id()
    let present(length) = checked.types.product_of(DataType.Store(ft2)) else { panic("expected a by-value field") }
    assert(pointee.is(ProductId(0usize, 0usize)) && length.is(ProductId(0usize, 1usize)), "wrong nominal field identity")
    let packet_layout = packet.layout
    let layout = packet_layout.or_panic()
    assert(packet.fields[0usize].offset == 0u64 && packet.fields[1usize].offset == 8u64 &&
        packet.fields[2usize].offset == 16u64 && layout.size == 24u64 && layout.alignment == 8u64,
        "product layout lost interior or trailing padding")
    let empty_layout = checked.products[2usize].layout
    let empty = empty_layout.or_panic()
    assert(empty.size == 0u64 && empty.alignment == 1u64, "empty product has nonempty storage")
}

@test
fn union_field_layouts_overlap_in_concrete_and_generic_queries(): Unit {
    let source = b"union Direct { byte: u8; wide: u64; small: u16 }\nunion Generic<T> { byte: u8; value: T }\nunion Zero { value: Unit }\nfn direct(value: Generic<u64>): Unit {}\nfn size(): usize { core.mem.size_of<Generic<u64>>() }\nfn small(): usize { core.mem.size_of<Generic<u32>>() }\nfn alignment(): usize { core.mem.align_of<Generic<u32>>() }"
    let (_, checked) = match take capture check_test_source(source) {
        success(result) => take result,
        failure(error) => panic(error.message())
    }
    let direct = read checked.products[0usize]
    let present(layout) = direct.layout else { panic("missing union layout") }
    assert(layout.size == 8u64 && layout.alignment == 8u64 &&
        direct.fields[0usize].offset == 0u64 && direct.fields[1usize].offset == 0u64 &&
        direct.fields[2usize].offset == 0u64, "direct union fields must overlap at offset zero")
    let present(zero) = checked.products[2usize].layout else { panic("missing zero-sized union field layout") }
    assert(zero.size == 0u64 && zero.alignment == 1u64, "a zero-sized union field must not add storage")
    var concrete = false
    for index in 3usize..checked.products.len() {
        let product = read checked.products[index]
        if product.name.as_slice() != b"Generic" || product.fields.len() != 2usize { continue }
        let present(layout) = product.layout else { panic("missing concrete generic union layout") }
        let present(scalar) = DataType.Store(product.fields[1usize].field_type.id()).scalar() else { panic("missing concrete generic field") }
        let expected = if scalar.is(Scalar.U64) { 8u64 } else if scalar.is(Scalar.U32) { 4u64 } else { panic("unexpected concrete generic field") }
        assert(layout.size == expected && layout.alignment == expected &&
            product.fields[0usize].offset == 0u64 && product.fields[1usize].offset == 0u64,
            "concrete generic union fields must overlap")
        if scalar.is(Scalar.U64) { concrete = true }
    }
    assert(concrete, "missing concrete generic union")
    for index in 1usize..4usize {
        let facts = read checked.bodies[index]
        var found = false
        for expression in facts.expressions.as_slice() {
            if let present(fact) = expression, let present(value) = fact.integer {
                let expected = if index == 1usize { 8u128 } else { 4u128 }
                assert(value == expected, "generic union layout query must overlap fields")
                found = true
            }
        }
        assert(found, "missing generic union layout query result")
    }
}

@test
fn union_fields_reject_empty_and_unsized_storage(): Unit {
    let cases = [
        ("union Empty {}", "union Empty {}", "union must contain at least one field"),
        ("union Empty<T> {}", "union Empty<T> {}", "union must contain at least one field"),
        ("union Raw { bytes: [u8] }", "[u8]", "union field must have a sized type"),
        ("union Raw { bytes: [i32] }", "[i32]", "union field must have a sized type"),
        ("union Raw { bytes: ([u8]) }", "[u8]", "union field must have a sized type"),
        ("union Generic<T: unsized> { value: T }", "T", "union field must have a sized type"),
        ("union Generic<T: unsized> { value: T? }", "T", "union field must have a sized type"),
        ("union Generic<T: unsized> { value: [T; 1] }", "T", "union field must have a sized type"),
        ("union Generic<T: unsized> { value: Outcome<T, u8> }", "T", "union field must have a sized type"),
        ("type Tail { data: [u8] }\nunion Raw { value: Tail }", "value: Tail", "union field must have a sized type"),
        ("type Tail { data: [u8] }\nunion Raw { value: Outcome<Tail, u8> }", "value: Outcome<Tail, u8>", "union field must have a sized type"),
        ("type Tail { data: [u8] }\nunion Raw { value: Outcome<u8, Tail?> }", "value: Outcome<u8, Tail?>", "union field must have a sized type")
    ]
    for (source, spelling, reason) in cases {
        let bytes = source.as_bytes()
        let failure(error) = take capture check_test_source(bytes) else { panic("accepted an empty or unsized union field") }
        let CheckPhase.Type = error.phase else { panic(error.message()) }
        assert(error.message() == reason, "wrong union layout diagnostic")
        assert(read bytes[error.span.begin as usize..error.span.end as usize] == spelling.as_bytes(),
            "union layout diagnostic must identify its declaration or field")
    }
    let _ = (capture check_test_source(b"union Sized<T> { value: T }\nunion Pointers<T: unsized> { value: ptr<read T>; flags: u64 }\nunion Array { value: [u8; 1] }\nunion OutcomeField { value: Outcome<u8, u16> }")).or_panic()
}

@test
fn applied_product_annotation_identity(): Unit {
    let source = b"copy type Pair<T, U = u64> { left: T; right: U }\ncopy type Wrapper<T> { pair: Pair<T> }\ncopy type Use { first: Pair<u8>; same: Pair<u8, u64>; other: Pair<u16>; wrapped: Wrapper<u8> }\nfn inspect(read pair: Pair<u8, u64>): Unit {}"
    let (_, checked) = match take capture check_test_source(source) {
        success(result) => take result,
        failure(error) => panic(error.message())
    }
    let fields = read checked.products[2usize].fields
    let ft0 = fields[0usize].field_type.id()
    let present(first) = checked.types.product_of(DataType.Store(ft0)) else { panic("expected concrete product field") }
    let ft1 = fields[1usize].field_type.id()
    let present(same) = checked.types.product_of(DataType.Store(ft1)) else { panic("expected explicit default argument") }
    let ft2 = fields[2usize].field_type.id()
    let present(other) = checked.types.product_of(DataType.Store(ft2)) else { panic("expected distinct concrete product") }
    let ft3 = fields[3usize].field_type.id()
    let present(wrapped) = checked.types.product_of(DataType.Store(ft3)) else { panic("expected nested concrete product") }
    let nft0 = checked.products[wrapped.index].fields[0usize].field_type.id()
    let present(nested) = checked.types.product_of(DataType.Store(nft0)) else {
        panic("expected substituted nested application")
    }
    let present(parameter) = checked.types.read_product_place(checked.functions[0usize].parameters[0usize]) else {
        panic("expected concrete parameter")
    }
    assert(first.is(same) && first.is(nested) && first.is(parameter) && !first.is(other),
        "concrete applications must share exact nominal identity")
    let present(layout) = checked.products[first.index].layout else { panic("expected a concrete object layout") }
    assert(layout.size == 16u64 && layout.alignment == 8u64, "concrete layout did not use substituted types")
}

@test
fn generic_product_layout(): Unit {
    let (_, checked) = (capture check_test_source(
        b"type Storage<T, U = T> { ptr: ptr<mut T>; len: usize; last: U; drop {} }\ntype Pair<T> { a: T; b: T }\nfn run(): usize { core.mem.size_of<Storage<u8>>() + core.mem.align_of<Pair<Storage<u8>>>() }"
    )).or_panic()
    let facts = read checked.bodies[0usize]
    var layouts = List<u128>()
    for expression in facts.expressions.as_slice() {
        if let present(fact) = expression, let present(value) = fact.integer { layouts.push(value) }
    }
    assert(layouts.len() == 2usize && layouts[0usize] == 24u128 && layouts[1usize] == 8u128,
        "concrete generic product layout does not match substituted fields")
}

@test
fn recursive_generic_product_layout(): Unit {
    let failure(error) = take capture check_test_source(
        b"type Cycle<T> { next: Cycle<T> }\nfn run(): usize { core.mem.size_of<Cycle<u8>>() }"
    ) else { panic("recursive generic product has a finite layout") }
    let CheckPhase.Type = error.phase else { panic("expected a type diagnostic for a recursive product") }
    assert(error.message() == "recursive by-value product has no finite layout",
        "generic layout did not identify its active concrete instance")
}

@test
fn generic_layout_with_payload_enum_field(): Unit {
    let (_, checked) = (capture check_test_source(
        b"pub type PushError<T> { value: T; error: TryReserveError }\ntype TryReserveError { kind: ReserveErrorKind }\ncopy enum ReserveErrorKind { CapacityOverflow; AllocError(AllocError) }\ncopy type AllocError { size: usize; align: usize }\nfn run(): usize { core.mem.size_of<PushError<u8>>() }"
    )).or_panic()
    let present(layout) = checked.products[1usize].layout else { panic("missing reserve error layout") }
    assert(layout.size == 24u64 && layout.alignment == 8u64, "payload enum did not contribute its aligned layout")
    let facts = read checked.bodies[0usize]
    for expression in facts.expressions.as_slice() {
        if let present(fact) = expression, let present(size) = fact.integer {
            assert(size == 32u128, "generic field did not use the payload enum's layout")
            return
        }
    }
    panic("missing checked size")
}

@test
fn enum_payload_layout_preserves_nested_owned_fields(): Unit {
    let (_, checked) = (capture check_test_source(
        b"enum Task { Wide(Bits); Resource(Owner); Slot(usize?) }\ncopy enum Bits { Empty; Wide(u128) }\ntype Owner { handle: u64 }"
    )).or_panic()
    let present(layout) = checked.enumerations[0usize].payload_layout else { panic("missing owned enum layout") }
    assert(layout.size == 80u64 && layout.alignment == 16u64, "nested enum payload lost its layout")
    let present(owner) = checked.types.product_of(checked.enumerations[0usize].variants[1usize].types[0usize]) else {
        panic("owned variant lost its nominal payload")
    }
    assert(!checked.products[owner.index].copyable, "owned variant payload was promoted to Copy")
}

@test
fn interface_self_default_arguments(): Unit {
    let head = b"pub interface PartialEq<Rhs: unsized = Self> {\n    fn eq(read other: Rhs): bool;\n    fn ne(read other: Rhs): bool { !self.eq(other) }\n}\nfn same<T: PartialEq>(): bool { true }\n"
    var valid = head.to_vec()
    valid.extend_from_slice(b"fn explicit<T: PartialEq<T>>(): bool { same<T>() }\nfn implicit<T: PartialEq>(): bool { explicit<T>() }\nfn unsized_rhs<L: PartialEq<R>, R: unsized>(): bool { true }")
    let _ = (capture check_test_source(valid.as_slice())).or_panic()

    var distinct = head.to_vec()
    distinct.extend_from_slice(b"fn required<T: PartialEq<T>, U>(): bool { true }\nfn actual<T: PartialEq<U>, U>(): bool { required<T, U>() }")
    let failure(error) = take capture check_test_source(distinct.as_slice()) else { panic("accepted an unrelated interface argument") }
    assert(error.message() == "generic type argument does not satisfy the required interface", "wrong interface argument diagnostic")

    let failure(error) = take capture check_test_source(
        b"interface Contrasting<Rhs: unsized = Self> {\n    fn eq(read other: Rhs): bool;\n    fn ne(read other: Self): bool { !self.eq(other) }\n}"
    ) else { panic("treated a default as an equality in a method body") }
    assert(error.message() == "argument does not match the interface parameter type", "wrong default method diagnostic")

    let failure(error) = take capture check_test_source(
        b"interface SizedArgument<Rhs> {}\nfn invalid<L: SizedArgument<R>, R: unsized>(): bool { true }"
    ) else { panic("accepted a potentially unsized argument for a sized interface parameter") }
    assert(error.message() == "interface type argument must be sized", "wrong unsized argument diagnostic")
}

@test
fn applied_superinterface_arguments(): Unit {
    let head = b"interface Equal<Rhs: unsized = Self> { fn eq(read other: Rhs): bool; }\ninterface Reflexive: Equal {}\ninterface Project<Left: unsized, Right: unsized>: Equal<Right> {}\ninterface Reverse<First: unsized, Second: unsized>: Project<Second, First> {}\nfn requires<T: Equal<U>, U, V>(): bool { true }\nfn same<T: Equal>(): bool { true }\n"
    var valid = head.to_vec()
    valid.extend_from_slice(b"fn project<T: Project<V, U>, U, V>(): bool { requires<T, U, V>() }\nfn reverse<T: Reverse<U, V>, U, V>(): bool { requires<T, U, V>() }\nfn reflexive<T: Reflexive>(): bool { same<T>() }")
    let _ = (capture check_test_source(valid.as_slice())).or_panic()

    var distinct = head.to_vec()
    distinct.extend_from_slice(b"fn wrong<T: Reverse<V, U>, U, V>(): bool { requires<T, U, V>() }")
    let failure(error) = take capture check_test_source(distinct.as_slice()) else { panic("accepted an unrelated inherited argument") }
    assert(error.message() == "generic type argument does not satisfy the required interface", "wrong inherited argument diagnostic")
}

@test
fn abstract_optional_enum_default(): Unit {
    let prefix = """
        @layout(i8)
        copy enum Order { Less = -1; Equal = 0; Greater = 1 }
        extend Order {
            fn is_lt(): bool { match self { Order.Less => true, Order.Equal => false, Order.Greater => false } }
            fn unchanged(): Order { self }
        }
        interface Equal<Rhs: unsized = Self> { fn eq(read other: Rhs): bool; }
        interface Compare<Rhs: unsized = Self>: Equal<Rhs> {
            fn order(read other: Rhs): Order?;
            fn less(read other: Rhs): bool {
                match self.order(other) {
        """
    for (arms, message) in [
        ("present(value) => value.is_lt(), none => false", ""),
        ("present(value) => value.unchanged(), none => false", "default body does not match the declared result type"),
        ("present(value) => value.is_lt(), none => value.is_lt()", "unresolved default method value"),
        ("present(value) => value.is_lt()", "nonexhaustive match")
    ] {
        var source = prefix.as_bytes().to_vec()
        source.extend_from_slice(arms.as_bytes())
        source.extend_from_slice(b"\n}\n}\n}")
        let result = take capture check_test_source(source.as_slice())
        if message.is_empty() {
            if let failure(error) = take result { core.panic.panic_fmt(f"{error.message()} at byte {error.span.begin}") }
        } else {
            let failure(error) = take result else { panic("accepted an invalid abstract comparison default") }
            assert(error.message() == message, "unexpected abstract comparison diagnostic")
        }
    }
}

@test
fn applied_scalar_read_witness(): Unit {
    let prefix = """
        @layout(i8)
        copy enum Order { Less = -1; Equal = 0 }
        extend Order {
            fn is_lt(): bool { match self { Order.Less => true, Order.Equal => false } }
        }
        interface Equal<Rhs: unsized = Self> {
            fn equals(read other: Rhs): bool;
            fn differs(read other: Rhs): bool { !self.equals(other) }
        }
        interface Reflexive: Equal {}
        interface Compare<Rhs: unsized = Self>: Equal<Rhs> {
            fn order(read other: Rhs): Order?;
            fn less(read other: Rhs): bool {
                match self.order(other) { present(value) => value.is_lt(), none => false }
            }
        }
        extend usize implements Compare {
            fn order(read other: usize): Order? {
                if self < other { present(Order.Less) } else { none }
            }
        }
        """
    for (tail, message) in [
        ("extend usize implements Equal { fn equals(read other: usize): bool { self == other } }\nextend usize implements Reflexive {}\nfn call(): bool { (40usize).less(42usize) && (42usize).differs(40usize) }", ""),
        ("extend usize implements Equal<i32> { fn equals(read other: i32): bool { other == 0i32 } }",
            "type does not implement this interface"),
        ("extend usize implements Equal { fn equals(other: usize): bool { self == other } }",
            "method signature does not match the interface")
    ] {
        var source = prefix.as_bytes().to_vec()
        source.extend_from_slice(tail.as_bytes())
        let result = take capture check_test_source(source.as_slice())
        if message.is_empty() {
            if let failure(error) = take result { core.panic.panic_fmt(f"{error.message()} at byte {error.span.begin}") }
        } else {
            let failure(error) = take result else { panic("accepted an invalid applied witness") }
            assert(error.message() == message, "unexpected applied witness diagnostic")
        }
    }
}

@test
fn mixed_generic_slice_signatures(): Unit {
    let head = b"interface Equal<U> {}\nfn length<T: Equal<U>, U, region r, region s>(read left: [T] from r, read right: [U] from s): usize { left.len() }\n"
    var valid = head.to_vec()
    valid.extend_from_slice(b"fn relay<T: Equal<U>, region a, U, region b>(read left: [T] from a, read right: [U] from b): usize { length<T, U, region a, region b>(left, right) }\nfn outer<T: Equal<U>, U, region a, region b>(read left: [T] from a, read right: [U] from b): usize { relay<T, region a, U, region b>(left, right) }")
    valid.extend_from_slice(b"\nfn reordered<T: Equal<U>, U, region a, region b>(read left: [T] from a, read right: [U] from b): usize { relay<region a, region b, T, U>(left, right) }")
    let _ = (capture check_test_source(valid.as_slice())).or_panic()
    for (tail, message) in [
        ("fn relay<T: Equal<U>, U, region a, region b>(read left: [T] from a, read right: [U] from b): usize { length<T, U, region b, region a>(left, right) }",
            "slice does not originate from the required region"),
        ("fn relay<T: Equal<T>, U, region a, region b>(read left: [T] from a, read right: [U] from b): usize { length<T, U, region a, region b>(left, right) }",
            "generic type argument does not satisfy the required interface"),
        ("fn relay<T: Equal<U>, U, region a, region b>(read left: [T] from missing, read right: [U] from b): usize { left.len() }",
            "unknown generic region"),
        ("fn relay<T: Equal<U, T>, U, region a>(read left: [T] from a): usize { left.len() }",
            "interface type argument count does not match"),
        ("fn relay<T: Equal, region a>(read left: [T] from a): usize { left.len() }",
            "interface type argument count does not match")
    ] {
        var source = head.to_vec()
        source.extend_from_slice(tail.as_bytes())
        let failure(error) = take capture check_test_source(source.as_slice()) else { panic("accepted an invalid dependent slice signature") }
        assert(error.message() == message, "wrong dependent slice signature diagnostic")
    }
}

@test
fn regional_enum_template_payloads(): Unit {
    let valid = b"interface Owner { type Value; }\nenum Choice<region r, T: Owner + unsized> { View(read T from r); Owned(T.Value) }"
    let (_, checked) = (capture check_test_source(valid)).or_panic()
    let item = read checked.enumerations[0usize]
    assert(!item.value_eligible && item.payload_layout.is_none(), "an abstract enum must not have a concrete layout")
    for (source, message) in [
        (b"interface Owner { type Value; }\nenum Choice<region r, T: Owner + unsized> { View(read T from s); Owned(T.Value) }".to_vec(),
            "unknown region or view source"),
        (b"interface Owner { type Value; }\nenum Choice<region r, T: Owner + unsized> { View(read T from r); Owned(T.Missing) }".to_vec(),
            "associated type is not declared by this interface"),
        (b"enum Choice<region r, T: unsized> { View(read T from r); Owned(T.Value) }".to_vec(),
            "associated type requires an interface bound"),
        (b"enum Choice<region r, T: unsized> { View(read T from r); Owned(T) }".to_vec(),
            "by-value enum payload requires a sized type")
    ] {
        let failure(error) = take capture check_test_source(source.as_slice()) else { panic("accepted an invalid enum template") }
        assert(error.message() == message, "wrong enum template diagnostic")
    }
}

@test
fn enum_payload_layout_tracks_named_borrows(): Unit {
    let (_, checked) = (capture check_test_source(
        b"type Bytes { data: [u8] }\ncopy enum Mode<region r> { Object; Executable(read Bytes from r) }"
    )).or_panic()
    let present(layout) = checked.enumerations[0usize].payload_layout else { panic("missing borrowed enum layout") }
    assert(layout.size == 24u64 && layout.alignment == 8u64, "unsized view lost its descriptor layout");
    let failure(error) = take capture check_test_source(
        b"type Bytes { data: [u8] }\ncopy enum Mode<region r> { Executable(read Bytes from missing) }"
    ) else { panic("enum accepted a view from an undeclared region") }
    let CheckPhase.Region = error.phase else { panic("expected a region diagnostic") }
}

@test
fn enum_payload_layout_rejects_recursive_fields(): Unit {
    let failure(error) = take capture check_test_source(
        b"enum First { Link(Second) }\nenum Second { Link(First) }"
    ) else { panic("recursive enum payload has a finite layout") }
    let CheckPhase.Type = error.phase else { panic("expected a type diagnostic for a recursive enum") }
    assert(error.message() == "recursive by-value enum has no finite layout", "missed enum backedge in layout dependencies")
}

@test
fn reject_mixed_by_value_layout_cycle(): Unit {
    let failure(error) = take capture check_test_source(
        b"copy type Wrapper { kind: Kind }\ncopy enum Kind { Unit; Recursive(Wrapper) }"
    ) else { panic("mixed product and enum cycle has a finite layout") }
    let CheckPhase.Type = error.phase else { panic("expected a type diagnostic for a recursive product") }
    assert(error.message() == "recursive by-value product has no finite layout",
        "mixed layout cycle did not identify its active product")
}

@test
fn generic_layout_checks_exact_bound(): Unit {
    let declarations = b"interface Storage { static fn tag(): u8 }\ncopy type Default {}\ncopy type Other {}\nextend Default implements Storage { static fn tag(): u8 { 0u8 } }\ntype Buffer<T, A: Storage = Default> { value: T; allocator: A }\n"
    let mut_bytes = {
        var source = declarations.to_vec()
        source.extend_from_slice(b"fn run(): usize { core.mem.size_of<Buffer<u8>>() }")
        take source
    }
    let _ = (capture check_test_source(mut_bytes.as_slice())).or_panic()
    var invalid = declarations.to_vec()
    invalid.extend_from_slice(b"fn run(): usize { core.mem.size_of<Buffer<u8, Other>>() }")
    let failure(error) = take capture check_test_source(invalid.as_slice()) else {
        panic("same-layout allocator bypassed its bound")
    }
    let CheckPhase.Type = error.phase else { panic("expected a type diagnostic for an unsatisfied bound") }
}

@test
fn fieldless_enum_layout(): Unit {
    let (_, checked) = (capture check_test_source(
        b"@layout(C) type Record { head: u8; first: First; second: Second }\n@layout(i8) pub copy enum Ordering { Less = -1; Equal = 0; Greater = 1 }\n@layout(i16) copy enum First { Min = -32768i16; Next; Max = 32767; Reset = -1; Zero }\n@layout(i16) copy enum Second { Zero }\n@layout(u128) enum Wide { Zero = -0; Almost = 340282366920938463463374607431768211454u128; Max }"
    )).or_panic()
    let ordering = read checked.enumerations[0usize]
    let ordering_layout = ordering.representation.hosted_layout()
    assert(ordering.copyable && ordering.visibility.exported() && ordering_layout.size == 1u64 && ordering_layout.alignment == 1u64 &&
        ordering.variants[0usize].discriminant_bits == 255u128 && ordering.variants[1usize].discriminant_bits == 0u128 &&
        ordering.variants[2usize].discriminant_bits == 1u128, "Ordering lost its signed i8 representation")
    let first = read checked.enumerations[1usize]
    assert(first.variants[0usize].discriminant_bits == 32768u128 && first.variants[1usize].discriminant_bits == 32769u128 &&
        first.variants[2usize].discriminant_bits == 32767u128 && first.variants[4usize].discriminant_bits == 0u128,
        "signed progression did not advance or reset correctly")
    let wide = read checked.enumerations[3usize]
    assert(wide.variants[0usize].discriminant_bits == 0u128 &&
        wide.variants[2usize].discriminant_bits == 340282366920938463463374607431768211455u128,
        "wide unsigned progression lost high bits")
    let record = read checked.products[0usize]
    let ft1 = record.fields[1usize].field_type.id()
    let present(first_id) = checked.types.enumeration_of(DataType.Store(ft1)) else { panic("expected nominal field") }
    let ft2 = record.fields[2usize].field_type.id()
    let present(second_id) = checked.types.enumeration_of(DataType.Store(ft2)) else { panic("expected nominal field") }
    let record_layout = record.layout
    let layout = record_layout.or_panic()
    assert(first_id.index == 1usize && second_id.index == 2usize &&
        record.fields[1usize].offset == 2u64 && record.fields[2usize].offset == 4u64 &&
        layout.size == 6u64 && layout.alignment == 2u64, "enum fields lost identity or layout")
}

@test
fn native_fieldless_enum_layout(): Unit {
    let (_, checked) = (capture check_test_source(
        b"copy enum Empty {}\ncopy enum PackageOption { Accepted; Invalid; Other }\nenum Codes { Min = -2147483648i32; Next; Max = 2147483647; Reset = -1; Zero }\ncopy type Record { head: u8; empty: Empty; tag: PackageOption }"
    )).or_panic()
    let empty = read checked.enumerations[0usize]
    let options = read checked.enumerations[1usize]
    let codes = read checked.enumerations[2usize]
    let EnumRepresentation.Uninhabited = empty.representation else { panic("expected an uninhabited enum") }
    let EnumRepresentation.Native = options.representation else { panic("expected native enum storage") }
    assert(empty.variants.is_empty() && options.variants[2usize].discriminant_bits == 2u128,
        "default discriminants must start at zero and follow declaration order")
    assert(codes.variants[0usize].discriminant_bits == 2147483648u128 &&
        codes.variants[1usize].discriminant_bits == 2147483649u128 &&
        codes.variants[2usize].discriminant_bits == 2147483647u128 &&
        codes.variants[4usize].discriminant_bits == 0u128, "default discriminants must follow signed i32 progression")
    let record = read checked.products[0usize]
    let record_layout = record.layout
    let layout = record_layout.or_panic()
    assert(record.fields[1usize].offset == 1u64 && record.fields[2usize].offset == 4u64 &&
        layout.size == 8u64 && layout.alignment == 4u64, "default enum fields lost their storage layout")
}

@test
fn fieldless_enum_diagnostics(): Unit {
    let cases = [
        ("@layout(i8) enum E { A; A }", CheckPhase.Name, "A", "duplicate enum variant"),
        ("@layout(u8) enum E { A = -0; B = 0 }", CheckPhase.Type, "B = 0", "duplicate enum discriminant"),
        ("@layout(i8) enum E { A = -129 }", CheckPhase.Type, "-129", "enum discriminant is outside its representation"),
        ("@layout(i8) enum E { A = 127; B }", CheckPhase.Type, "B", "enum discriminant is outside its representation"),
        ("@layout(u8) enum E { A = -1 }", CheckPhase.Type, "-1", "enum discriminant is outside its representation"),
        ("@layout(u8) enum E { A = 255; B }", CheckPhase.Type, "B", "enum discriminant is outside its representation"),
        ("@layout(i8) enum E { A = 1u8 }", CheckPhase.Type, "1u8", "discriminant suffix does not match the enum representation"),
        ("@layout(i8) enum E { A }\ncopy type Record { field: E }", CheckPhase.Type, "copy type Record { field: E }", "Copy product field is not Copy"),
        ("@layout(i8) enum E {}", CheckPhase.Attribute, "@layout(i8) enum E {}", "an uninhabited enum cannot specify a tag representation"),
        ("@layout(i8) enum E { A(u8) }", CheckPhase.Feature, "u8", "native semantic checking does not support this construct yet"),
        ("@layout(i8) enum E { A = 1 + 2 }", CheckPhase.Feature, "1 + 2", "native semantic checking does not support this construct yet"),
        ("enum E { A = -0; B = 0 }", CheckPhase.Type, "B = 0", "duplicate enum discriminant"),
        ("enum E { A = 2147483647; B }", CheckPhase.Type, "B", "enum discriminant is outside its representation"),
        ("enum E { A = -2147483649 }", CheckPhase.Type, "-2147483649", "enum discriminant is outside its representation"),
        ("enum E { A = 1u32 }", CheckPhase.Type, "1u32", "discriminant suffix does not match the enum representation"),
        ("enum E { A = 1 + 2 }", CheckPhase.Feature, "1 + 2", "native semantic checking does not support this construct yet")
    ]
    for (source, phase, lexeme, message) in read cases {
        let failure(error) = capture check_test_source(source.as_bytes()) else { panic("invalid or unimplemented enum accepted") }
        let span = error.span
        let bytes = source.as_bytes()
        assert((error.phase as u32) == (phase as u32) && error.message() == message &&
            read bytes[span.begin as usize..span.end as usize] == lexeme.as_bytes(), "wrong enum diagnostic")
    }
}

@test
fn assembly_expansion_diagnostics(): Unit {
    let cases = [
        ("extend Map {\n@cfg(target_arch = \"x86_64\")\n@inline(always)\nfn find() { asm!(\"nop\", options(nomem)) }\n}", "", none),
        ("extend Map {\n@cfg(not(target_arch = \"x86_64\"))\nfn find() { asm!(strange(reg) 0) }\n}", "", none),
        ("fn f() { other.arch.asm!(\"nop\", strange(reg) 0) }", "(", present(CheckPhase.Parse)),
        ("macro asm { () => { 42 }; }\nfn f(): i32 { asm!{} + self.asm!{} }", "", none)
    ]
    for (text, lexeme, expected) in cases {
        let bytes = text.as_bytes()
        let parsed = nylon_syntax.parse(bytes, 0u32)
        let features = List<String>()
        let items = (take capture active_items(bytes, parsed, features)).or_panic()
        var sources = List<SourceModule>()
        sources.push(SourceModule(present(SourceFile(bytes.to_vec(), take parsed, List<(u32, usize)>())),
            0usize, Map<List<u8>, ModuleLink>(), 0usize, none, take items, 0u8))
        var mounts = List<Map<List<u8>, usize>>()
        mounts.push(Map<List<u8>, usize>())
        let libraries = Map<List<u8>, usize>()
        let feature_sets = List<List<String>>()
        var detail = alloc.string.new()
        let result = take capture expand_modules(sources, mounts, libraries, feature_sets, true, mut detail)
        if let present(phase) = expected {
            match read result {
                failure(error) => {
                    let span = error.span
                    assert(error.phase as u32 == phase as u32 &&
                        read bytes[span.begin as usize..span.end as usize] == lexeme.as_bytes(),
                        "assembly diagnostic changed its phase or location")
                },
                success(_) => { assert(false, "assembly was silently accepted") }
            }
        } else {
            assert(result.is_success(), "cfg-inactive or shadowed assembly reached builtin parsing")
        }
    }
}

fn assert_local(read body: BodyFacts, id: NodeId, expected: usize, scalar: Scalar): Unit {
    let stored = body.expression(id)
    let fact = stored.or_panic()
    let present(Binding.Local(index)) = fact.binding else { panic("expected a local binding fact") }
    let present(actual) = fact.scalar else { panic("expected a scalar binding fact") }
    assert(index == expected && actual.is(scalar), "wrong local identity or type")
}

@test
fn scalar_local_facts(): Unit {
    let (parsed, checked) = (capture check_test_source(
        b"fn first(x: i32): i32 { var x: i32 = { let inner = x; inner }; x += 2; x -= 1; x *= 3; x /= 2; x %= 2; (x) = { let x = true; let _ = x; 5 }; let x = x; x }\nfn second(): bool { let flag = false; flag }"
    )).or_panic()
    let first = read checked.functions[0usize]
    let second = read checked.functions[1usize]
    let first_facts = read checked.bodies[0usize]
    let second_facts = read checked.bodies[1usize]
    assert(first.local_count == 4usize && second.local_count == 1usize, "local counts include a discard or cross function boundaries")
    assert(first_facts.expression(second.body).is_none() && second_facts.expression(first.body).is_none(),
        "body fact lookup crossed a function boundary")
    let block = node(parsed, first.body)
    let outer = child(parsed, block, 0u32)
    assert_local(first_facts, outer, 0usize, Scalar.Unit)
    let initial = node(parsed, child(parsed, node(parsed, outer), 2u32))
    let inner = child(parsed, initial, 0u32)
    assert_local(first_facts, inner, 1usize, Scalar.Unit)
    let parameter = child(parsed, node(parsed, inner), 1u32)
    let parameter_fact = first_facts.expression(parameter)
    let present(Binding.Parameter(index)) = parameter_fact.or_panic().binding else {
        panic("initializer did not resolve the shadowed parameter")
    }
    assert(index == 0usize, "wrong parameter identity")
    assert_local(first_facts, child(parsed, initial, 1u32), 1usize, Scalar.I32)
    for offset in 1u32..7u32 { assert_local(first_facts, child(parsed, block, offset), 0usize, Scalar.Unit) }
    let replacement = node(parsed, child(parsed, node(parsed, child(parsed, block, 6u32)), 1u32))
    assert_local(first_facts, child(parsed, replacement, 0u32), 2usize, Scalar.Unit)
    let discard = child(parsed, replacement, 1u32)
    let stored = first_facts.expression(discard)
    let discard_fact = stored.or_panic()
    let present(scalar) = discard_fact.scalar else { panic("discard did not complete") }
    let present(Binding.DiscardPlace) = discard_fact.binding else { panic("discard did not preserve place access") }
    assert(scalar.is(Scalar.Unit), "discard did not produce Unit")
    assert_local(first_facts, child(parsed, node(parsed, discard), 1u32), 2usize, Scalar.Bool)
    let shadow = child(parsed, block, 7u32)
    assert_local(first_facts, shadow, 3usize, Scalar.Unit)
    assert_local(first_facts, child(parsed, node(parsed, shadow), 1u32), 0usize, Scalar.I32)
    assert_local(first_facts, child(parsed, block, 8u32), 3usize, Scalar.I32)
    assert_local(second_facts, child(parsed, node(parsed, second.body), 1u32), 0usize, Scalar.Bool)
}

@test
fn scalar_local_diagnostics(): Unit {
    let cases = [
        ("fn f(): i32 { let n = 1; n += 2; n }", CheckPhase.Type, "n += 2", "cannot assign immutable binding more than once"),
        ("fn f(): i32 { var n = 1; n = false; n }", CheckPhase.Type, "n = false", "expected i32, found bool"),
        ("fn f(): bool { let n: bool = 1; n }", CheckPhase.Type, "let n: bool = 1", "expected bool, found i32"),
        ("fn f(): bool { var n = true; n %= false; n }", CheckPhase.Type, "n %= false", "operator is not available for this scalar type"),
        ("fn f(): i32 { let n = n; n }", CheckPhase.Name, "n", "unresolved value"),
        ("fn f(): i32 { let _ = { let hidden = 1; hidden }; hidden }", CheckPhase.Name, "hidden", "unresolved value"),
        ("fn f(): i32 { 1 }\nfn g(): Unit { let _ = f }", CheckPhase.Feature, "f", "native semantic checking does not support this construct yet")
    ]
    for (source, phase, lexeme, message) in read cases {
        let failure(error) = capture check_test_source(source.as_bytes()) else { panic("invalid scalar local accepted") }
        let span = error.span
        let bytes = source.as_bytes()
        assert((error.phase as u32) == (phase as u32) && error.message() == message &&
            read bytes[span.begin as usize..span.end as usize] == lexeme.as_bytes(), "wrong local diagnostic")
    }
    let _ = (capture check_test_source(b"fn f(): Unit { var n: i32; () }")).or_panic()
    let _ = (capture check_test_source(b"fn f(): i32 { var n = 1; n &= 2; n }")).or_panic()
}

@test
fn macro_caller_location_provenance(): Unit {
    let cases = [
        "copy type Site { file: read [u8] from static; line: u64; column: u64 }\nmacro here { () => { core.intrinsics.caller_location<Site>().line }; }\nfn main(): i32 { let core = 0i32; here!() as i32 }",
        "copy type Site { file: read [u8] from static; line: u64; column: u64 }\nmacro helpers { () => { fn site(): u64 { core.intrinsics.caller_location<Site>().line } }; }\nhelpers!{}\nfn main(): i32 { site() as i32 }"
    ]
    for text in cases {
        let bytes = text.as_bytes()
        let parsed = nylon_syntax.parse(bytes, 0u32)
        let features = List<String>()
        let items = (take capture active_items(bytes, parsed, features)).or_panic()
        var sources = List<SourceModule>()
        sources.push(SourceModule(present(SourceFile(bytes.to_vec(), take parsed, List<(u32, usize)>())),
            0usize, Map<List<u8>, ModuleLink>(), 0usize, none, take items, 0u8))
        var mounts = List<Map<List<u8>, usize>>()
        mounts.push(Map<List<u8>, usize>())
        let libraries = Map<List<u8>, usize>()
        let feature_sets = List<List<String>>()
        var detail = alloc.string.new()
        var expansions = (take capture expand_modules(sources, mounts, libraries, feature_sets, true, mut detail)).or_panic()
        let (expanded, references) = expansions.pop().or_panic().or_panic()
        let syntax = nylon_syntax.parse(expanded.bytes.as_slice(), 0u32)
        let items = (take capture active_items(expanded.bytes.as_slice(), syntax, features)).or_panic()
        sources[0usize].items = take items
        var found = false
        for origin in expanded.origins.as_slice() {
            if !origin.reference { continue }
            let call = origin.invocation.or_panic()
            let spelling = origin.spelling
            let target = read bytes[call.begin as usize..call.end as usize]
            let token = read bytes[spelling.begin as usize..spelling.end as usize]
            assert((target == b"here!()" || target == b"helpers!{}") && spelling.begin < call.begin &&
                (token == b"core" || token == b"line"), "definition and invocation spans were lost")
            found = found || token == b"core"
        }
        sources[0usize].content = present(SourceFile(take expanded.bytes, take syntax, take references))
        let checked = (take capture check_modules(sources, mounts, true, libraries)).or_panic()
        var resolved = false
        for body in checked[0usize].bodies.as_slice() {
            for candidate in body.expressions.as_slice() {
                if let present(fact) = candidate, let present(Binding.CallerLocation(_)) = fact.binding {
                    resolved = true
                }
            }
        }
        assert(found && resolved, "fixed macro reference did not resolve as a caller location")
    }
}

@test
fn seed_generics_infer_complete_and_obligations(): Unit {
    let span = nylon_foundation.Span(0u32, 0u32, 1u32)
    var store = nylon_types.TypeStore.new()
    var env = super.generics.seed_generics.GenericEnvironment.empty(span)
    let param_t = (capture env.declare_type_parameter(mut store, b"T", true, true, false, false, span)).or_panic()
    let param_u = (capture env.declare_type_parameter(mut store, b"U", false, true, false, false, span)).or_panic()
    let param_n = (capture env.declare_const_parameter(mut store, b"N", nylon_types.TypeId.usize(), span)).or_panic()
    env.set_default(param_u, param_t)

    let pattern_arr = store.array_type(param_t, param_n)
    let actual_count = store.constant(nylon_types.TypeId.usize(), 6i64)
    let actual_arr = store.array_type(nylon_types.TypeId.i32(), actual_count)

    var bindings = List<nylon_types.store.records.TypeBinding>()
    bindings.push(nylon_types.store.records.TypeBinding(param_t, nylon_types.TypeId.unknown()))
    bindings.push(nylon_types.store.records.TypeBinding(param_u, nylon_types.TypeId.unknown()))
    bindings.push(nylon_types.store.records.TypeBinding(param_n, nylon_types.TypeId.unknown()))

    let matched = (capture super.generics.seed_generics.infer_generic(mut store, pattern_arr, actual_arr, mut bindings, span)).or_panic()
    assert(matched, "infer_generic must unify [T; N] against [i32; 6]")
    let _ = (capture super.generics.seed_generics.complete_generic_bindings(mut store, env, mut bindings, span)).or_panic()
    assert(bindings[0usize].argument.same(nylon_types.TypeId.i32()), "T must infer to i32")
    assert(bindings[1usize].argument.same(nylon_types.TypeId.i32()), "default U = T must substitute to i32")
    assert(store.constant_value(bindings[2usize].argument).or_panic() == 6i64, "N must infer to 6")

    let empty_assumptions = List<nylon_types.TypeId>()
    let _ = (capture super.generics.seed_generics.check_generic_obligations(mut store, bindings.as_slice(), empty_assumptions.as_slice(), span)).or_panic()

    // A non-Copy product must fail the Copy bound on T.
    let non_copy = store.declare_product(b"NonCopy".to_vec(), false)
    store.define_product(non_copy, List<nylon_types.store.records.TypeField>())
    var bad_bindings = List<nylon_types.store.records.TypeBinding>()
    bad_bindings.push(nylon_types.store.records.TypeBinding(param_t, non_copy))
    let failure(_) = capture super.generics.seed_generics.check_generic_obligations(mut store, bad_bindings.as_slice(), empty_assumptions.as_slice(), span) else {
        core.panic.panic("Copy bound on T must reject non-Copy product")
    }
}

@test
fn seed_generics_constant_expression_types(): Unit {
    let source = b"type Fixed { data: [u8; 2 + 2 * 3] }\n"
    let parsed = nylon_syntax.parse(source, 0u32)
    let file = SourceFile(source.to_vec(), take parsed, List<(u32, usize)>())
    // Locate the NodeKind.TypeArray node and evaluate its length child via seed_generics.constant_type.
    var length_node: nylon_syntax.SyntaxNode? = none
    for index in 0usize..file.syntax.nodes.len() {
        let candidate = file.syntax.nodes[index]
        if candidate.kind.is(NodeKind.TypeArray) {
            length_node = present(node(file.syntax, child(file.syntax, candidate, 1u32)))
            break
        }
    }
    let expr = length_node.or_panic()
    var store = nylon_types.TypeStore.new()
    let empty_names = List<List<u8>>()
    let empty_types = List<nylon_types.TypeId>()
    let eval = (capture super.generics.seed_generics.constant_type(mut store, file, none,
        empty_names.as_slice(), empty_types.as_slice(), expr, nylon_types.TypeId.usize())).or_panic()
    assert(store.constant_value(eval).or_panic() == 8i64, "2 + 2 * 3 must evaluate to 8 in TypeStore")
}
