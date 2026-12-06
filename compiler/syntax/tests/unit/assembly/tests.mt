import mettle_foundation.Span
import super.super.parser.parse_assembly_arguments
import super.super.token.Kind
import super.super.tree.{ NodeKind, Parsed, SyntaxNode }
import super.{ arguments, candidate }

@test
fn assembly_selection_and_argument_context(): Unit {
    let bytes = b"async fn f() { other.arch.asm!(\"nop\", in(reg) await work()); core.arch.`asm`!(\"nop\"); target().asm!(\"nop\") }\nother.global_asm!(\"nop\")\ncore.arch.global_asm![\"nop\"]"
    let tree = super.super.parser.parse(bytes, 7u32)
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
