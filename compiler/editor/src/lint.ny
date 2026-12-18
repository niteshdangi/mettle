import alloc.vec.{ List, with_capacity }
import core.text.Text
import nylon_foundation.Span
import nylon_syntax.{ Kind, NodeId, NodeKind, Parsed }

pub copy enum LintRule {
    UnusedBinding, UnusedMutability, UnusedImport, UnreachableCode, UnusedOutcome, ImplicitArgumentAccess,
    FileLength, FunctionLength, NestingDepth, ParameterCount, CyclomaticComplexity
}
pub copy enum LintLevel { Allow, Warn, Deny }
pub copy type LintOverride { pub rule: LintRule?; pub level: LintLevel }
pub copy enum LintKind {
    UnusedBinding, UnusedMutability, UnusedImport, UnusedGlob, UnreachableCode,
    UnusedOutcome, ImplicitExclusive, ImplicitConsume, Structural(LintRule, bool)
}
pub type LintFact {
    pub kind: LintKind
    pub span: Span
    pub name: List<u8>
    pub local_level: LintLevel?
}
pub type LintFinding {
    pub rule: LintRule
    pub span: Span
    pub message: List<u8>
    pub level: LintLevel
}
pub type LintBinding { pub slot: usize; pub variable: bool; pub span: Span; pub name: List<u8> }
pub copy type LintUse { pub slot: usize; pub mutation: bool }
pub copy type LintStatement { pub span: Span; pub normal: bool; pub discarded_outcome: bool }

pub fn lint_unused_bindings(slots: usize, read declarations: [LintBinding], read uses: [LintUse],
    opaque: bool, unused_level: LintLevel?, mutability_level: LintLevel?): List<LintFact> {
    var result = List<LintFact>()
    if opaque { return result }
    var states = with_capacity<u8>(slots)
    for _ in 0usize..slots { states.push(0u8) }
    for access in uses {
        if access.slot < slots {
            states[access.slot] |= if access.mutation { 3u8 } else { 1u8 }
        }
    }
    for binding in declarations {
        if binding.slot >= slots || binding.name.is_empty() || (states[binding.slot] & 4u8) != 0u8 { continue }
        let first = binding.name[0usize]
        if !(first >= b'a' && first <= b'z' || first >= b'A' && first <= b'Z') { continue }
        let state = states[binding.slot]
        states[binding.slot] |= 4u8
        let (kind, level) = if (state & 1u8) == 0u8 { (LintKind.UnusedBinding, unused_level) }
            else if binding.variable && (state & 2u8) == 0u8 { (LintKind.UnusedMutability, mutability_level) }
            else { continue }
        var name = with_capacity<u8>(binding.name.len())
        name.extend_from_slice(binding.name.as_slice())
        result.push(LintFact(kind, binding.span, take name, level))
    }
    result
}

pub fn lint_block(read statements: [LintStatement], unreachable_level: LintLevel?,
    outcome_level: LintLevel?, mut result: List<LintFact>): Unit {
    var diverged = false
    var reported = false
    for statement in statements {
        if diverged && !reported {
            result.push(LintFact(LintKind.UnreachableCode, statement.span, List<u8>(), unreachable_level))
            reported = true
        }
        if statement.discarded_outcome {
            result.push(LintFact(LintKind.UnusedOutcome, statement.span, List<u8>(), outcome_level))
        }
        if !statement.normal { diverged = true }
    }
}

extend LintRule {
    pub fn structural(): bool {
        match self {
            LintRule.FileLength | LintRule.FunctionLength | LintRule.NestingDepth |
            LintRule.ParameterCount | LintRule.CyclomaticComplexity => true,
            _ => false
        }
    }

    pub fn name(): read Text from static {
        match self {
            LintRule.UnusedBinding => "unused-binding",
            LintRule.UnusedMutability => "unused-mutability",
            LintRule.UnusedImport => "unused-import",
            LintRule.UnreachableCode => "unreachable-code",
            LintRule.UnusedOutcome => "unused-outcome",
            LintRule.ImplicitArgumentAccess => "implicit-argument-access",
            LintRule.FileLength => "file-length",
            LintRule.FunctionLength => "function-length",
            LintRule.NestingDepth => "nesting-depth",
            LintRule.ParameterCount => "parameter-count",
            LintRule.CyclomaticComplexity => "cyclomatic-complexity"
        }
    }
}

pub fn lint_rule(read name: [u8]): LintRule? {
    for rule in [LintRule.UnusedBinding, LintRule.UnusedMutability, LintRule.UnusedImport,
        LintRule.UnreachableCode, LintRule.UnusedOutcome, LintRule.ImplicitArgumentAccess,
        LintRule.FileLength, LintRule.FunctionLength, LintRule.NestingDepth, LintRule.ParameterCount,
        LintRule.CyclomaticComplexity] {
        if rule.name().as_bytes() == name { return present(rule) }
    }
    none
}

