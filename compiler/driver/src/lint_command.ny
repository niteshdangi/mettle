import alloc.string.{ String, from_text, new }
import alloc.vec.List
import core.text.Text
import std.{ env, fs, io, path }
import std.ffi.os_str_from_text
import std.io.Writer
import std.macros.format
import nylon_editor.{ LintBinding, LintFact, LintFinding, LintKind, LintLevel, LintOverride, LintRule, LintStatement, LintUse, lint_attribute_level, lint_block, lint_findings, lint_rule, lint_structure_with_policy, LintPolicy, lint_unused_bindings }
import nylon_foundation.Span
import nylon_packages.ResolveOptions
import nylon_pipeline.{ SourceModule, check_modules, source_file }
import nylon_syntax.{ Kind, NodeId, NodeKind, Parsed, SyntaxNode }
import nylon_syntax.macros.Origin
import super.lint_config.project_lint_policy
import super.{ PackageFlags, PackageOption, line_starts, load_build_input, package_input, report_compile_error, supported_target, write_mapped_issue }
import super.inspection.write_json_text
import super.sources.PackageSources

type LocalEntry {
    name: List<u8>
    slot: usize
}

type LintUnit {
    locals: List<LocalEntry>
    declarations: List<LintBinding>
    uses: List<LintUse>
    next_slot: usize
    opaque: bool
}

type ImportCandidate {
    name: List<u8>
    display: List<u8>
    span: Span
}

fn lint_usage(): i32 {
    io.eprint("usage: nylon lint [INPUT] [--format human|json] [--allow|--warn|--deny RULE]... [--library-dir PATH] [--target TRIPLE] [--profile debug|release] [package options]\n")
    2
}

fn node_at(read tree: Parsed, id: NodeId): SyntaxNode {
    tree.nodes[id.index as usize]
}

fn child_id(read tree: Parsed, node: SyntaxNode, index: usize): NodeId {
    tree.children[node.children.begin as usize + index]
}

fn token_bytes<region r>(read bytes: [u8] from r, read tree: Parsed, index: u32): read [u8] from r {
    let span = tree.tokens[index as usize].span
    read bytes[span.begin as usize..span.end as usize]
}

fn node_text<region r>(read bytes: [u8] from r, node: SyntaxNode): read [u8] from r {
    read bytes[node.span.begin as usize..node.span.end as usize]
}

fn normalized_name(read bytes: [u8], node: SyntaxNode): List<u8> {
    let raw = node_text(bytes, node)
    if raw.len() >= 2usize && raw[0usize] == b'`' && raw[raw.len() - 1usize] == b'`' {
        return raw[1usize..raw.len() - 1usize].to_vec()
    }
    raw.to_vec()
}

fn parse_lint_rule(read value: [u8]): LintRule? {
    var normalized = List<u8>()
    for byte in value {
        normalized.push(if byte == b'_' { b'-' } else { byte })
    }
    lint_rule(normalized.as_slice())
}

fn is_warnings_selector(read value: [u8]): bool {
    read value == "warnings".as_bytes()
}

extend LintUnit {
    fn lookup(read spelling: [u8]): usize? {
        var i = self.locals.len()
        while i > 0usize {
            i -= 1usize
            if self.locals[i].name.as_slice() == spelling {
                return present(self.locals[i].slot)
            }
        }
        none
    }

    mut fn declare(take name: List<u8>, variable: bool, span: Span): Unit {
        if name.is_empty() || name[0usize] == b'_' { return }
        let slot = self.next_slot
        self.next_slot += 1usize
        self.locals.push(LocalEntry(name.as_slice().to_vec(), slot))
        self.declarations.push(LintBinding(slot, variable, span, take name))
    }

    mut fn mark_use(read spelling: [u8], mutation: bool): Unit {
        if let present(slot) = self.lookup(spelling) {
            self.uses.push(LintUse(slot, mutation))
        }
    }
}

