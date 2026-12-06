import alloc.hash_map.{ Map, new as map_new }
import alloc.vec.{ List, new }
import mettle_foundation.{ Phase, Span }
import super.super.parser.parse
import super.super.token.{ Kind, reference_kind }
import super.super.tree.{ NodeKind, Parsed, SyntaxNode }
import super.{ InspectionError, project, project_recovered }

@test
fn bootstrap_inspection_shapes(): Unit {
    let bytes = "copy type P { value: ptr<read i32> }\nalias A = x.Y<i32>\nfn f() { var x: i32; x += 1 as i32; thing<T>.member<U>(arg: x); x .. }\n".as_bytes()
    let tree = parse(bytes, 0u32)
    let projected = capture project(read tree, bytes)
    let success(view) = take projected else { core.panic.panic("bootstrap projection rejected core grammar") }
    assert(view.products.len() == 1usize && view.products[0usize].copy_requested &&
        view.products[0usize].fields[0usize].annotation == "read".as_bytes(), "pointer field inspection changed")
    assert(view.aliases[0usize].name == "A".as_bytes() && view.aliases[0usize].target == "x::Y".as_bytes(), "alias path inspection changed")
    let body = read view.nodes[view.functions[0usize].body]
    let binding = read view.nodes[body.children[0usize]]
    let assignment = read view.nodes[body.children[1usize]]
    let cast = read view.nodes[assignment.children[1usize]]
    let call = read view.nodes[body.children[2usize]]
    let callee = read view.nodes[call.children[0usize]]
    let range = read view.nodes[body.children[3usize]]
    assert(binding.kind == 10u32 && binding.text == "x".as_bytes() && binding.semicolon &&
        binding.span.end - binding.span.begin == 3u32 && binding.children.is_empty(), "uninitialized binding inspection changed")
    assert(assignment.kind == 11u32 && assignment.text == "+=".as_bytes() &&
        cast.kind == 35u32 && cast.span.end - cast.span.begin == 1u32 && assignment.span.end == cast.span.end, "cast or assignment span includes the cast target")
    assert(call.kind == 7u32 && call.children.len() == 2usize && callee.kind == 3u32 &&
        callee.text == "thing::member".as_bytes() && callee.children.is_empty(), "qualified generic callee or named argument inspection changed")
    assert(range.kind == 28u32 && range.text == "..".as_bytes() && range.span.end - range.span.begin == 1u32 && !range.semicolon, "open-ended range span includes its operator")
}

@test
fn bootstrap_inspection_match(): Unit {
    let bytes = "fn f() { match x { -3..=0 | 2 if ready => y as i32, _ => 0 }; match mut x { _ => 1 }; match take x {} }".as_bytes()
    let tree = parse(bytes, 0u32)
    let success(view) = capture project(read tree, bytes) else { core.panic.panic("match projection failed") }
    let body = read view.nodes[view.functions[0usize].body]
    let first = read view.nodes[body.children[0usize]]
    let guarded = read view.nodes[first.children[1usize]]
    let unguarded = read view.nodes[first.children[2usize]]
    assert(first.kind == 20u32 && first.text == "read".as_bytes() && first.semicolon &&
        first.span.begin == 9u32 && first.span.end == 60u32 && first.children.len() == 3usize &&
        view.nodes[first.children[0usize]].text == "x".as_bytes(), "default match mode, span, or scrutinee changed")
    assert(guarded.kind == 21u32 && guarded.span.begin == 19u32 && guarded.span.end == 43u32 &&
        guarded.children.len() == 2usize && view.nodes[guarded.children[0usize]].text == "ready".as_bytes() &&
        view.nodes[guarded.children[1usize]].kind == 35u32, "guarded arm did not omit its pattern or preserve guard/value order")
    assert(unguarded.kind == 21u32 && unguarded.children.len() == 1usize &&
        view.nodes[unguarded.children[0usize]].text == "0".as_bytes(), "unguarded arm lost its value")
    let mutable = read view.nodes[body.children[1usize]]
    let owned = read view.nodes[body.children[2usize]]
    assert(mutable.text == "mut".as_bytes() && owned.text == "take".as_bytes() &&
        owned.children.len() == 1usize, "explicit match modes or empty arms changed")
}

