import alloc.hash_map.Map
import alloc.string.String
import alloc.vec.List
import core.text.{ Text, from_utf8 }
import mettle_foundation.{ Span, SOURCE_BYTES }
import super.super.token.{ Kind, Token }
import super.super.tree.{ NodeId, NodeKind, SyntaxNode, Parsed }
import super.super.parser.{ is_identifier, is_type_fragment, parse }
import super.{ Edit, Expansion, ExpansionFault, Origin, apply, at, child, expand_invocation, literal, matcher, spelling }

@test
fn repeated_extension_items(): Unit {
    let cases = [
        ("macro r { ($($t:ident),*) => { $( extend $t implements TryFrom<char> {\ntype Error = TryFromCharError\nstatic fn try_from(take value: char): Outcome<$t, TryFromCharError> {\nmatch (value as u32).checked_cast<$t>() { present(converted) => success(converted), none => failure(TryFromCharError()) }\n}\n} )* }; }\nr!(u8, u16, usize)", 3usize),
        ("macro r { ($($n:ident => $f:literal),*) => { extend<$($n: Clone),*> ($($n,)*) implements Clone {\nfn clone(): ($($n,)*) { ($($n.(Clone).clone(self.$f),)*) }\n} }; }\nr!(A => 0, B => 1)", 1usize),
        ("macro r { ($t:ident, $tr:ident, $m:ident, $op:tt) => { extend $t implements $tr<$t> {\ntype Output = $t\nfn $m(read rhs: $t): $t { self $op rhs }\n} }; }\nr!(f32, Add, add, +)", 1usize),
        ("macro r { ($t:ident; $($s:ident),*) => { $( extend $t implements From<$s> {\nstatic fn from(take value: $s): $t { value as $t }\n} )* }; }\nr!(u16; u8, bool)", 2usize)
    ]
    for (source, expected) in cases {
        let bytes = source.as_bytes()
        let parsed = parse(bytes, 0u32)
        let root_id = parsed.root
        let root = parsed.nodes[root_id.or_panic().index as usize]
        assert(parsed.diagnostics.error_count == 0usize, "item macro fixture did not parse")
        let declaration = child(parsed, root, 0u32)
        let call = child(parsed, root, 1u32)
        var detail = alloc.string.new()
        let edit = (take capture expand_invocation(bytes, parsed, declaration, bytes, parsed, call, mut detail)).or_panic()
        var result = Expansion(List<u8>(), List<Origin>(), List<u32>())
        (capture result.write_edit(edit)).or_panic()
        let expanded = parse(result.bytes.as_slice(), 0u32)
        let expanded_root = expanded.root
        let items = expanded.nodes[expanded_root.or_panic().index as usize].children
        assert(expanded.diagnostics.error_count == 0usize && (items.end - items.begin) as usize == expected,
            "macro emitted the wrong number of extension items")
    }
}

@test
fn generated_item_calls(): Unit {
    let bytes = b"macro leaf { ($name:ident) => { fn $name(): i32 { 21 } }; }\nmacro outer { ($name:ident) => { leaf!($name); extend u32 {} }; }\nouter!(answer)"
    let parsed = parse(bytes, 0u32)
    let root_id = parsed.root
    let root = parsed.nodes[root_id.or_panic().index as usize]
    var locals = Map<List<u8>, NodeId>()
    let leaf = parsed.children[root.children.begin as usize]
    let _ = locals.insert(b"leaf".to_vec(), leaf)
    let invocation = child(parsed, root, 2u32)
    var detail = alloc.string.new()
    let edit = (take capture expand_invocation(bytes, parsed, child(parsed, root, 1u32), bytes, parsed, invocation, mut detail, locals)).or_panic()
    var result = Expansion(List<u8>(), List<Origin>(), List<u32>())
    (capture result.write_edit(edit)).or_panic()
    let expanded = parse(result.bytes.as_slice(), 0u32)
    let expanded_root = expanded.root
    let file = expanded.nodes[expanded_root.or_panic().index as usize]
    assert(expanded.diagnostics.error_count == 0usize && file.children.end - file.children.begin == 2u32,
        "nested call did not preserve the surrounding item")
    let function = child(expanded, file, 0u32)
    let extension_item = child(expanded, file, 1u32)
    assert(function.kind.is(NodeKind.Function) && extension_item.kind.is(NodeKind.Extension),
        "nested call emitted items out of order")
    var saw_capture = false
    var saw_definition = false
    for origin in result.origins.as_slice() {
        let text = spelling(bytes, origin.spelling)
        if text == b"answer" {
            saw_capture = origin.spelling.begin > invocation.span.begin
        } else if text == b"21" {
            saw_definition = origin.spelling.begin < child(parsed, root, 1u32).span.begin
        }
    }
    assert(saw_capture && saw_definition, "nested call lost its capture or definition origin")
}

