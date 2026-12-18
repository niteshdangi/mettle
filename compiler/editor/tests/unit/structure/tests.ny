import alloc.vec.List
import nylon_syntax.parse
import super.lint_structure
import super.super.lint.{ LintFact, LintFinding, LintLevel, LintOverride, LintRule, lint_findings, lint_rule }

fn findings_for(read bytes: [u8], read levels: [LintOverride]): List<LintFinding> {
    let tree = parse(bytes, 7u32)
    assert(tree.diagnostics.error_count == 0usize, "invalid lint test source")
    let present(_) = tree.root else { panic("missing lint test syntax") }
    var facts = List<LintFact>()
    lint_structure(bytes, tree, mut facts)
    lint_findings(facts.as_slice(), levels)
}

fn expect_level(read findings: [LintFinding], rule: LintRule, level: LintLevel): Unit {
    assert(findings.len() == 1, "expected one structural finding")
    let finding = read findings[0usize]
    assert(finding.rule as u32 == rule as u32, "wrong structural rule")
    assert(finding.level as u32 == level as u32, "wrong structural severity")
    assert(finding.span.source == 7u32, "wrong source")
    let present(parsed) = lint_rule(rule.name().as_bytes()) else { panic("unknown lint rule") }
    assert(parsed as u32 == rule as u32, "rule name failed to round trip")
}

@test
fn counts_physical_lines_once(): Unit {
    let levels = List<LintOverride>()
    var file = List<u8>()
    for _ in 0usize..500usize { file.extend_from_slice("// line\r\n".as_bytes()) }
    assert(findings_for(file.as_slice(), levels.as_slice()).is_empty(), "extra trailing line")
    file.push(b'\n')
    let warning = findings_for(file.as_slice(), levels.as_slice())
    expect_level(warning.as_slice(), LintRule.FileLength, LintLevel.Warn)
    for _ in 501usize..801usize { file.push(b'\n') }
    let denied = findings_for(file.as_slice(), levels.as_slice())
    expect_level(denied.as_slice(), LintRule.FileLength, LintLevel.Deny)
}

@test
fn checks_function_extent_and_overrides(): Unit {
    let levels = List<LintOverride>()
    var code = List<u8>()
    code.extend_from_slice("fn f() {\n".as_bytes())
    for _ in 0usize..99usize { code.push(b'\n') }
    code.push(b'}')
    let findings = findings_for(code.as_slice(), levels.as_slice())
    expect_level(findings.as_slice(), LintRule.FunctionLength, LintLevel.Deny)
    let warn = [LintOverride(present(LintRule.FunctionLength), LintLevel.Warn)]
    let downgraded = findings_for(code.as_slice(), warn)
    expect_level(downgraded.as_slice(), LintRule.FunctionLength, LintLevel.Warn)
}

@test
fn checks_explicit_parameters_and_local_allow(): Unit {
    let source = "fn f(a:i32,b:i32,c:i32,d:i32,e:i32,f:i32,g:i32) {}"
    let levels = List<LintOverride>()
    let warning = findings_for(source.as_bytes(), levels.as_slice())
    expect_level(warning.as_slice(), LintRule.ParameterCount, LintLevel.Warn)
    var allowed = List<u8>()
    allowed.extend_from_slice("@allow(parameter_count)\n".as_bytes())
    allowed.extend_from_slice(source.as_bytes())
    let deny = [LintOverride(none, LintLevel.Deny)]
    assert(findings_for(allowed.as_slice(), deny).is_empty(), "local allow lost to global deny")
}

@test
fn counts_nested_controls_but_not_chained_alternatives(): Unit {
    let levels = List<LintOverride>()
    let nested = "fn f(){ loop { loop { loop { loop { loop {} } } } } }"
    let result = findings_for(nested.as_bytes(), levels.as_slice())
    expect_level(result.as_slice(), LintRule.NestingDepth, LintLevel.Warn)
    let chain = "fn f(){ if true {} else if true {} else if true {} else if true {} else if true {} }"
    assert(findings_for(chain.as_bytes(), levels.as_slice()).is_empty(), "else-if increased depth")
}

@test
fn counts_short_circuit_paths_and_isolates_closures(): Unit {
    let levels = List<LintOverride>()
    var code = List<u8>()
    code.extend_from_slice("fn f(){ let action = fn() { if true {} }\n".as_bytes())
    for _ in 0usize..14usize { code.extend_from_slice("if true {}\n".as_bytes()) }
    code.push(b'}')
    assert(findings_for(code.as_slice(), levels.as_slice()).is_empty(), "closure counted in caller")
    let _ = code.pop()
    code.extend_from_slice("true && false }".as_bytes())
    let result = findings_for(code.as_slice(), levels.as_slice())
    expect_level(result.as_slice(), LintRule.CyclomaticComplexity, LintLevel.Warn)
}

@test
fn match_arms_and_guards_count_without_counting_comments(): Unit {
    let levels = List<LintOverride>()
    var code = List<u8>()
    code.extend_from_slice("fn f(x: i32) { // if while && ||\n".as_bytes())
    for _ in 0usize..12usize { code.extend_from_slice("if true {}\n".as_bytes()) }
    code.extend_from_slice("match x { 1 if true => 1, 2 => 2, _ => 3 } }".as_bytes())
    let result = findings_for(code.as_slice(), levels.as_slice())
    expect_level(result.as_slice(), LintRule.CyclomaticComplexity, LintLevel.Warn)
    assert(result[0usize].message.as_slice() == "cyclomatic-complexity is 16, exceeding the limit of 15".as_bytes(),
        "match should contribute two alternatives and one guard")
}