@test
fn bootstrap_inspection_condition_chains(): Unit {
    let bytes = "fn f() { if a, b, c { 1 } else if d { 2 }; label outer: while check(), y as bool { break label outer } }".as_bytes()
    let tree = parse(bytes, 0u32)
    let success(view) = capture project(read tree, bytes) else { core.panic.panic("condition chain projection failed") }
    let body = read view.nodes[view.functions[0usize].body]
    let branch = read view.nodes[body.children[0usize]]
    let chain = read view.nodes[branch.children[0usize]]
    assert(branch.kind == 9u32 && branch.children.len() == 3usize && chain.kind == 40u32 &&
        chain.span.begin == 12u32 && chain.span.end == 19u32 && chain.children.len() == 3usize, "if chain lost its structure or span")
    let expected = "abc".as_bytes()
    for index in 0usize..3usize {
        let clause = read view.nodes[chain.children[index]]
        assert(clause.kind == 39u32 && clause.children.len() == 1usize &&
            view.nodes[clause.children[0usize]].text == expected[index..index + 1usize], "if clauses lost their wrapper or order")
    }
    let alternative = read view.nodes[branch.children[2usize]]
    assert(alternative.kind == 9u32 && view.nodes[alternative.children[0usize]].text == "d".as_bytes(),
        "single condition was incorrectly wrapped")
    let repeat = read view.nodes[body.children[1usize]]
    let loop_chain = read view.nodes[repeat.children[0usize]]
    let call = read view.nodes[loop_chain.children[0usize]]
    let cast = read view.nodes[loop_chain.children[1usize]]
    assert(repeat.kind == 13u32 && repeat.loop_label == "outer".as_bytes() && loop_chain.kind == 40u32 &&
        loop_chain.span.begin == 62u32 && loop_chain.span.end == 72u32 && loop_chain.children.len() == 2usize &&
        call.span.end == 69u32 && cast.span.begin == 71u32 && cast.span.end == 72u32, "while chain lost its label or bootstrap clause spans")
}

@test
fn bootstrap_inspection_async_await(): Unit {
    let bytes = "const skip: T = async { await a() }\nasync fn f(x: T = async { await b() }) throws E => await await c()".as_bytes()
    let tree = parse(bytes, 0u32)
    let success(view) = capture project(read tree, bytes) else { core.panic.panic("async projection failed") }
    let body = read view.nodes[view.functions[0usize].body]
    let call = read view.nodes[body.children[0usize]]
    let callee = read view.nodes[call.children[0usize]]
    let closure = read view.nodes[call.children[1usize]]
    assert(body.kind == 8u32 && body.span.begin == 87u32 && body.span.end == 102u32 &&
        call.kind == 7u32 && callee.text == "core::future::throwing_coroutine".as_bytes() &&
        callee.span.begin == 42u32 && callee.span.end == 102u32 &&
        closure.kind == 33u32 && closure.text == "coroutine".as_bytes(), "throwing async function lost its coroutine shape or spans")
    let original = read view.nodes[closure.children[0usize]]
    let waiting = read view.nodes[original.children[0usize]]
    let outer = read view.nodes[waiting.children[0usize]]
    let inner = read view.nodes[view.nodes[outer.children[0usize]].children[0usize]]
    assert(outer.text == "<await-3>".as_bytes() && inner.text == "<await-2>".as_bytes(),
        "nested awaits did not follow parsed order after the omitted constant and default")
    let repeat = read view.nodes[waiting.children[1usize]]
    let poll = read view.nodes[view.nodes[repeat.children[0usize]].children[0usize]]
    let guarded = read view.nodes[poll.children[0usize]]
    assert(repeat.kind == 14u32 && repeat.span.begin == 87u32 && repeat.span.end == 92u32 &&
        poll.kind == 20u32 && poll.text == "take".as_bytes() && poll.children.len() == 3usize &&
        guarded.kind == 36u32, "await polling tree lost its keyword span or ordered branches")
}

@test
fn bootstrap_inspection_closures(): Unit {
    let bytes = "fn f() { take fn(x: i32) => x as i64; async { await a() }; async take fn() throws E { await b() } }".as_bytes()
    let tree = parse(bytes, 0u32)
    let success(view) = capture project(read tree, bytes) else { core.panic.panic("closure projection failed") }
    let body = read view.nodes[view.functions[0usize].body]
    let plain = read view.nodes[body.children[0usize]]
    let arrow = read view.nodes[plain.children[0usize]]
    assert(plain.kind == 33u32 && plain.text.is_empty() && plain.semicolon &&
        plain.span.begin == 9u32 && plain.span.end == 29u32 &&
        arrow.kind == 8u32 && arrow.span.begin == 28u32 && arrow.span.end == 29u32, "closure arrow body includes syntax-only metadata or cast type")
    let bare = read view.nodes[body.children[1usize]]
    let bare_callee = read view.nodes[bare.children[0usize]]
    assert(bare.kind == 7u32 && bare.semicolon && bare.span.end == 57u32 &&
        bare_callee.text == "core::future::coroutine".as_bytes() &&
        bare_callee.span.begin == 38u32 && bare_callee.span.end == 43u32, "async block did not project directly to its coroutine call")
    let asynchronous = read view.nodes[body.children[2usize]]
    let wrapper = read view.nodes[asynchronous.children[0usize]]
    let call = read view.nodes[wrapper.children[0usize]]
    let callee = read view.nodes[call.children[0usize]]
    assert(asynchronous.kind == 33u32 && asynchronous.text.is_empty() &&
        wrapper.span.begin == 84u32 && wrapper.span.end == 97u32 &&
        callee.text == "core::future::throwing_coroutine".as_bytes() &&
        callee.span.begin == 59u32 && callee.span.end == 64u32, "async closure lost its outer closure or throwing body wrapper")
}