@test
fn repeated_type_capture(): Unit {
    let bytes = b"macro r { ($($t:ty => $field:literal),*) => { extend ($($t,)*) {\nstatic fn fields(take value: ($($t,)*)): [u8; 2] { [$(value.$field,)*] }\n} }; }\nr!(i16 => 0, (i32, i32) => 1)\nr!(i16 + i32 => 0)"
    let tree = parse(bytes, 7u32)
    let root_id = tree.root
    let root = tree.nodes[root_id.or_panic().index as usize]
    let declaration = child(tree, root, 0u32)
    let invocation = child(tree, root, 1u32)
    var detail = alloc.string.new()
    let success(edit) = take capture expand_invocation(bytes, tree, declaration, bytes, tree, invocation, mut detail) else {
        core.panic.panic("valid type capture did not expand")
    }
    var expansion = Expansion(List<u8>(), List<Origin>(), List<u32>())
    (capture expansion.write_edit(edit)).or_panic()
    let parsed = parse(expansion.bytes.as_slice(), 7u32)
    assert(parsed.diagnostics.error_count == 0usize, "captured type did not reparse")
    var copies = 0usize
    for origin in expansion.origins.as_slice() {
        if spelling(bytes, origin.spelling) == b"(i32, i32)" {
            let site = origin.invocation.or_panic()
            assert(site.source == 7u32 && site.begin == invocation.span.begin && origin.spelling.begin > site.begin,
                "type capture lost its spelling or invocation span")
            copies += 1usize
        }
    }
    assert(copies == 2usize, "repeated type capture did not preserve both substitutions")
    let invalid = child(tree, root, 2u32)
    let failure(error) = take capture expand_invocation(bytes, tree, declaration, bytes, tree, invalid, mut detail) else {
        core.panic.panic("non-type fragment matched ty")
    }
    let ExpansionFault.NoMatch = error.fault else { core.panic.panic("non-type fragment reported the wrong failure") }
    assert(error.span.begin == invalid.span.begin, "failed type match lost its invocation span")
}

@test
fn repetition_matcher_suffix(): Unit {
    let bytes = b"macro r { ($name:ident: $($prefix:literal,)* ; $last:literal) => { fn $name(): i32 { $($prefix +)* $last } }; }\nr!(zero: ; 7)\nr!(many: 1, 2, 3, ; 9)\nr!(missing: 1, 2,)\nr!(wrong: 1, 2, : 9)\nr!(incomplete: 1, 2, ;)\nr!(missing_comma: 1 ; 9)"
    let parsed = parse(bytes, 7u32)
    let root_id = parsed.root
    let root = parsed.nodes[root_id.or_panic().index as usize]
    assert(parsed.diagnostics.error_count == 0usize, "suffix matcher fixture did not parse")
    let declaration = child(parsed, root, 0u32)
    let expected = ["zero7", "many1239"]
    var detail = alloc.string.new()
    for index in 1u32..7u32 {
        let invocation = child(parsed, root, index)
        let attempt = take capture expand_invocation(bytes, parsed, declaration, bytes, parsed, invocation, mut detail)
        if index <= 2u32 {
            let success(edit) = take attempt else { core.panic.panic("valid matcher suffix did not expand") }
            var result = Expansion(List<u8>(), List<Origin>(), List<u32>())
            (capture result.write_edit(edit)).or_panic()
            let expanded = parse(result.bytes.as_slice(), 7u32)
            assert(expanded.diagnostics.error_count == 0usize, "matcher suffix output did not reparse")
            var captured = List<u8>()
            for origin in result.origins.as_slice() {
                if origin.spelling.end > origin.spelling.begin && origin.spelling.begin >= invocation.span.begin {
                    let site = origin.invocation.or_panic()
                    assert(origin.spelling.source == 7u32 && site.source == 7u32 &&
                        site.begin == invocation.span.begin && site.end == invocation.span.end,
                        "suffix or repeated capture lost its origin")
                    captured.extend_from_slice(spelling(bytes, origin.spelling))
                }
            }
            assert(captured.as_slice() == expected[(index - 1u32) as usize].as_bytes(),
                "prefix, repeated, and suffix captures were not substituted in order")
        } else {
            let failure(error) = take attempt else { core.panic.panic("invalid matcher suffix expanded") }
            let ExpansionFault.NoMatch = error.fault else { core.panic.panic("invalid suffix reported the wrong failure") }
            assert(error.span.source == 7u32 && error.span.begin == invocation.span.begin &&
                error.span.end == invocation.span.end, "invalid suffix lost its invocation span")
        }
    }
}