fn collect_pattern_bindings(read bytes: [u8], read tree: Parsed, id: NodeId, variable: bool,
    mut unit: LintUnit): Unit {
    let node = node_at(tree, id)
    match node.kind {
        NodeKind.Name => {
            unit.declare(normalized_name(bytes, node), variable, node.span)
        },
        NodeKind.PatternAt => {
            let count = (node.children.end - node.children.begin) as usize
            if count >= 1usize {
                let first = node_at(tree, child_id(tree, node, 0usize))
                if first.kind.is(NodeKind.Name) {
                    unit.declare(normalized_name(bytes, first), variable, first.span)
                }
            }
            for i in 1usize..count {
                collect_pattern_bindings(bytes, tree, child_id(tree, node, i), variable, mut unit)
            }
        },
        NodeKind.PatternTuple | NodeKind.PatternArray | NodeKind.PatternOr => {
            let count = (node.children.end - node.children.begin) as usize
            for i in 0usize..count {
                collect_pattern_bindings(bytes, tree, child_id(tree, node, i), variable, mut unit)
            }
        },
        NodeKind.PatternVariant => {
            var paren_offset: u32? = none
            for t in node.tokens.begin..node.tokens.end {
                if token_bytes(bytes, tree, t) == b"(" {
                    paren_offset = present(tree.tokens[t as usize].span.begin)
                    break
                }
            }
            let count = (node.children.end - node.children.begin) as usize
            for i in 0usize..count {
                let child = child_id(tree, node, i)
                let cnode = node_at(tree, child)
                if cnode.kind.is(NodeKind.Name) {
                    if let present(limit) = paren_offset, cnode.span.begin > limit {
                        collect_pattern_bindings(bytes, tree, child, variable, mut unit)
                    }
                } else {
                    collect_pattern_bindings(bytes, tree, child, variable, mut unit)
                }
            }
        },
        NodeKind.PatternProduct => {
            let count = (node.children.end - node.children.begin) as usize
            for i in 0usize..count {
                let child = child_id(tree, node, i)
                if node_at(tree, child).kind.is(NodeKind.PatternField) {
                    collect_pattern_bindings(bytes, tree, child, variable, mut unit)
                }
            }
        },
        NodeKind.PatternField => {
            let count = (node.children.end - node.children.begin) as usize
            if count == 1usize {
                let first = node_at(tree, child_id(tree, node, 0usize))
                if first.kind.is(NodeKind.Name) {
                    unit.declare(normalized_name(bytes, first), variable, first.span)
                }
            } else if count >= 2usize {
                collect_pattern_bindings(bytes, tree, child_id(tree, node, 1usize), variable, mut unit)
            }
        },
        _ => {}
    }
}

fn mark_place_mutation(read bytes: [u8], read tree: Parsed, id: NodeId, mut unit: LintUnit): Unit {
    var current = id
    loop {
        let node = node_at(tree, current)
        match node.kind {
            NodeKind.Name => {
                let name = normalized_name(bytes, node)
                unit.mark_use(name.as_slice(), true)
                return
            },
            NodeKind.Group | NodeKind.Field | NodeKind.Index => {
                if node.children.end > node.children.begin {
                    current = child_id(tree, node, 0usize)
                } else { return }
            },
            NodeKind.Unary => {
                if node.children.end > node.children.begin {
                    current = child_id(tree, node, 0usize)
                } else { return }
            },
            _ => { return }
        }
    }
}

fn is_diverging_statement(read bytes: [u8], read tree: Parsed, id: NodeId): bool {
    var current = id
    loop {
        let node = node_at(tree, current)
        match node.kind {
            NodeKind.Group | NodeKind.Unsafe => {
                if node.children.end > node.children.begin {
                    current = child_id(tree, node, 0usize)
                } else { return false }
            },
            NodeKind.Return | NodeKind.Break | NodeKind.Continue | NodeKind.Throw => { return true },
            NodeKind.Call => {
                if node.children.end > node.children.begin {
                    let callee = node_at(tree, child_id(tree, node, 0usize))
                    let text = node_text(bytes, callee)
                    if text == "panic".as_bytes() || text == "abort".as_bytes() ||
                        text == "core.panic.panic".as_bytes() || text == "core.intrinsics.abort".as_bytes() ||
                        text == "std.process.exit".as_bytes() || text == "std.process.abort".as_bytes() {
                        return true
                    }
                }
                return false
            },
            _ => { return false }
        }
    }
}

fn is_discarded_capture_statement(read tree: Parsed, id: NodeId, trailing: bool): bool {
    let original = node_at(tree, id)
    if trailing && !original.semicolon { return false }
    var current = id
    loop {
        let node = node_at(tree, current)
        if node.kind.is(NodeKind.Group) && node.children.end > node.children.begin {
            current = child_id(tree, node, 0usize)
            continue
        }
        return node.kind.is(NodeKind.Capture)
    }
}

