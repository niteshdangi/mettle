import alloc.vec.List
import core.text.Text
import nylon_syntax.parse
import super.parse_lint_policy
import super.super.lint.{ LintFact, LintFinding, LintKind, LintLevel, LintOverride, LintRule, lint_findings }
import super.super.structure.lint_structure_with_policy
import nylon_foundation.Span

fn check(read config: Text, read source: Text, cli: LintLevel?): List<LintFinding> {
    let success(policy) = take capture parse_lint_policy(config) else { panic("valid lint policy rejected") }
    var levels = List<LintOverride>()
    if let present(level) = cli { levels.push(LintOverride(none, level)) }
    policy.apply(mut levels)
    let tree = parse(source.as_bytes(), 0u32)
    assert(tree.diagnostics.error_count == 0usize, "invalid source")
    var facts = List<LintFact>()
    lint_structure_with_policy(source.as_bytes(), tree, policy, mut facts)
    lint_findings(facts.as_slice(), levels.as_slice())
}

fn expect(read findings: List<LintFinding>, level: LintLevel): Unit {
    assert(findings.len() == 1usize, "expected one finding")
    assert(findings[0usize].level as u32 == level as u32, "unexpected severity")
}

@test
fn enforces_only_project_thresholds(): Unit {
    let config = "# project limits\r\n\r\nparameter-count warn 1 deny 2\r\n"
    assert(check(config, "fn f(a:i32) {}", none).is_empty(), "warning boundary")
    expect(check(config, "fn f(a:i32,b:i32) {}", none), LintLevel.Warn)
    let source = "fn f(a:i32,b:i32,c:i32) {}"
    expect(check(config, source, none), LintLevel.Deny)
    expect(check(config, source, present(LintLevel.Warn)), LintLevel.Warn)
    assert(check("", source, none).is_empty(), "settings leaked between projects")
}

@test
fn command_line_and_attributes_override_project_severity(): Unit {
    let config = "parameter-count deny 0"
    let source = "fn f(a:i32) {}"
    expect(check(config, source, none), LintLevel.Deny)
    assert(check(config, source, present(LintLevel.Allow)).is_empty(), "group allow ignored")
    let allowed = "@allow(parameter_count)\nfn f(a:i32) {}"
    assert(check(config, allowed, present(LintLevel.Deny)).is_empty(), "local allow ignored")
}

@test
fn applies_nonstructural_rules_and_preserves_explicit_flags(): Unit {
    let success(policy) = take capture parse_lint_policy("unused-import allow") else { panic("invalid config") }
    let facts = [LintFact(LintKind.UnusedImport, Span(0u32, 0u32, 1u32), List<u8>(), none)]
    var levels = List<LintOverride>()
    policy.apply(mut levels)
    assert(lint_findings(read facts[0usize..], levels.as_slice()).is_empty(), "project allow ignored")
    var flags = List<LintOverride>()
    flags.push(LintOverride(present(LintRule.UnusedImport), LintLevel.Deny))
    policy.apply(mut flags)
    expect(lint_findings(read facts[0usize..], flags.as_slice()), LintLevel.Deny)
}

fn rejects(read text: Text, expected: usize): Unit {
    let failure(line) = take capture parse_lint_policy(text) else { panic("invalid policy accepted") }
    assert(line == expected, "wrong configuration line")
}

@test
fn rejects_invalid_rules_and_thresholds(): Unit {
    rejects("unused-import warn\nunused-import deny", 2usize)
    rejects("# comment\n\nunknown allow", 3usize)
    rejects("unused-import warn 2", 1usize)
    rejects("function-length warn 20 deny 20", 1usize)
    rejects("file-length warn 5 deny 3", 1usize)
    rejects("file-length warn -1", 1usize)
    rejects("parameter-count allow 10", 1usize)
    rejects("nesting-depth warn 5 deny 7 extra", 1usize)
    rejects("cyclomatic-complexity warn 99999999999999999999999999999", 1usize)
}
