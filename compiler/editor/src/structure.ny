import alloc.vec.List
import nylon_foundation.Span
import nylon_syntax.{ NodeId, NodeKind, Parsed, SyntaxNode }
import super.doctest.decimal
import super.lint.{ LintFact, LintKind, LintLevel, LintRule, lint_attribute_level }
import super.text.{ build_starts, line_number }

import super.lint_policy.{ Limit, LintPolicy, default_lint_policy }

copy type Metrics { parameters: usize; nesting: usize; complexity: usize }

fn record(limit: Limit, value: usize, span: Span, level: LintLevel?, mut facts: List<LintFact>): Unit {
    if value <= limit.warn { return }
    let hard = if let present(high) = limit.deny { value > high } else { false }
    var message = List<u8>()
    message.extend_from_slice(limit.rule.name().as_bytes())
    message.extend_from_slice(" is ".as_bytes())
    decimal(mut message, value)
    message.extend_from_slice(", exceeding the limit of ".as_bytes())
    decimal(mut message, if hard { limit.deny.or_panic() } else { limit.warn })
    facts.push(LintFact(LintKind.Structural(limit.rule, hard), span, take message, level))
}

fn callable(kind: NodeKind): bool {
    kind.is(NodeKind.Function) || kind.is(NodeKind.Constructor) ||
        kind.is(NodeKind.Destructor) || kind.is(NodeKind.Closure)
}

fn branches(kind: NodeKind): bool {
    kind.is(NodeKind.If) || kind.is(NodeKind.While) || kind.is(NodeKind.For) ||
        kind.is(NodeKind.Loop) || kind.is(NodeKind.LetElse)
}

fn decisions(read bytes: [u8], read tree: Parsed, node: SyntaxNode): usize {
    if branches(node.kind) || node.kind.is(NodeKind.Guard) || node.kind.is(NodeKind.Coalesce) {
        return 1usize
    }
    if node.kind.is(NodeKind.Match) || node.kind.is(NodeKind.Conditions) {
        var count = 0usize
        for i in node.children.begin as usize..node.children.end as usize {
            let kind = tree.nodes[tree.children[i].index as usize].kind
            if node.kind.is(NodeKind.Conditions) || kind.is(NodeKind.Arm) { count += 1 }
        }
        return if count > 0 { count - 1 } else { 0usize }
    }
    if node.kind.is(NodeKind.Binary) {
        if let present(op) = node.operation {
            let span = tree.tokens[op as usize].span
            let text = read bytes[span.begin as usize..span.end as usize]
            if text == "&&".as_bytes() || text == "||".as_bytes() { return 1usize }
        }
    }
    0usize
}

fn measure(read bytes: [u8], read tree: Parsed, id: NodeId): Metrics {
    var metrics = Metrics(0usize, 0usize, 1usize)
    var pending = List<(NodeId, usize)>()
    pending.push((id, 0usize))
    while let present((current, depth)) = pending.pop() {
        let node = tree.nodes[current.index as usize]
        // Each nested callable gets its own walk and its own complexity baseline.
        if current.index != id.index && callable(node.kind) { continue }
        if node.kind.is(NodeKind.Parameters) {
            metrics.parameters = (node.children.end - node.children.begin) as usize
            continue
        }
        metrics.complexity += decisions(bytes, tree, node)
        let nested = branches(node.kind) || node.kind.is(NodeKind.Match)
        let next = if nested { depth + 1 } else { depth }
        if next > metrics.nesting { metrics.nesting = next }
        for i in node.children.begin as usize..node.children.end as usize {
            let child = tree.children[i]
            let chained = node.kind.is(NodeKind.If) && tree.nodes[child.index as usize].kind.is(NodeKind.If) &&
                i + 1 == node.children.end as usize
            pending.push((child, if chained { depth } else { next }))
        }
    }
    metrics
}

fn check_function(read bytes: [u8], read tree: Parsed, id: NodeId, read starts: [usize],
    read policy: LintPolicy, mut facts: List<LintFact>): Unit {
    let span = tree.nodes[id.index as usize].span
    if span.end <= span.begin || span.end as usize > bytes.len() { return }
    let first = line_number(starts, span.begin as usize)
    let lines = line_number(starts, span.end as usize - 1) - first + 1
    let metrics = measure(bytes, tree, id)
    let checks = [
        (policy.limit(LintRule.FunctionLength, 50usize), lines),
        (policy.limit(LintRule.NestingDepth, 4usize), metrics.nesting),
        (policy.limit(LintRule.ParameterCount, 6usize), metrics.parameters),
        (policy.limit(LintRule.CyclomaticComplexity, 15usize), metrics.complexity)
    ]
    for (limit, value) in checks {
        if value <= limit.warn { continue }
        let level = lint_attribute_level(bytes, tree, id, limit.rule)
        record(limit, value, span, level, mut facts)
    }
}

pub fn lint_structure(read bytes: [u8], read tree: Parsed, mut facts: List<LintFact>): Unit {
    let policy = default_lint_policy()
    lint_structure_with_policy(bytes, tree, policy, mut facts)
}

pub fn lint_structure_with_policy(read bytes: [u8], read tree: Parsed, read policy: LintPolicy,
    mut facts: List<LintFact>): Unit {
    let present(root) = tree.root else { return }
    let starts = build_starts(bytes)
    let trailing = starts[starts.len() - 1] == bytes.len()
    let lines = if trailing { starts.len() - 1 } else { starts.len() }
    let source = tree.nodes[root.index as usize].span.source
    record(policy.limit(LintRule.FileLength, 500usize), lines, Span(source, 0u32, 0u32), none, mut facts)
    for i in 0usize..tree.nodes.len() {
        if callable(tree.nodes[i].kind) {
            check_function(bytes, tree, NodeId(i as u32), starts.as_slice(), policy, mut facts)
        }
    }
}