fn walk_expression(read bytes: [u8], read tree: Parsed, id: NodeId, mut unit: LintUnit,
    unreachable_level: LintLevel?, outcome_level: LintLevel?, mut facts: List<LintFact>): Unit {
    let node = node_at(tree, id)
    match node.kind {
        NodeKind.Name => {
            let name = normalized_name(bytes, node)
            unit.mark_use(name.as_slice(), false)
        },
        NodeKind.Block => {
            let mark = unit.locals.len()
            let count = (node.children.end - node.children.begin) as usize
            var statements = List<LintStatement>()
            for i in 0usize..count {
                let child = child_id(tree, node, i)
                let stmt = node_at(tree, child)
                walk_expression(bytes, tree, child, mut unit, unreachable_level, outcome_level, mut facts)
                let normal = !is_diverging_statement(bytes, tree, child)
                let discarded = is_discarded_capture_statement(tree, child, i + 1usize == count)
                statements.push(LintStatement(stmt.span, normal, discarded))
            }
            lint_block(statements.as_slice(), unreachable_level, outcome_level, mut facts)
            unit.locals.truncate(mark)
        },
        NodeKind.Binding => {
            var variable = false
            if let present(op) = node.operation {
                variable = token_bytes(bytes, tree, op) == "var".as_bytes()
            }
            let count = (node.children.end - node.children.begin) as usize
            for i in 1usize..count {
                walk_expression(bytes, tree, child_id(tree, node, i), mut unit, unreachable_level, outcome_level, mut facts)
            }
            if count >= 1usize {
                collect_pattern_bindings(bytes, tree, child_id(tree, node, 0usize), variable, mut unit)
            }
        },
        NodeKind.Assign => {
            let count = (node.children.end - node.children.begin) as usize
            if count >= 1usize {
                let lhs = child_id(tree, node, 0usize)
                mark_place_mutation(bytes, tree, lhs, mut unit)
                walk_expression(bytes, tree, lhs, mut unit, unreachable_level, outcome_level, mut facts)
            }
            for i in 1usize..count {
                walk_expression(bytes, tree, child_id(tree, node, i), mut unit, unreachable_level, outcome_level, mut facts)
            }
        },
        NodeKind.Unary => {
            let count = (node.children.end - node.children.begin) as usize
            if count >= 1usize {
                let operand = child_id(tree, node, 0usize)
                if let present(op) = node.operation {
                    if token_bytes(bytes, tree, op) == "mut".as_bytes() {
                        mark_place_mutation(bytes, tree, operand, mut unit)
                    }
                }
                walk_expression(bytes, tree, operand, mut unit, unreachable_level, outcome_level, mut facts)
            }
        },
        NodeKind.Call => {
            let count = (node.children.end - node.children.begin) as usize
            if count >= 1usize {
                let callee_id = child_id(tree, node, 0usize)
                let callee = node_at(tree, callee_id)
                if callee.kind.is(NodeKind.Field) && callee.children.end > callee.children.begin {
                    mark_place_mutation(bytes, tree, child_id(tree, callee, 0usize), mut unit)
                }
                walk_expression(bytes, tree, callee_id, mut unit, unreachable_level, outcome_level, mut facts)
            }
            for i in 1usize..count {
                walk_expression(bytes, tree, child_id(tree, node, i), mut unit, unreachable_level, outcome_level, mut facts)
            }
        },
        NodeKind.Field => {
            if node.children.end > node.children.begin {
                walk_expression(bytes, tree, child_id(tree, node, 0usize), mut unit, unreachable_level, outcome_level, mut facts)
            }
        },
        NodeKind.For => {
            let mark = unit.locals.len()
            let count = (node.children.end - node.children.begin) as usize
            if count >= 2usize {
                walk_expression(bytes, tree, child_id(tree, node, 1usize), mut unit, unreachable_level, outcome_level, mut facts)
                collect_pattern_bindings(bytes, tree, child_id(tree, node, 0usize), false, mut unit)
            }
            for i in 2usize..count {
                walk_expression(bytes, tree, child_id(tree, node, i), mut unit, unreachable_level, outcome_level, mut facts)
            }
            unit.locals.truncate(mark)
        },
        NodeKind.If | NodeKind.While => {
            let mark = unit.locals.len()
            let count = (node.children.end - node.children.begin) as usize
            for i in 0usize..count {
                let child = child_id(tree, node, i)
                if node_at(tree, child).kind.is(NodeKind.Conditions) {
                    let conds = node_at(tree, child)
                    let cond_count = (conds.children.end - conds.children.begin) as usize
                    for c in 0usize..cond_count {
                        let cond_id = child_id(tree, conds, c)
                        let cond = node_at(tree, cond_id)
                        let cc = (cond.children.end - cond.children.begin) as usize
                        if cond.kind.is(NodeKind.Condition) && cc >= 2usize {
                            walk_expression(bytes, tree, child_id(tree, cond, 1usize), mut unit, unreachable_level, outcome_level, mut facts)
                            collect_pattern_bindings(bytes, tree, child_id(tree, cond, 0usize), false, mut unit)
                        } else {
                            walk_expression(bytes, tree, cond_id, mut unit, unreachable_level, outcome_level, mut facts)
                        }
                    }
                } else {
                    walk_expression(bytes, tree, child, mut unit, unreachable_level, outcome_level, mut facts)
                }
            }
            unit.locals.truncate(mark)
        },
        NodeKind.Arm => {
            let mark = unit.locals.len()
            let count = (node.children.end - node.children.begin) as usize
            if count >= 1usize {
                collect_pattern_bindings(bytes, tree, child_id(tree, node, 0usize), false, mut unit)
            }
            for i in 1usize..count {
                walk_expression(bytes, tree, child_id(tree, node, i), mut unit, unreachable_level, outcome_level, mut facts)
            }
            unit.locals.truncate(mark)
        },
        NodeKind.Closure => {
            let mark = unit.locals.len()
            let count = (node.children.end - node.children.begin) as usize
            for i in 0usize..count {
                let child = child_id(tree, node, i)
                if !node_at(tree, child).kind.is(NodeKind.Parameters) &&
                    !node_at(tree, child).kind.is(NodeKind.TypeName) {
                    walk_expression(bytes, tree, child, mut unit, unreachable_level, outcome_level, mut facts)
                }
            }
            unit.locals.truncate(mark)
        },
        _ => {
            let count = (node.children.end - node.children.begin) as usize
            for i in 0usize..count {
                walk_expression(bytes, tree, child_id(tree, node, i), mut unit, unreachable_level, outcome_level, mut facts)
            }
        }
    }
}