pub fn lint_attribute_level(read bytes: [u8], read tree: Parsed, declaration: NodeId, rule: LintRule): LintLevel? {
    let node = tree.nodes[declaration.index as usize]
    var selected: LintLevel? = none
    for i in node.children.begin as usize..node.children.end as usize {
        let attr = tree.nodes[tree.children[i].index as usize]
        if !attr.kind.is(NodeKind.Attribute) { break }
        if attr.children.end - attr.children.begin != 2u32 { continue }
        let name_node = tree.nodes[tree.children[attr.children.begin as usize].index as usize]
        let arguments = tree.nodes[tree.children[attr.children.begin as usize + 1].index as usize]
        if !arguments.kind.is(NodeKind.TokenTree) { continue }
        let name = read bytes[name_node.span.begin as usize..name_node.span.end as usize]
        let level = if name == "allow".as_bytes() { LintLevel.Allow }
            else if name == "warn".as_bytes() { LintLevel.Warn }
            else if name == "deny".as_bytes() || name == "forbid".as_bytes() { LintLevel.Deny }
            else { continue }
        var spelling = List<u8>()
        let end = arguments.tokens.end as usize - 1
        for j in arguments.tokens.begin as usize + 1..end + 1 {
            let token = tree.tokens[j]
            if token.kind.is(Kind.Space) || token.kind.is(Kind.Newline) || token.kind.is(Kind.Comment) { continue }
            let text = read bytes[token.span.begin as usize..token.span.end as usize]
            if j == end || text.len() == 1 && text[0usize] == b',' {
                let argument = spelling.as_slice()
                if argument == "warnings".as_bytes() || argument == rule.name().as_bytes() {
                    selected = present(level)
                }
                spelling.clear()
            } else {
                for byte in text { spelling.push(if byte == b'_' { b'-' } else { byte }) }
            }
        }
    }
    selected
}

extend LintKind {
    pub fn rule(): LintRule {
        match self {
            LintKind.UnusedBinding => LintRule.UnusedBinding,
            LintKind.UnusedMutability => LintRule.UnusedMutability,
            LintKind.UnusedImport | LintKind.UnusedGlob => LintRule.UnusedImport,
            LintKind.UnreachableCode => LintRule.UnreachableCode,
            LintKind.UnusedOutcome => LintRule.UnusedOutcome,
            LintKind.ImplicitExclusive | LintKind.ImplicitConsume => LintRule.ImplicitArgumentAccess,
            LintKind.Structural(rule, _) => rule
        }
    }
}

fn message(read fact: LintFact): List<u8> {
    let (begin, end) = match fact.kind {
        LintKind.UnusedBinding => ("binding '", "' is never used; prefix it with '_' or discard the value with 'let _ ='"),
        LintKind.UnusedMutability => ("'var ", "' is never reassigned or mutably viewed; declare it with 'let'"),
        LintKind.UnusedImport => ("import '", "' is never used"),
        LintKind.UnusedGlob => ("glob import of '", ".*' is never used"),
        LintKind.UnreachableCode => ("unreachable code: the previous statement never completes", ""),
        LintKind.UnusedOutcome => ("the Outcome of this expression is ignored; handle it, propagate it with 'try' or discard it with 'let _ ='", ""),
        LintKind.ImplicitExclusive => ("this argument is implicitly borrowed exclusively", ""),
        LintKind.ImplicitConsume => ("this argument is implicitly consumed", ""),
        LintKind.Structural(_, _) => ("", "")
    }
    var out = with_capacity<u8>(begin.as_bytes().len() + fact.name.len() + end.as_bytes().len())
    out.extend_from_slice(begin.as_bytes())
    out.extend_from_slice(fact.name.as_slice())
    out.extend_from_slice(end.as_bytes())
    out
}

pub fn lint_findings(read facts: [LintFact], read levels: [LintOverride]): List<LintFinding> {
    var overrides: [LintLevel?; 11] = [none; 11]
    var default_level: LintLevel? = none
    for setting in levels {
        if let present(rule) = setting.rule { overrides[rule as usize] = present(setting.level) }
        else { default_level = present(setting.level) }
    }
    var selected = with_capacity<(u32, u32, usize)>(facts.len())
    for i in 0usize..facts.len() {
        let span = facts[i].span
        selected.push((span.source, span.begin, i))
    }
    selected.sort()
    var result = List<LintFinding>()
    for (_, _, i) in selected.as_slice() {
        let fact = read facts[i]
        let rule = fact.kind.rule()
        let level = if let present(configured) = fact.local_level { configured }
            else if let present(setting) = overrides[rule as usize] { setting }
            else if let present(global_level) = default_level { global_level }
            else if let LintKind.Structural(_, true) = fact.kind { LintLevel.Deny }
            else { LintLevel.Warn }
        if let LintLevel.Allow = level { continue }
        result.push(LintFinding(rule, fact.span, message(fact), level))
    }
    result
}
