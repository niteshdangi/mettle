import mettle_foundation.Span
import super.parser.parse_assembly_arguments
import super.token.Kind
import super.tree.{ NodeKind, Parsed, SyntaxNode }

pub copy type AssemblyCall {
    pub span: Span
    pub arguments: Span
    pub attributed: bool
}

fn child(read tree: Parsed, node: SyntaxNode, index: u32): SyntaxNode {
    tree.nodes[tree.children[(node.children.begin + index) as usize].index as usize]
}

fn spelling(read bytes: [u8], span: Span, unquote: bool): read [u8] from bytes {
    let trim = if unquote { 1usize } else { 0usize }
    read bytes[span.begin as usize + trim..span.end as usize - trim]
}

pub fn candidate(read bytes: [u8], read tree: Parsed, node: SyntaxNode): AssemblyCall? {
    let count = node.children.end - node.children.begin
    if !node.kind.is(NodeKind.MacroInvocation) || count < 2u32 { return none }
    let arguments = child(tree, node, count - 1u32)
    if !arguments.kind.is(NodeKind.TokenTree) { return none }
    var first = child(tree, node, 0u32)
    var attributed = false
    if node.operation.is_present() {
        if count != 2u32 { return none }
        let dotted = first.kind.is(NodeKind.Field)
        let last = if dotted { child(tree, first, 1u32) } else { first }
        var base = first
        while base.kind.is(NodeKind.Field) { base = child(tree, base, 0u32) }
        if !base.kind.is(NodeKind.Name) || !last.kind.is(NodeKind.Name) { return none }
        let quoted = tree.tokens[last.tokens.begin as usize].kind.is(Kind.QuotedWord)
        let name = spelling(bytes, last.span, !dotted && quoted)
        if name != b"asm" && name != b"naked_asm" && name != b"global_asm" { return none }
    } else {
        var index = 0u32
        while first.kind.is(NodeKind.Attribute) || first.kind.is(NodeKind.Visibility) {
            if first.kind.is(NodeKind.Attribute) { attributed = true }
            index += 1u32
            first = child(tree, node, index)
        }
        if !first.kind.is(NodeKind.Name) { return none }
        let path_count = count - 1u32 - index
        let name = spelling(bytes, first.span, false)
        if !(path_count == 1u32 && name == b"global_asm") &&
            !(path_count == 3u32 && name == b"core" &&
                spelling(bytes, child(tree, node, index + 1u32).span, false) == b"arch" &&
                spelling(bytes, child(tree, node, index + 2u32).span, false) == b"global_asm") {
            return none
        }
    }
    present(AssemblyCall(Span(node.span.source, first.span.begin, arguments.span.end), arguments.span, attributed))
}

pub fn arguments(read bytes: [u8], read tree: Parsed, call: AssemblyCall): Parsed {
    var asynchronous = false
    for node in tree.nodes.as_slice() {
        if node.span.begin > call.span.begin || node.span.end < call.span.end { continue }
        if node.kind.is(NodeKind.Closure) {
            asynchronous = spelling(bytes, tree.tokens[node.tokens.begin as usize].span, false) == b"async"
            break
        }
        if node.kind.is(NodeKind.Function) || node.kind.is(NodeKind.Constructor) {
            let body = child(tree, node, node.children.end - node.children.begin - 1u32)
            if !body.kind.is(NodeKind.Block) || body.span.begin > call.span.begin { continue }
            for index in node.children.begin..node.children.end {
                let part = tree.nodes[tree.children[index as usize].index as usize]
                if part.kind.is(NodeKind.Modifier) &&
                    spelling(bytes, tree.tokens[part.tokens.begin as usize].span, false) == b"async" {
                    asynchronous = true
                    break
                }
            }
            break
        }
    }
    parse_assembly_arguments(bytes, call.arguments, asynchronous)
}

@test
fn assembly_selection_and_argument_context(): Unit {
    let bytes = b"async fn f() { other.arch.asm!(\"nop\", in(reg) await work()); core.arch.`asm`!(\"nop\"); target().asm!(\"nop\") }\nother.global_asm!(\"nop\")\ncore.arch.global_asm![\"nop\"]"
    let tree = super.parser.parse(bytes, 7u32)
    assert(tree.diagnostics.error_count == 0usize, "opaque invocations failed to parse")
    var recognized = 0usize
    for node in tree.nodes.as_slice() {
        let present(call) = candidate(bytes, tree, node) else { continue }
        let parsed = arguments(bytes, tree, call)
        if recognized == 0usize {
            let root = parsed.root
            let item = parsed.nodes[root.or_panic().index as usize]
            assert(call.span.source == 7u32 && item.span.begin == call.arguments.begin && item.span.end == call.span.end,
                "qualified assembly lost its async context or source span")
        } else {
            let issue = parsed.diagnostics.issues[0usize]
            assert(issue.span.source == 7u32 && issue.span.begin == call.arguments.begin && issue.message == "expected '('",
                "invalid delimiter lost its parser diagnostic")
        }
        recognized += 1usize
    }
    assert(recognized == 2usize, "qualified builtin paths were misclassified")
}