fn lint_function(read bytes: [u8], read tree: Parsed, fn_id: NodeId, mut facts: List<LintFact>): Unit {
    let fn_node = node_at(tree, fn_id)
    let count = (fn_node.children.end - fn_node.children.begin) as usize
    if count == 0usize { return }
    let body_id = child_id(tree, fn_node, count - 1usize)
    let body_kind = node_at(tree, body_id).kind
    if !body_kind.is(NodeKind.Block) && !body_kind.is(NodeKind.Group) &&
        !body_kind.is(NodeKind.Return) && !body_kind.is(NodeKind.Call) &&
        !body_kind.is(NodeKind.If) && !body_kind.is(NodeKind.Match) &&
        !body_kind.is(NodeKind.Binary) && !body_kind.is(NodeKind.Unary) &&
        !body_kind.is(NodeKind.Name) && !body_kind.is(NodeKind.Integer) &&
        !body_kind.is(NodeKind.Boolean) && !body_kind.is(NodeKind.Unit) {
        return
    }
    let unused_level = lint_attribute_level(bytes, tree, fn_id, LintRule.UnusedBinding)
    let mutability_level = lint_attribute_level(bytes, tree, fn_id, LintRule.UnusedMutability)
    let unreachable_level = lint_attribute_level(bytes, tree, fn_id, LintRule.UnreachableCode)
    let outcome_level = lint_attribute_level(bytes, tree, fn_id, LintRule.UnusedOutcome)
    var unit = LintUnit(List<LocalEntry>(), List<LintBinding>(), List<LintUse>(), 0usize, false)
    walk_expression(bytes, tree, body_id, mut unit, unreachable_level, outcome_level, mut facts)
    let binding_facts = lint_unused_bindings(unit.next_slot, unit.declarations.as_slice(),
        unit.uses.as_slice(), unit.opaque, unused_level, mutability_level)
    for fact in take binding_facts {
        facts.push(take fact)
    }
}

