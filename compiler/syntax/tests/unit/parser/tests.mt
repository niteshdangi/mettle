import alloc.hash_map.set_new
import alloc.vec.{ List, new }
import core.text.Text
import mettle_foundation.{ Span, Diagnostics, Phase }
import super.super.lexer.tokenize
import super.super.token.{ Token, Kind }
import super.super.characters.{ constant_text, validate_text }
import super.super.tree.{ NodeId, IndexRange, NodeKind, SyntaxNode, Parsed }
import super.{ parse, parse_assembly_arguments }

@test
fn contextual_extend_names(): Unit {
    let parsed = parse("fn extend() { 0 }\nfn call() { let extend = out; extend.extend(items) }".as_bytes(), 0u32)
    assert(parsed.diagnostics.error_count == 0usize && parsed.root.is_present(), "contextual extend names rejected")
    let declaration = parse("extend Item {}".as_bytes(), 0u32)
    assert(declaration.diagnostics.error_count == 0usize && declaration.root.is_present(), "extension declaration rejected")
    assert(declaration.nodes[declaration.nodes.len() - 2usize].kind.is(NodeKind.Extension), "extension declaration became an ordinary name")
}

@test
fn nonempty_angle_lists(): Unit {
    let parsed = parse("fn empty<>() { 0 }\nfn argument(value: List<>) { 0 }\nfn binder(value: for<> fn(): Unit) { 0 }\nfn nested(value: Outer<Inner<>>) { 0 }".as_bytes(), 0u32)
    assert(parsed.diagnostics.error_count == 4usize, "empty angle list accepted")
    for issue in parsed.diagnostics.issues.as_slice() {
        assert((issue.phase as u32) == (Phase.Parse as u32), "empty angle list has the wrong diagnostic phase")
    }
    let trailing = parse("fn accepted<T,>(value: List<T,>, callback: for<region r,> fn(): Unit) { 0 }".as_bytes(), 0u32)
    assert(trailing.diagnostics.error_count == 0usize && trailing.root.is_present(), "valid trailing comma or empty callable parameters rejected")
}

@test
fn constraint_newline_continuations(): Unit {
    let parsed = parse("fn lines<T, U>() where T: Trait,\nU: Other +\nThird { 0 }\nfn comments<T, U>() where T: Trait, /* comma\n */ U: Other + /* bound\r\n */ Third { 0 }\nfn erased(): any Trait +\nOther { 0 }".as_bytes(), 0u32)
    assert(parsed.diagnostics.error_count == 0usize && parsed.root.is_present(), "constraint continuation rejected")
    var constraints = 0usize
    var compound_bounds = 0usize
    for node in parsed.nodes.as_slice() {
        if node.kind.is(NodeKind.Constraint) { constraints += 1 }
        if node.kind.is(NodeKind.Bounds) && node.children.end - node.children.begin == 2u32 { compound_bounds += 1 }
    }
    assert(constraints == 4usize && compound_bounds == 2usize, "continued constraints lost their structure")
}

@test
fn structured_statement_syntax(): Unit {
    let parsed = parse("fn labeled() { label outer: loop { break } }\nfn tuple() { let (a, b) = (1, 2) }\nfn slice() { let [a, b] = values }\nfn variant() { let Choice.pair(value) = input else { return } }\nfn binding() { let all @ (a, b) = value }\nfn fallback() { let value = input else { return } }\nfn breaking() { loop { break label outer } }\nfn continuing() { loop { continue label outer } }".as_bytes(), 0u32)
    assert(parsed.diagnostics.error_count == 0usize && parsed.root.is_present(), "structured statements rejected")
    let malformed = parse("fn invalid() { continue 2 }".as_bytes(), 0u32)
    assert(malformed.diagnostics.error_count == 1usize, "invalid continue value accepted")
    assert((malformed.diagnostics.issues[0usize].phase as u32) == (Phase.Parse as u32), "invalid continue value became an unsupported feature")
}

@test
fn assembly_argument_structure(): Unit {
    let bytes = "asm!(\"nop\", first = in(reg) call(1, 2), tied = inout(\"rax\") x, split = inlateout(reg) y => target, lateout(reg) _, amount = const 4 + 2, sym value, options(nomem,), clobber_abi(\"C\",),)".as_bytes()
    let parsed = parse_assembly_arguments(bytes, Span(7u32, 4u32, bytes.len() as u32), false)
    assert(parsed.diagnostics.error_count == 0usize, "assembly arguments rejected")
    let present(id) = parsed.root else { core.panic.panic("assembly root missing") }
    let root = parsed.nodes[id.index as usize]
    assert(root.kind.is(NodeKind.Assembly) && root.span.source == 7u32 && root.span.begin == 4u32 && root.span.end == bytes.len() as u32, "assembly source span changed")
    let start = root.children.begin as usize
    let tied = parsed.nodes[parsed.children[start + 2].index as usize]
    let split = parsed.nodes[parsed.children[start + 3].index as usize]
    let late = parsed.nodes[parsed.children[start + 4].index as usize]
    let discarded = parsed.nodes[parsed.children[late.children.end as usize - 1].index as usize]
    assert(tied.kind.is(NodeKind.AssemblyOperand) && tied.children.end - tied.children.begin == 3u32, "same-place inout has a separate output")
    assert(split.kind.is(NodeKind.AssemblyOperand) && split.children.end - split.children.begin == 4u32, "split inout lost its output")
    assert(discarded.kind.is(NodeKind.AssemblyDiscard), "discard output lost")
}

@test
fn assembly_argument_diagnostics(): Unit {
    for (source, phase, at, message) in [
        ("asm!(\"nop\", strange(reg) 0)", Phase.Parse, 19u32, "unknown assembly operand mode"),
        ("asm!(in(reg) 1, \"nop\")", Phase.Parse, 16u32, "assembly templates must precede operands"),
        ("asm!(options(raw, `raw`))", Phase.Parse, 23u32, "duplicate assembly option or clobber ABI"),
        ("asm!(clobber_abi(\"C\", \"\\x43\"))", Phase.Parse, 28u32, "duplicate assembly option or clobber ABI"),
        ("asm!(\"\\q\")", Phase.Lex, 5u32, "unsupported constant text escape"),
        ("asm!(\"nop\", value =)", Phase.Parse, 19u32, "expected an assembly operand mode"),
    ] {
        let bytes = source.as_bytes()
        let parsed = parse_assembly_arguments(bytes, Span(7u32, 4u32, bytes.len() as u32), false)
        assert(parsed.diagnostics.error_count == 1usize && !parsed.root.is_present() && parsed.nodes.is_empty(), "invalid assembly produced syntax")
        let issue = parsed.diagnostics.issues[0usize]
        assert((issue.phase as u32) == (phase as u32) && issue.span.source == 7u32 && issue.span.begin == at && issue.message == message, "wrong assembly diagnostic")
    }
    let ordinary = parse("macro asm {}; fn inspect() { asm!{ not assembly grammar } }".as_bytes(), 0u32)
    assert(ordinary.diagnostics.error_count == 0usize, "ordinary macro was parsed as assembly")
}
