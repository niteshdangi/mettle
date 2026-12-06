import alloc.vec.{ List, with_capacity }
import core.text.Text
import mettle_foundation.Span
import mettle_syntax.{ Kind, NodeId, NodeKind, Parsed }
import super.{ LintFact, LintKind, LintLevel, LintOverride, LintRule, lint_attribute_level, lint_findings }

@test
fn applies_lint_levels_without_reordering_findings(): Unit {
    let source = "@deny(warnings)\n@allow(unused_binding)\nfn f() {}\n"
    let tree = mettle_syntax.parse(source.as_bytes(), 3u32)
    let present(id) = tree.root else { panic("lint test input was not parsed") }
    let root = tree.nodes[id.index as usize]
    let function = tree.children[root.children.begin as usize]
    let override = lint_attribute_level(source.as_bytes(), tree, function, LintRule.UnusedBinding)
    let facts = [
        LintFact(LintKind.UnusedOutcome, Span(3u32, 60u32, 61u32), List<u8>(), none),
        LintFact(LintKind.UnusedBinding, Span(3u32, 45u32, 46u32), List<u8>(), override),
        LintFact(LintKind.ImplicitExclusive, Span(3u32, 52u32, 53u32), List<u8>(), none)
    ]
    let levels = [LintOverride(present(LintRule.ImplicitArgumentAccess), LintLevel.Warn),
        LintOverride(none, LintLevel.Deny)]
    let findings = lint_findings(read facts[0usize..], levels)
    assert(findings.len() == 2, "function-local allow did not suppress the lint")
    assert(findings[0usize].span.begin == 52u32 && (findings[0usize].level as u32) == (LintLevel.Warn as u32),
        "explicit level lost to global warnings or findings were unsorted")
    assert(findings[1usize].span.begin == 60u32 && (findings[1usize].level as u32) == (LintLevel.Deny as u32),
        "global deny did not apply to the remaining rule")
}