fn collect_import_candidates(read bytes: [u8], read tree: Parsed, import_id: NodeId,
    mut candidates: List<ImportCandidate>): Unit {
    let node = node_at(tree, import_id)
    let count = (node.children.end - node.children.begin) as usize
    if count == 0usize { return }
    let first = node_at(tree, child_id(tree, node, 0usize))
    if first.kind.is(NodeKind.Visibility) { return }
    var path_display = List<u8>()
    var last_seg = List<u8>()
    var alias_name: List<u8>? = none
    var group_id: NodeId? = none
    var is_glob = false
    for i in 0usize..count {
        let child = child_id(tree, node, i)
        let cnode = node_at(tree, child)
        if cnode.kind.is(NodeKind.ImportPath) {
            let pcount = (cnode.children.end - cnode.children.begin) as usize
            for p in 0usize..pcount {
                let seg = node_at(tree, child_id(tree, cnode, p))
                let seg_name = normalized_name(bytes, seg)
                if !path_display.is_empty() { path_display.push(b'.') }
                path_display.extend_from_slice(seg_name.as_slice())
                last_seg = take seg_name
            }
        } else if cnode.kind.is(NodeKind.ImportAlias) {
            if cnode.children.end > cnode.children.begin {
                alias_name = present(normalized_name(bytes, node_at(tree, child_id(tree, cnode, 0usize))))
            }
        } else if cnode.kind.is(NodeKind.ImportGroup) {
            group_id = present(child)
        } else if cnode.kind.is(NodeKind.ImportGlob) {
            is_glob = true
        }
    }
    if is_glob { return }
    if let present(gid) = group_id {
        let group = node_at(tree, gid)
        let gcount = (group.children.end - group.children.begin) as usize
        for i in 0usize..gcount {
            let item = node_at(tree, child_id(tree, group, i))
            if !item.kind.is(NodeKind.ImportName) { continue }
            let icount = (item.children.end - item.children.begin) as usize
            if icount == 0usize { continue }
            let base = node_at(tree, child_id(tree, item, 0usize))
            let base_name = normalized_name(bytes, base)
            var lookup_name = base_name.as_slice().to_vec()
            if icount >= 2usize {
                let alias_node = node_at(tree, child_id(tree, item, 1usize))
                if alias_node.kind.is(NodeKind.ImportAlias) && alias_node.children.end > alias_node.children.begin {
                    lookup_name = normalized_name(bytes, node_at(tree, child_id(tree, alias_node, 0usize)))
                }
            }
            var display = path_display.as_slice().to_vec()
            display.push(b'.')
            display.extend_from_slice(base_name.as_slice())
            candidates.push(ImportCandidate(take lookup_name, take display, item.span))
        }
    } else if !last_seg.is_empty() {
        let lookup_name = match take alias_name {
            present(a) => take a,
            none => take last_seg
        }
        candidates.push(ImportCandidate(take lookup_name, take path_display, node.span))
    }
}

fn collect_container_items(read bytes: [u8], read tree: Parsed, container: SyntaxNode,
    mut imports: List<ImportCandidate>, mut functions: List<NodeId>,
    mut non_import_ranges: List<(u32, u32)>): Unit {
    let count = (container.children.end - container.children.begin) as usize
    for i in 0usize..count {
        let child = child_id(tree, container, i)
        let node = node_at(tree, child)
        if node.kind.is(NodeKind.Import) {
            collect_import_candidates(bytes, tree, child, mut imports)
        } else if node.kind.is(NodeKind.Function) || node.kind.is(NodeKind.Constructor) {
            functions.push(child)
            non_import_ranges.push((node.tokens.begin, node.tokens.end))
        } else if node.kind.is(NodeKind.Extension) || node.kind.is(NodeKind.Product) ||
            node.kind.is(NodeKind.Enumeration) {
            non_import_ranges.push((node.tokens.begin, node.tokens.end))
            let ccount = (node.children.end - node.children.begin) as usize
            for j in 0usize..ccount {
                let member = child_id(tree, node, j)
                let mnode = node_at(tree, member)
                if mnode.kind.is(NodeKind.Members) {
                    collect_container_items(bytes, tree, mnode, mut imports, mut functions, mut non_import_ranges)
                }
            }
        } else if !node.kind.is(NodeKind.ModuleDeclaration) {
            non_import_ranges.push((node.tokens.begin, node.tokens.end))
        }
    }
}