@test
fn generated_item_forwarding(): Unit {
    let cases = [
        ("", "self.$operation(rhs)", true),
        ("", "let apply = 1; $operation", false),
        ("<Convert>", "self.$operation(rhs)", false)
    ]
    for (parameters, body, accepts) in cases {
        var source = alloc.string.new()
        source.push_str("macro inner { ($trait:ident, $method:ident, $operation:ident, $t:ident) => { extend")
        source.push_str(parameters)
        source.push_str(" $t implements $trait<$t> { fn $method(read rhs: $t): i32 { ")
        source.push_str(body)
        source.push_str(" } } }; }\nmacro relay { ($trait:ident, $method:ident, $operation:ident, $t:ident) => { inner!($trait, $method, $operation, $t) }; }\nmacro outer { ($t:ident) => { relay!(Convert, convert, apply, $t) }; }\nouter!(Num)")
        let bytes = source.as_bytes()
        let parsed = parse(bytes, 7u32)
        let root_id = parsed.root
        let root = parsed.nodes[root_id.or_panic().index as usize]
        assert(parsed.diagnostics.error_count == 0usize, "forwarding fixture did not parse")
        var locals = Map<List<u8>, NodeId>()
        let inner = parsed.children[root.children.begin as usize]
        let relay = parsed.children[root.children.begin as usize + 1usize]
        let _ = locals.insert(b"inner".to_vec(), inner)
        let _ = locals.insert(b"relay".to_vec(), relay)
        let outer = child(parsed, root, 2u32)
        let call = child(parsed, root, 3u32)
        var detail = alloc.string.new()
        let result = take capture expand_invocation(bytes, parsed, outer, bytes, parsed, call, mut detail, locals)
        if !accepts {
            let failure(error) = take result else { core.panic.panic("forwarded identifier bypassed lexical hygiene") }
            let ExpansionFault.Hygiene = error.fault else { core.panic.panic("wrong forwarded identifier failure") }
            continue
        }
        let success(edit) = take result else { core.panic.panic("forwarded interface/member identifiers failed") }
        var expanded = Expansion(List<u8>(), List<Origin>(), List<u32>())
        (capture expanded.write_edit(edit)).or_panic()
        var forwarded = 0usize
        var captured = 0usize
        for origin in expanded.origins.as_slice() {
            let text = spelling(bytes, origin.spelling)
            if text == b"Convert" || text == b"convert" || text == b"apply" {
                let site = origin.invocation.or_panic()
                assert(origin.spelling.source == 7u32 && origin.spelling.begin >= outer.span.begin &&
                    origin.spelling.end <= outer.span.end && site.begin == call.span.begin && site.end == call.span.end,
                    "forwarded identifier lost its authored spelling or root invocation")
                forwarded += 1usize
            } else if text == b"Num" {
                assert(origin.spelling.source == 7u32 && origin.spelling.begin >= call.span.begin &&
                    origin.spelling.end <= call.span.end, "ordinary capture lost its caller origin")
                captured += 1usize
            }
        }
        assert(forwarded == 3usize && captured == 3usize, "forwarded output lost identifiers")
    }
}