@test
fn bootstrap_inspection_recovered_statements(): Unit {
    let bytes = "fn main() {\nlet a =\n;\nlet b =\n;\n42\n}\nfn after() { 7 }".as_bytes()
    let tree = parse(bytes, 0u32)
    assert(tree.diagnostics.error_count == 2usize, "parser did not recover from both malformed statements")
    let success(view) = capture project_recovered(read tree, bytes) else { core.panic.panic("recovered statements prevented inspection") }
    let main_body = read view.nodes[view.functions[0usize].body]
    let tail = read view.nodes[main_body.children[0usize]]
    assert(main_body.children.len() == 1usize && tail.text == "42".as_bytes() &&
        tail.span.begin == 32u32 && tail.span.end == 34u32 && !tail.semicolon,
        "failed statements entered the projection or changed the surviving statement")
    assert(view.functions.len() == 2usize && view.functions[1usize].name == "after".as_bytes(),
        "statement recovery lost a later function")
}

@test
fn bootstrap_inspection_recovered_declarations(): Unit {
    let bytes = "type Broken { one: i32; two: }\nmodule broken { import dep as; import missing fn inside() { 42 } }\ncopy type Good { x: i32 }\nfn after() { 7 }".as_bytes()
    let tree = parse(bytes, 0u32)
    assert(tree.diagnostics.error_count == 3usize, "parser did not recover from the malformed field and imports")
    let success(view) = capture project_recovered(read tree, bytes) else { core.panic.panic("recovered declarations prevented inspection") }
    assert(view.products.len() == 1usize && view.products[0usize].name == "Good".as_bytes() &&
        view.products[0usize].fields[0usize].name == "x".as_bytes(), "inspection published an incomplete product or lost its successor")
    assert(view.functions.len() == 2usize && view.functions[0usize].name == "inside".as_bytes() &&
        view.functions[1usize].name == "after".as_bytes(), "declaration recovery lost a nested or later function")
}

@test
fn bootstrap_inspection_lexical_failure_tokens(): Unit {
    let bytes = "fn f() { ~ }\nfn after() {}".as_bytes()
    let tree = parse(bytes, 0u32)
    assert(tree.root.is_none() && tree.diagnostics.error_count != 0usize, "invalid token did not prevent declaration parsing")
    let success(view) = capture project_recovered(read tree, bytes) else { core.panic.panic("invalid token prevented token inspection") }
    assert(view.functions.is_empty() && view.nodes.is_empty() && view.tokens.len() == tree.tokens.len() &&
        view.tokens[8usize].kind == 2u32 && view.tokens[8usize].text == "~".as_bytes(), "lexical failure did not preserve the token stream only")
    let invalid_utf8 = [b'a', 255u8]
    let invalid = parse(invalid_utf8, 0u32)
    let success(truncated) = capture project_recovered(read invalid, invalid_utf8) else { core.panic.panic("invalid UTF-8 prevented EOF inspection") }
    assert(truncated.tokens.len() == 1usize && truncated.tokens[0usize].kind == 6u32 &&
        truncated.tokens[0usize].span.begin == 1u32 && truncated.tokens[0usize].span.end == 1u32 &&
        truncated.tokens[0usize].text.is_empty(), "invalid UTF-8 EOF token lost the invalid byte offset")
}

@test
fn bootstrap_inspection_refuses_incompatible_trees(): Unit {
    let source = "fn f() { item!() }".as_bytes()
    let valid = parse(source, 0u32)
    let failure(InspectionError.Unsupported(kind, span)) = capture project(read valid, source) else {
        core.panic.panic("macro invocation was silently projected")
    }
    assert(kind.is(NodeKind.MacroInvocation) && span.begin == 9u32 && span.end == 16u32, "unsupported macro invocation lost its location")
    let broken = "fn f() { 1 + }".as_bytes()
    let recovered = parse(broken, 0u32)
    let failure(InspectionError.InvalidTree) = capture project(read recovered, broken) else {
        core.panic.panic("recovered syntax was silently projected")
    }
}

@test
fn bootstrap_inspection_long_flat_binary_chain(): Unit {
    var source = new<u8>()
    source.extend_from_slice("fn f() { 0".as_bytes())
    for _ in 0usize..300usize { source.extend_from_slice(" + 1".as_bytes()) }
    source.extend_from_slice(" }".as_bytes())
    let bytes = source.as_slice()
    let tree = parse(bytes, 0u32)
    assert(tree.diagnostics.error_count == 0usize, "native parser rejected a flat binary chain")
    let projected = capture project(read tree, bytes)
    let success(view) = take projected else { core.panic.panic("inspection rejected a flat binary chain") }
    let body = read view.nodes[view.functions[0usize].body]
    var left = body.children[0usize]
    let outer = read view.nodes[left]
    assert(outer.span.begin == 9u32 && outer.span.end as usize == bytes.len() - 2usize, "flat chain lost its source span")
    for _ in 0usize..300usize {
        let binary = read view.nodes[left]
        let right = read view.nodes[binary.children[1usize]]
        assert(binary.kind == 6u32 && binary.text == "+".as_bytes() && right.kind == 0u32 &&
            right.text == "1".as_bytes(), "flat chain lost its left association or operands")
        left = binary.children[0usize]
    }
    assert(view.nodes[left].text == "0".as_bytes(), "flat chain lost its first operand")
}