fn token_used_in_ranges(read bytes: [u8], read tree: Parsed, read name: [u8],
    read ranges: List<(u32, u32)>): bool {
    for (begin, end) in ranges.as_slice() {
        for t in begin..end {
            let token = tree.tokens[t as usize]
            if token.kind.is(Kind.Word) {
                if read bytes[token.span.begin as usize..token.span.end as usize] == name { return true }
            } else if token.kind.is(Kind.QuotedWord) && token.span.end - token.span.begin >= 2u32 {
                if read bytes[token.span.begin as usize + 1usize..token.span.end as usize - 1usize] == name { return true }
            }
        }
    }
    false
}

fn lint_source_module(read loaded: PackageSources, index: usize, read policy: LintPolicy,
    mut facts: List<LintFact>): Unit {
    let source = source_file(loaded.sources, index)
    let bytes = source.bytes.as_slice()
    let tree = read source.syntax
    let present(root_id) = tree.root else { return }
    let root = node_at(tree, root_id)
    // Apply size limits to the author's source, not generated macro bodies.
    let expansion = read loaded.paths[index].expansion
    if expansion.origins.is_empty() {
        lint_structure_with_policy(bytes, tree, policy, mut facts)
    } else {
        let original = expansion.bytes.as_slice()
        let parsed = nylon_syntax.parse(original, index as u32)
        lint_structure_with_policy(original, parsed, policy, mut facts)
    }
    var imports = List<ImportCandidate>()
    var functions = List<NodeId>()
    var non_import_ranges = List<(u32, u32)>()
    collect_container_items(bytes, tree, root, mut imports, mut functions, mut non_import_ranges)
    for item in take imports {
        if !token_used_in_ranges(bytes, tree, item.name.as_slice(), non_import_ranges) {
            facts.push(LintFact(LintKind.UnusedImport, item.span, take item.display, none))
        }
    }
    for fn_id in functions.as_slice() {
        lint_function(bytes, tree, fn_id, mut facts)
    }
}

fn report_findings(read loaded: PackageSources, read findings: List<LintFinding>,
    json: bool): i32 throws io.Error {
    var warnings = 0usize
    var denied = 0usize
    var out_stdout = io.buf_writer(io.stdout())
    var out_stderr = io.buf_writer(io.stderr())
    for finding in findings.as_slice() {
        let source_index = finding.span.source as usize
        if source_index >= loaded.paths.len() { continue }
        let mod_path = read loaded.paths[source_index]
        let origins = mod_path.expansion.origins.as_slice()
        let bytes = if origins.is_empty() {
            source_file(loaded.sources, source_index).bytes.as_slice()
        } else {
            mod_path.expansion.bytes.as_slice()
        }
        let rule_name = finding.rule.name()
        let is_deny = if let LintLevel.Deny = finding.level { true } else { false }
        if is_deny { denied += 1usize } else { warnings += 1usize }
        let msg = String.from_utf8_lossy(finding.message.as_slice())
        if json {
            let level_str = if is_deny { "deny" } else { "warn" }
            let canonical = capture fs.canonicalize(mod_path.source.as_path())
            let display_bytes = match read canonical {
                success(resolved) => resolved.as_os_str().as_bytes(),
                failure(_) => mod_path.source.as_os_str().as_bytes()
            }
            let begin = finding.span.begin
            let end = finding.span.end
            try out_stdout.write(f"{{\"code\":\"{rule_name}\",\"level\":\"{level_str}\",\"span\":{{\"file\":\"")
            try write_json_text(mut out_stdout, display_bytes, false)
            try out_stdout.write(f"\",\"begin\":{begin},\"end\":{end}}},\"message\":\"")
            try write_json_text(mut out_stdout, msg.as_bytes(), false)
            try out_stdout.write("\"}\n")
        } else {
            let canonical = capture fs.canonicalize(mod_path.source.as_path())
            let display = match read canonical {
                success(resolved) => resolved.as_path(),
                failure(_) => mod_path.source.as_path()
            }
            let starts = line_starts(bytes)
            if origins.is_empty() || finding.rule.structural() {
                let level_label = if is_deny { "error" } else { "warning" }
                try super.write_source_issue(mut out_stderr, display, bytes, starts,
                    finding.span.begin as usize, rule_name, msg.as_text(), level_label)
            } else {
                try write_mapped_issue(mut out_stderr, display, bytes, starts, origins,
                    finding.span.begin as usize, rule_name, msg.as_text())
            }
        }
    }
    if json {
        try out_stdout.flush()
    } else {
        if warnings != 0usize || denied != 0usize {
            try out_stderr.write_line(f"nylon: lint: {warnings} warning(s), {denied} denied finding(s)")
        }
        try out_stderr.flush()
    }
    if denied != 0usize { 1 } else { 0 }
}