@test
fn generated_item_integer_constants(): Unit {
    let cases = [
        ("macro r { ($t:ident) => { extend $t implements Width { const LEN: u32 = $t.BITS } }; }\nr!(u32)", true),
        ("macro r { ($t:ident) => { extend $t implements Width { const LEN: u32 = { let u32 = 0u32; $t.BITS } } }; }\nr!(u32)", false),
        ("macro r { ($t:ident) => { extend $t implements Width { const LEN: u32 = $t.other } }; }\nr!(u32)", false),
        ("macro r { ($t:ident) => { extend $t implements Width { const LEN: Amount = $t.BITS } }; }\nr!(Amount)", false)
    ]
    for (source, accepts) in cases {
        let bytes = source.as_bytes()
        let parsed = parse(bytes, 7u32)
        let root_id = parsed.root
        let root = parsed.nodes[root_id.or_panic().index as usize]
        assert(parsed.diagnostics.error_count == 0usize, "integer constant fixture did not parse")
        let call = child(parsed, root, 1u32)
        var detail = alloc.string.new()
        let result = take capture expand_invocation(bytes, parsed, child(parsed, root, 0u32), bytes, parsed, call, mut detail)
        if !accepts {
            let failure(error) = take result else { core.panic.panic("non-primitive or shadowed receiver passed hygiene") }
            let ExpansionFault.Hygiene = error.fault else { core.panic.panic("wrong receiver diagnostic") }
            continue
        }
        let success(edit) = take result else { core.panic.panic("primitive integer receiver failed hygiene") }
        var output = Expansion(List<u8>(), List<Origin>(), List<u32>())
        (capture output.write_edit(edit)).or_panic()
        var captured = 0usize
        for origin in output.origins.as_slice() {
            if origin.spelling.begin >= call.span.begin && spelling(bytes, origin.spelling) == b"u32" {
                let site = origin.invocation.or_panic()
                assert(origin.spelling.source == 7u32 && site.begin == call.span.begin && site.end == call.span.end,
                    "primitive receiver lost its capture or invocation origin")
                captured += 1usize
            }
        }
        assert(captured == 2usize, "type and constant receiver must both use the capture")
    }
}

@test
fn generated_item_projection_subject(): Unit {
    let bytes = b"macro r { ($t:ident) => { extend $t { static fn projected(): u32 { $t.(Convert<u16>).get() } } }; }\nmacro bad { ($t:ident) => { extend $t { static fn projected(): u32 { let u32 = 0u32; $t.(Convert<u16>).get() } } }; }\nmacro fixed { ($t:ident) => { extend $t { static fn projected(): $t { u32.(Convert<u16>).get() } } }; }\nr!(u32)\nbad!(u32)\nfixed!(u32)"
    let parsed = parse(bytes, 7u32)
    let root_id = parsed.root
    let root = parsed.nodes[root_id.or_panic().index as usize]
    assert(parsed.diagnostics.error_count == 0usize, "projection fixture did not parse")
    let invocation = child(parsed, root, 3u32)
    var detail = alloc.string.new()
    let success(edit) = take capture expand_invocation(bytes, parsed, child(parsed, root, 0u32), bytes, parsed,
        invocation, mut detail) else { core.panic.panic("projection subject conflicted with a fixed type reference") }
    var output = Expansion(List<u8>(), List<Origin>(), List<u32>())
    (capture output.write_edit(edit)).or_panic()
    let expanded = parse(output.bytes.as_slice(), 7u32)
    assert(expanded.diagnostics.error_count == 0usize, "projected call did not reparse")
    var found = false
    for node in expanded.nodes.as_slice() {
        if !node.kind.is(NodeKind.Projection) { continue }
        let subject = child(expanded, node, 0u32)
        for origin in output.origins.as_slice() {
            if origin.start != subject.span.begin as usize { continue }
            let site = origin.invocation.or_panic()
            assert(spelling(bytes, origin.spelling) == b"u32" && origin.spelling.source == 7u32 &&
                origin.spelling.begin >= invocation.span.begin && origin.spelling.end <= invocation.span.end &&
                site.begin == invocation.span.begin && site.end == invocation.span.end,
                "projection subject lost its capture or invocation origin")
            found = true
        }
    }
    assert(found, "projected call lost its captured subject")
    for index in 1u32..3u32 {
        let invalid = child(parsed, root, index + 3u32)
        let failure(error) = take capture expand_invocation(bytes, parsed, child(parsed, root, index), bytes, parsed,
            invalid, mut detail) else { core.panic.panic("projection admitted a same-spelling lexical value") }
        let ExpansionFault.Hygiene = error.fault else { core.panic.panic("wrong lexical conflict diagnostic") }
    }
}