pub parent fn run_lint(read args: env.ArgsOs): i32 throws io.Error {
    var input: usize? = none
    var libraries: usize? = none
    var debug: bool? = none
    var target_selected = false
    var json = false
    var overrides = List<LintOverride>()
    var package = PackageFlags(none, ResolveOptions(), false)
    var index = 2usize
    while index < args.len() {
        let option = args[index].as_os_str()
        if option.same(os_str_from_text("--format")) {
            index += 1usize
            if index == args.len() { return lint_usage() }
            let value = args[index].as_os_str()
            if value.same(os_str_from_text("json")) { json = true }
            else if value.same(os_str_from_text("human")) { json = false }
            else { return lint_usage() }
        } else if option.same(os_str_from_text("--allow")) ||
            option.same(os_str_from_text("--warn")) ||
            option.same(os_str_from_text("--deny")) {
            let level = if option.same(os_str_from_text("--allow")) { LintLevel.Allow }
                else if option.same(os_str_from_text("--warn")) { LintLevel.Warn }
                else { LintLevel.Deny }
            index += 1usize
            if index == args.len() { return lint_usage() }
            let rule_bytes = args[index].as_os_str().as_bytes()
            if is_warnings_selector(rule_bytes) {
                overrides.push(LintOverride(none, level))
            } else if let present(rule) = parse_lint_rule(rule_bytes) {
                overrides.push(LintOverride(present(rule), level))
            } else {
                return lint_usage()
            }
        } else if option.same(os_str_from_text("--library-dir")) {
            index += 1usize
            if index == args.len() || libraries.is_present() { return lint_usage() }
            let bytes = args[index].as_os_str().as_bytes()
            if !bytes.is_empty() && bytes[0usize] == b'-' { return lint_usage() }
            libraries = present(index)
        } else if option.same(os_str_from_text("--target")) {
            index += 1usize
            if index == args.len() || target_selected { return lint_usage() }
            if !supported_target(args[index].as_os_str()) { return 1 }
            target_selected = true
        } else if option.same(os_str_from_text("--profile")) {
            index += 1usize
            if index == args.len() || debug.is_present() { return lint_usage() }
            let profile = args[index].as_os_str()
            if profile.same(os_str_from_text("debug")) { debug = present(true) }
            else if profile.same(os_str_from_text("release")) { debug = present(false) }
            else { return lint_usage() }
        } else {
            match package.parse(args, mut index) {
                PackageOption.Invalid => { return lint_usage() },
                PackageOption.Accepted => {},
                PackageOption.Other => {
                    let bytes = option.as_bytes()
                    if (!bytes.is_empty() && bytes[0usize] == b'-') || input.is_present() { return lint_usage() }
                    input = present(index)
                }
            }
        }
        index += 1usize
    }
    let source = if let present(selected) = input { path.path_from_os_str(args[selected].as_os_str()) }
        else { path.path_from_text(".") }
    if package.package_only && !package_input(source) {
        io.eprint("nylon: error[package]: --entry, --no-default-features, --registry, --locked, --offline and --frozen need a package directory or nylon.pkg\n")
        return 2
    }
    let present(policy) = take try project_lint_policy(source) else { return 2 }
    policy.apply(mut overrides)
    let library_buf = if let present(idx) = libraries { path.path_from_os_str(args[idx].as_os_str()).to_path_buf() }
        else { super.default_library_dir() }
    let library_dir = library_buf.as_path()
    let debug_assertions = debug.or(true)
    let entry = if let present(selected) = package.entry { args[selected].as_os_str().to_str().or_panic() } else { "main" }
    let present(loaded) = take try load_build_input(source, entry, package.options, library_dir, debug_assertions) else { return 1 }
    if let failure(error) = take capture check_modules(loaded.sources, loaded.mounts, loaded.executable, loaded.libraries) {
        return try report_compile_error(loaded, error)
    }
    var facts = List<LintFact>()
    for idx in 0usize..loaded.sources.len() {
        if loaded.sources[idx].package_index != 0usize || loaded.sources[idx].file != idx { continue }
        if loaded.paths[idx].source.as_os_str().is_empty() { continue }
        lint_source_module(loaded, idx, policy, mut facts)
    }
    let findings = lint_findings(facts.as_slice(), overrides.as_slice())
    try report_findings(loaded, findings, json)
}