@test
fn generated_item_name_roles(): Unit {
    let cases = [
        ("macro leaf { ($t:ident) => {\nextend $t { fn convert(value: u32): $t { $t.from_be(value) } }\n}; }\nmacro outer { ($t:ident) => { leaf!($t) }; }\nouter!(u32)", true),
        ("macro leaf { ($t:ident) => {\nextend $t { fn convert(): $t { let u32 = 0u32; $t.from_be(u32) } }\n}; }\nmacro outer { ($t:ident) => { leaf!($t) }; }\nouter!(u32)", false)
    ]
    for (source, accepts) in cases {
        let bytes = source.as_bytes()
        let parsed = parse(bytes, 0u32)
        let root_id = parsed.root
        let root = parsed.nodes[root_id.or_panic().index as usize]
        var locals = Map<List<u8>, NodeId>()
        let leaf = parsed.children[root.children.begin as usize]
        let _ = locals.insert(b"leaf".to_vec(), leaf)
        var detail = alloc.string.new()
        let result = take capture expand_invocation(bytes, parsed, child(parsed, root, 1u32),
            bytes, parsed, child(parsed, root, 2u32), mut detail, locals)
        if accepts {
            assert(result.is_success(), "non-binding type and receiver uses collided")
        } else {
            match read result {
                failure(error) => {
                    if let ExpansionFault.Hygiene = error.fault { continue }
                },
                success(_) => {}
            }

            assert(false, "value binding conflict was not rejected by the hygiene guard")
        }
    }
}

@test
fn generated_item_recursion(): Unit {
    let cases = [
        ("macro step { (start, $name:ident) => { step!(finish, $name) }; (finish, $name:ident) => { fn $name(): i32 { 42 } }; }\nstep!(start, answer)", true),
        ("macro step { () => { other!() }; }\nmacro other { () => { step!() }; }\nstep!()", false)
    ]
    for (source, terminates) in cases {
        let bytes = source.as_bytes()
        let parsed = parse(bytes, 0u32)
        let root_id = parsed.root
        let root = parsed.nodes[root_id.or_panic().index as usize]
        var locals = Map<List<u8>, NodeId>()
        let step = parsed.children[root.children.begin as usize]
        let _ = locals.insert(b"step".to_vec(), step)
        if !terminates {
            let other = parsed.children[root.children.begin as usize + 1usize]
            let _ = locals.insert(b"other".to_vec(), other)
        }
        let invocation = child(parsed, root, if terminates { 1u32 } else { 2u32 })
        let declaration = child(parsed, root, 0u32)
        var detail = alloc.string.new()
        let result = take capture expand_invocation(bytes, parsed, declaration, bytes, parsed, invocation, mut detail, locals)
        if terminates {
            var edits = List<Edit>()
            edits.push(result.or_panic())
            let expanded = (take capture apply(bytes, take edits)).or_panic()
            let output = expanded.or_panic()
            let generated = parse(output.bytes.as_slice(), 0u32)
            let generated_root = generated.root
            let file = generated.nodes[generated_root.or_panic().index as usize]
            assert(generated.diagnostics.error_count == 0usize && child(generated, file, 1u32).kind.is(NodeKind.Function),
                "changing recursive arguments did not emit a function")
        } else {
            match read result {
                failure(error) => {
                    if let ExpansionFault.Recursion = error.fault {
                        assert(error.span.begin == invocation.span.begin, "recursion diagnostic is not at the root invocation")
                        var expected = alloc.string.new()
                        expected.push_str("macro recursion limit of 256 exceeded while expanding 'step!'; expansion path: step!")
                        for _ in 0usize..127usize { expected.push_str(" -> other! -> step!") }
                        expected.push_str(" -> other!")
                        assert(detail.as_text() == expected.as_text(), "incorrect recursion depth or path")
                        continue
                    }
                },
                success(_) => {}
            }
            assert(false, "nonterminating expansion did not hit the recursion limit")
        }
    }
}
