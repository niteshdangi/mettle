import alloc.hash_map.Map
import alloc.string.String
import alloc.vec.{ List, with_capacity }
import core.iter.Iterator
import nylon_foundation.{ Phase, Span }
import nylon_syntax.{ Kind, NodeId, NodeKind, Parsed, SyntaxNode }
import nylon_syntax.macros.{ Edit, Expansion, ExpansionError, Origin }
import nylon_types.TypeStore
import super.super.{ CheckError, CheckPhase, CheckReason, Declarations, MacroId, ModuleVisibility, SourceFile, SourceModule, child, declared_module, implicit_module, imported_module, module_step, name, node, parent_scope, source_file, inside_module, visible_at }
import super.super.syntax_access.unsupported_reason
import super.derives.{ append_derives, append_member_extension }
import super.imports.{ collect_scopes, macro_binding, parent_macro_access }
import super.super.declaration.source_items.{ baseline_target_feature, cfg_attribute, module_declarations, recognized_target_feature }
import super.super.assembly

copy type LocalMacro {
    declaration: NodeId
    block_span: Span
    def_span: Span
}

fn invocation_target(read sources: List<SourceModule>, read declarations: List<Declarations>,
    read mounts: Map<List<u8>, usize>, read libraries: Map<List<u8>, usize>, from: usize,
    invocation: SyntaxNode, builtin: bool, mut detail: String): MacroId? throws CheckError {
    let source = source_file(sources, from)
    let parsed = read source.syntax
    let bytes = source.bytes.as_slice()
    var components = List<SyntaxNode>()
    var head = node(parsed, child(parsed, invocation, 0u32))
    if invocation.operation.is_none() {
        let count = invocation.children.end - invocation.children.begin
        var index = 0u32
        while head.kind.is(NodeKind.Attribute) || (builtin && head.kind.is(NodeKind.Visibility)) {
            index += 1u32
            head = node(parsed, child(parsed, invocation, index))
        }
        var tail = count - 2u32
        while tail > index {
            components.push(node(parsed, child(parsed, invocation, tail)))
            tail -= 1u32
        }
    } else {
        while head.kind.is(NodeKind.Field) {
            components.push(node(parsed, child(parsed, head, 1u32)))
            head = node(parsed, child(parsed, head, 0u32))
        }
    }
    if !head.kind.is(NodeKind.Name) { throw unsupported_reason(invocation.span, CheckReason.UnsupportedMacroTarget) }
    let qualified = !components.is_empty()
    let selector = if qualified { components[0usize] } else { head }
    var scope = from
    var blocked = false
    if qualified {
        let spelling = try name(bytes, parsed, head)
        var relative = false
        if let present(mount) = implicit_module(sources, declarations, from, mounts, libraries, spelling) {
            scope = mount
        } else {
            let raw = read bytes[head.span.begin as usize..head.span.end as usize]
            relative = raw == b"self" || raw == b"super"
            if raw != b"self" { components.push(head) }
        }
        while components.len() > 1usize {
            let component = components.pop().or_panic()
            if relative && read bytes[component.span.begin as usize..component.span.end as usize] == b"super" {
                scope = try parent_scope(sources, scope, invocation.span)
                continue
            }
            relative = false
            let spelling = try name(bytes, parsed, component)
            let link = if let present(declared) = declared_module(sources, scope, spelling) {
                present(declared)
            } else { imported_module(declarations, scope, spelling) }
            if builtin && link.is_none() { return none }
            let present(step) = link else {
                throw CheckError(CheckPhase.Name, invocation.span, "unresolved or inaccessible module")
            }
            if !super.super.visible_at(sources, scope, from, step.visibility) && !inside_module(sources, scope, from) { blocked = true }
            scope = step.index
        }
    }
    let spelling = try name(bytes, parsed, selector)
    let present(link) = macro_binding(declarations, scope, spelling) else {
        if builtin { return none }
        if !qualified {
            let word = spelling.as_slice()
            let arg_tree = node(parsed, child(parsed, invocation, invocation.children.end - invocation.children.begin - 1u32))
            if word == b"compile_error" {
                var found_text: Span? = none
                var non_text = false
                var count = 0usize
                if arg_tree.tokens.end > arg_tree.tokens.begin + 1u32 {
                    for ti in (arg_tree.tokens.begin + 1u32)..(arg_tree.tokens.end - 1u32) {
                        let tok = parsed.tokens[ti as usize]
                        if tok.kind.is(Kind.Space) || tok.kind.is(Kind.Comment) || tok.kind.is(Kind.Newline) { continue }
                        count += 1usize
                        if tok.kind.is(Kind.Text) && tok.span.end - tok.span.begin >= 2u32 { found_text = present(tok.span) }
                        else { non_text = true }
                    }
                }
                if count == 1usize && !non_text, let present(span) = found_text {
                    detail.push_str(String.from_utf8_lossy(read bytes[span.begin as usize + 1usize..span.end as usize - 1usize]).as_text())
                    throw CheckError(CheckPhase.Macro, invocation.span, "compile_error!")
                }
                throw CheckError(CheckPhase.Macro, invocation.span, "compile_error! expects one text argument")
            }
            if word == b"concat" {
                if arg_tree.tokens.end > arg_tree.tokens.begin + 1u32 {
                    for ti in (arg_tree.tokens.begin + 1u32)..(arg_tree.tokens.end - 1u32) {
                        let tok = parsed.tokens[ti as usize]
                        if tok.kind.is(Kind.Space) || tok.kind.is(Kind.Comment) || tok.kind.is(Kind.Newline) ||
                            tok.kind.is(Kind.Text) || tok.kind.is(Kind.Character) || tok.kind.is(Kind.Byte) ||
                            tok.kind.is(Kind.Integer) || tok.kind.is(Kind.Floating) { continue }
                        let raw = read bytes[tok.span.begin as usize..tok.span.end as usize]
                        if (tok.kind.is(Kind.Symbol) && (raw == b"," || raw == b"-")) || raw == b"true" || raw == b"false" { continue }
                        throw CheckError(CheckPhase.Macro, invocation.span, "concat! operands must be supported literals")
                    }
                }
            }
            if word == b"include" || word == b"include_str" || word == b"include_bytes" {
                throw CheckError(CheckPhase.Macro, invocation.span, "cannot read included file")
            }
        }
        if blocked { throw CheckError(CheckPhase.Name, invocation.span, "module is private") }
        throw CheckError(CheckPhase.Name, invocation.span, "unresolved or inaccessible macro invocation")
    }
    if link.ambiguous || link.denied || blocked ||
        (!link.exported && !inside_module(sources, from, scope) && !parent_macro_access(sources, link, from, scope)) {
        let owner = source_file(sources, link.target.module_index)
        let decl = node(owner.syntax, link.target.declaration)
        let ident = node(owner.syntax, child(owner.syntax, decl, decl.children.end - decl.children.begin - 2u32))
        let original = try name(owner.bytes.as_slice(), owner.syntax, ident)
        if link.ambiguous { detail.push_str("ambiguous macro import for '") }
        else { detail.push_str("private macro '") }
        detail.push_str(String.from_utf8_lossy(original.as_slice()).as_text())
        detail.push_str("'")
        if !link.ambiguous { detail.push_str(" is not visible from this module") }
        throw CheckError(CheckPhase.Name, invocation.span, "macro lookup failed")
    }
    present(link.target)
}

fn macro_error(error: ExpansionError): CheckError {
    CheckError(if error.fault.unsupported() { CheckPhase.Feature } else { CheckPhase.Macro }, error.span, error.fault.message())
}

fn validate_macro(read source: SourceFile, item: SyntaxNode, mut detail: String): Unit throws CheckError {
    match capture nylon_syntax.macros.validate_definition(source.bytes.as_slice(), source.syntax, item, mut detail) {
        success(_) => {},
        failure(error) => { throw macro_error(error) }
    }
}

fn walk_node_macros(read source: SourceFile, root_id: NodeId, enclosing_block: Span,
    mut calls: List<SyntaxNode>, mut local_macros: Map<List<u8>, List<LocalMacro>>,
    mut removed_defs: List<Span>, mut detail: String): Unit throws CheckError {
    let parsed = read source.syntax
    let bytes = source.bytes.as_slice()
    var stack = List<(NodeId, Span)>()
    stack.push((root_id, enclosing_block))
    while let present((next, scope_span)) = stack.pop() {
        let part = node(parsed, next)
        if part.kind.is(NodeKind.MacroDefinition) {
            try validate_macro(source, part, mut detail)
            let count = part.children.end - part.children.begin
            if count >= 2u32 {
                let identifier = node(parsed, child(parsed, part, count - 2u32))
                let spelling = try name(bytes, parsed, identifier)
                var entries = match take local_macros.remove(spelling) {
                    present(existing) => take existing,
                    none => List<LocalMacro>()
                }
                entries.push(LocalMacro(next, scope_span, part.span))
                let _ = local_macros.insert(take spelling, take entries)
                removed_defs.push(part.span)
            }
            continue
        }
        if part.kind.is(NodeKind.MacroInvocation) {
            if part.operation.is_none() && nylon_syntax.assembly.candidate(bytes, parsed, part).is_none() {
                if part.children.end - part.children.begin < 2u32 {
                    throw CheckError(CheckPhase.Macro, part.span, "native macro expansion requires an expression invocation")
                }
            } else if part.operation.is_present() && part.children.end - part.children.begin != 2u32 {
                throw CheckError(CheckPhase.Macro, part.span, "native macro expansion requires an expression invocation")
            }
            calls.push(part)
            continue
        }
        let next_scope = if part.kind.is(NodeKind.Block) { part.span } else { scope_span }
        var reverse = part.children.end
        while reverse > part.children.begin {
            reverse -= 1u32
            let nested = parsed.children[reverse as usize]
            stack.push((nested, next_scope))
        }
    }
}

fn append_member_assembly(read source: SourceFile, item: SyntaxNode, read features: List<String>,
    debug_assertions: bool, target: nylon_types.target.Target, mut calls: List<SyntaxNode>, mut local_macros: Map<List<u8>, List<LocalMacro>>,
    mut removed_defs: List<Span>, mut detail: String): Unit throws CheckError {
    let parsed = read source.syntax
    let bytes = source.bytes.as_slice()
    let members = node(parsed, child(parsed, item, item.children.end - item.children.begin - 1u32))
    if !members.kind.is(NodeKind.Members) { return }
    for index in members.children.begin..members.children.end {
        let id = parsed.children[index as usize]
        let member = node(parsed, id)
        if !member.kind.is(NodeKind.Function) && !member.kind.is(NodeKind.Constructor) { continue }
        var active = true
        for offset in 0u32..(member.children.end - member.children.begin) {
            let attribute = node(parsed, child(parsed, member, offset))
            if !attribute.kind.is(NodeKind.Attribute) { break }
            let identifier = node(parsed, child(parsed, attribute, 0u32))
            if read bytes[identifier.span.begin as usize..identifier.span.end as usize] == b"cfg" {
                let included = try cfg_attribute(bytes, parsed, attribute, features, debug_assertions, target)
                active = active && included
            }
        }
        if !active { continue }
        try walk_node_macros(source, id, member.span, mut calls, mut local_macros, mut removed_defs, mut detail)
    }
}

fn select_assembly(read source: SourceFile, read bytes: [u8], read parsed: Parsed, invocation: SyntaxNode,
    call: nylon_syntax.assembly.AssemblyCall, target: nylon_types.target.Target): Span? throws CheckError {
    let arguments = nylon_syntax.assembly.arguments(bytes, parsed, call)
    if !arguments.diagnostics.issues.is_empty() {
        let issue = arguments.diagnostics.issues[0usize]
        let phase = match issue.phase {
            Phase.Lex => CheckPhase.Lex,
            Phase.Parse => CheckPhase.Parse,
            Phase.Feature => CheckPhase.Feature,
            Phase.Limit => CheckPhase.Limit
        }
        throw CheckError(phase, issue.span, issue.message)
    }
    if invocation.operation.is_none() {
        let count = invocation.children.end - invocation.children.begin
        var index = 0u32
        var first = node(parsed, child(parsed, invocation, 0u32))
        while first.kind.is(NodeKind.Attribute) || first.kind.is(NodeKind.Visibility) {
            index += 1u32
            first = node(parsed, child(parsed, invocation, index))
        }
        let leaf = node(parsed, child(parsed, invocation, count - 2u32))
        let leaf_name = try name(bytes, parsed, leaf)
        if leaf_name.as_slice() != b"global_asm" {
            throw CheckError(CheckPhase.Feature, call.span, "expected global_asm at module scope")
        }
        let _ = try assembly.describe(source, invocation, true, target)
        return none
    }
    let path = node(parsed, child(parsed, invocation, 0u32))
    let leaf = if path.kind.is(NodeKind.Field) { node(parsed, child(parsed, path, 1u32)) } else { path }
    let leaf_name = try name(bytes, parsed, leaf)
    let slice = leaf_name.as_slice()
    if slice != b"asm" && slice != b"naked_asm" && slice != b"global_asm" {
        throw CheckError(CheckPhase.Feature, call.span, "unknown native assembly form")
    }
    present(call.arguments)
}

fn empty_macro_edit(span: Span, mut detail: String): Edit throws CheckError {
    let decl_bytes = b"macro _m { () => {} }"
    let decl_parsed = nylon_syntax.parse(decl_bytes, span.source)
    let decl_root = decl_parsed.root
    let decl = node(decl_parsed, child(decl_parsed, node(decl_parsed, decl_root.or_panic()), 0u32))
    var inv_bytes = with_capacity<u8>(span.end as usize)
    for _ in 0usize..(span.end as usize) { inv_bytes.push(b' ') }
    inv_bytes[span.begin as usize] = b'_'
    inv_bytes[span.begin as usize + 1usize] = b'm'
    inv_bytes[span.begin as usize + 2usize] = b'!'
    inv_bytes[span.begin as usize + 3usize] = b'('
    inv_bytes[span.end as usize - 1usize] = b')'
    let inv_parsed = nylon_syntax.parse(inv_bytes.as_slice(), span.source)
    let inv_root = inv_parsed.root
    let inv = node(inv_parsed, child(inv_parsed, node(inv_parsed, inv_root.or_panic()), 0u32))
    match take capture nylon_syntax.macros.expand_invocation(decl_bytes, decl_parsed, decl, inv_bytes.as_slice(), inv_parsed, inv, mut detail) {
        success(edit) => take edit,
        failure(error) => { throw macro_error(error) }
    }
}

fn bool_macro_edit(span: Span, value: bool, mut detail: String): Edit throws CheckError {
    let decl_bytes: read [u8] = if value { b"macro _m { () => { true } }" } else { b"macro _m { () => { false } }" }
    let decl_parsed = nylon_syntax.parse(decl_bytes, span.source)
    let decl_root = decl_parsed.root
    let decl = node(decl_parsed, child(decl_parsed, node(decl_parsed, decl_root.or_panic()), 0u32))
    // The detector is an expression, so its stand-in invocation sits in a function body whenever the
    // space before it allows: at file level it would expand as an item macro.
    let wrapped = span.begin >= 9u32
    var inv_bytes = with_capacity<u8>(span.end as usize + 2usize)
    for _ in 0usize..(span.end as usize + 2usize) { inv_bytes.push(b' ') }
    if wrapped {
        let prefix = b"fn _f(){"
        for at in 0usize..prefix.len() { inv_bytes[at] = prefix[at] }
        inv_bytes[span.end as usize + 1usize] = b'}'
    }
    inv_bytes[span.begin as usize] = b'_'
    inv_bytes[span.begin as usize + 1usize] = b'm'
    inv_bytes[span.begin as usize + 2usize] = b'!'
    inv_bytes[span.begin as usize + 3usize] = b'('
    inv_bytes[span.end as usize - 1usize] = b')'
    let inv_parsed = nylon_syntax.parse(inv_bytes.as_slice(), span.source)
    let inv_root = inv_parsed.root
    var inv = node(inv_parsed, child(inv_parsed, node(inv_parsed, inv_root.or_panic()), 0u32))
    if wrapped {
        for candidate in inv_parsed.nodes.as_slice() {
            if candidate.kind.is(NodeKind.MacroInvocation) && candidate.span.begin == span.begin {
                inv = candidate
                break
            }
        }
    }
    match take capture nylon_syntax.macros.expand_invocation(decl_bytes, decl_parsed, decl, inv_bytes.as_slice(), inv_parsed, inv, mut detail) {
        success(edit) => take edit,
        failure(error) => { throw macro_error(error) }
    }
}

fn feature_detector_edit(read bytes: [u8], read parsed: Parsed, invocation: SyntaxNode, target: nylon_types.target.Target,
    mut detail: String): Edit? throws CheckError {
    let count = invocation.children.end - invocation.children.begin
    if count == 0u32 { return none }
    var head = node(parsed, child(parsed, invocation, 0u32))
    var idx = 0u32
    while head.kind.is(NodeKind.Attribute) {
        idx += 1u32
        if idx >= count { return none }
        head = node(parsed, child(parsed, invocation, idx))
    }
    if !head.kind.is(NodeKind.Name) { return none }
    let callee = read bytes[head.span.begin as usize..head.span.end as usize]
    let is_x86 = callee == b"is_x86_feature_detected"
    let is_aarch64 = callee == b"is_aarch64_feature_detected"
    if !is_x86 && !is_aarch64 { return none }
    var arg_tokens = List<u32>()
    var inside = false
    for tok_idx in invocation.tokens.begin..invocation.tokens.end {
        let tok = parsed.tokens[tok_idx as usize]
        if tok.kind.is(Kind.Space) || tok.kind.is(Kind.Comment) || tok.kind.is(Kind.Newline) { continue }
        let spelling = read bytes[tok.span.begin as usize..tok.span.end as usize]
        if !inside {
            if spelling == b"(" || spelling == b"[" || spelling == b"{" { inside = true }
            continue
        }
        if spelling == b")" || spelling == b"]" || spelling == b"}" { break }
        arg_tokens.push(tok_idx)
    }
    if arg_tokens.len() != 1usize {
        throw CheckError(CheckPhase.Feature, invocation.span, "target feature detector requires a string literal feature name")
    }
    let tok = parsed.tokens[arg_tokens[0usize] as usize]
    if !tok.kind.is(Kind.Text) || tok.span.end - tok.span.begin < 2u32 {
        throw CheckError(CheckPhase.Feature, tok.span, "unknown target feature")
    }
    let feature = read bytes[tok.span.begin as usize + 1usize..tok.span.end as usize - 1usize]
    if !recognized_target_feature(feature) {
        throw CheckError(CheckPhase.Feature, tok.span, "unknown target feature")
    }
    if is_aarch64 != target.is_aarch64() {
        return present(try bool_macro_edit(invocation.span, false, mut detail))
    }
    if is_aarch64 && !baseline_target_feature(feature) {
        throw CheckError(CheckPhase.Feature, invocation.span, "unsupported core feature detection: optional Darwin ARM64 features require a hosted detector")
    }
    present(try bool_macro_edit(invocation.span, target.supports_feature(feature), mut detail))
}

fn resolve_local_macro(read source: SourceFile, read local_macros: Map<List<u8>, List<LocalMacro>>,
    invocation: SyntaxNode): NodeId? throws CheckError {
    if invocation.operation.is_none() {
        let count = invocation.children.end - invocation.children.begin
        var index = 0u32
        var first = node(source.syntax, child(source.syntax, invocation, 0u32))
        while first.kind.is(NodeKind.Attribute) || first.kind.is(NodeKind.Visibility) {
            index += 1u32
            first = node(source.syntax, child(source.syntax, invocation, index))
        }
        if index + 2u32 != count { return none }
        let spelling = try name(source.bytes.as_slice(), source.syntax, first)
        let present(entries) = local_macros.get(spelling) else { return none }
        var matched: NodeId? = none
        for entry in entries.as_slice() {
            if entry.block_span.begin <= invocation.span.begin && invocation.span.end <= entry.block_span.end &&
                entry.def_span.end <= invocation.span.begin {
                matched = present(entry.declaration)
            }
        }
        return matched
    }
    let head = node(source.syntax, child(source.syntax, invocation, 0u32))
    if !head.kind.is(NodeKind.Name) { return none }
    let spelling = try name(source.bytes.as_slice(), source.syntax, head)
    let present(entries) = local_macros.get(spelling) else { return none }
    var matched: NodeId? = none
    for entry in entries.as_slice() {
        if entry.block_span.begin <= invocation.span.begin && invocation.span.end <= entry.block_span.end &&
            entry.def_span.end <= invocation.span.begin {
            matched = present(entry.declaration)
        }
    }
    matched
}

fn file_module_boundaries(read sources: List<SourceModule>, file: usize): List<(u32, usize)> throws CheckError {
    var boundaries = List<(u32, usize)>()
    boundaries.push((0u32, file))
    let source = source_file(sources, file)
    var pending = List<usize>()
    let root = file
    pending.push(root)
    while let present(owner) = pending.pop() {
        for declaration in try module_declarations(sources, owner) {
            let present(body) = declaration.body else { continue }
            let present(link) = declared_module(sources, owner, declaration.name) else { throw unsupported_reason(declaration.span, CheckReason.UnsupportedMacroOrigin) }
            let span = node(source.syntax, body).span
            boundaries.push((span.begin, link.index))
            boundaries.push((span.end, owner))
            pending.push(link.index)
        }
    }
    boundaries.sort_by_key(fn(read boundary: (u32, usize)): u32 { boundary.0 })
    boundaries
}

fn module_at_offset(read boundaries: List<(u32, usize)>, offset: u32): usize {
    let pos = boundaries.partition_point(fn(read boundary: (u32, usize)): bool { boundary.0 <= offset })
    if pos == 0usize { boundaries[0usize].1 } else { boundaries[pos - 1usize].1 }
}

fn macro_reference_scopes(read sources: List<SourceModule>, file: usize, read origins: [Origin]): List<(u32, usize)> throws CheckError {
    var references = List<(u32, usize)>()
    var boundaries = List<(u32, usize)>()
    var boundary_file: usize? = none
    for origin in origins {
        if !origin.reference { continue }
        let authored = origin.spelling
        let present(site) = origin.invocation else { throw unsupported_reason(authored, CheckReason.UnsupportedMacroOrigin) }
        if site.source as usize != file { throw unsupported_reason(site, CheckReason.UnsupportedMacroOrigin) }
        // A macro from another file resolves its names in that file's modules.
        let declared_in = authored.source as usize
        let cached = if let present(found) = boundary_file { found == declared_in } else { false }
        if !cached {
            boundaries = try file_module_boundaries(sources, declared_in)
            boundary_file = present(declared_in)
        }
        references.push((origin.start as u32, module_at_offset(boundaries, authored.begin)))
    }
    references
}

fn find_nominal_field_visibility(read sources: List<SourceModule>, type_scope: usize,
    read type_name: [u8], read field_name: [u8]): ModuleVisibility? throws CheckError {
    let owner = source_file(sources, type_scope)
    let parsed = read owner.syntax
    let bytes = owner.bytes.as_slice()
    for decl in sources[type_scope].items.as_slice() {
        let item = node(parsed, decl.id)
        if !item.kind.is(NodeKind.Product) && !item.kind.is(NodeKind.Union) { continue }
        var matched_type = false
        for pos in item.children.begin + decl.offset..item.children.end {
            let part = node(parsed, parsed.children[pos as usize])
            if part.kind.is(NodeKind.Visibility) || part.kind.is(NodeKind.Modifier) { continue }
            if part.kind.is(NodeKind.Name) {
                matched_type = (try name(bytes, parsed, part)).as_slice() == type_name
            }
            break
        }
        if !matched_type { continue }
        for pos in item.children.begin..item.children.end {
            let members = node(parsed, parsed.children[pos as usize])
            if !members.kind.is(NodeKind.Members) { continue }
            for fpos in members.children.begin..members.children.end {
                let field = node(parsed, parsed.children[fpos as usize])
                if !field.kind.is(NodeKind.FieldDeclaration) { continue }
                var vis = ModuleVisibility.Private
                for cpos in field.children.begin..field.children.end {
                    let part = node(parsed, parsed.children[cpos as usize])
                    if part.kind.is(NodeKind.Attribute) { continue }
                    if part.kind.is(NodeKind.Visibility) {
                        let raw = read bytes[part.span.begin as usize..part.span.end as usize]
                        if raw == b"pub" { vis = ModuleVisibility.Public }
                        else if raw == b"internal" { vis = ModuleVisibility.Internal }
                        else if raw.len() >= 3usize && read raw[0usize..3usize] == b"pub" { vis = ModuleVisibility.Parent }
                        continue
                    }
                    if part.kind.is(NodeKind.Name) {
                        if (try name(bytes, parsed, part)).as_slice() == field_name {
                            return present(vis)
                        }
                    }
                    break
                }
            }
        }
        return none
    }
    none
}

fn check_macro_captured_field_authority(read sources: List<SourceModule>, file: usize,
    read expansion: Expansion, read references: List<(u32, usize)>, mut detail: String): Unit throws CheckError {
    if expansion.origins.is_empty() { return }
    let expanded = nylon_syntax.parse(expansion.bytes.as_slice(), file as u32)
    let bytes = expansion.bytes.as_slice()
    var cached_boundaries = List<(u32, usize)>()
    for call_node in expanded.nodes.as_slice() {
        if !call_node.kind.is(NodeKind.Call) || call_node.children.end - call_node.children.begin < 2u32 { continue }
        let args = node(expanded, expanded.children[(call_node.children.end - 1u32) as usize])
        if !args.kind.is(NodeKind.Arguments) { continue }
        var has_named = false
        for apos in args.children.begin..args.children.end {
            if node(expanded, expanded.children[apos as usize]).kind.is(NodeKind.NamedArgument) {
                has_named = true
                break
            }
        }
        if !has_named { continue }
        var callee = node(expanded, child(expanded, call_node, 0u32))
        if callee.kind.is(NodeKind.GenericApply) && callee.children.end > callee.children.begin {
            callee = node(expanded, child(expanded, callee, 0u32))
        }
        if !callee.kind.is(NodeKind.Name) { continue }
        var target_scope_opt: usize? = none
        for entry in references.as_slice() {
            if entry.0 == callee.span.begin {
                target_scope_opt = present(entry.1)
                break
            }
        }
        if target_scope_opt.is_none() {
            let callee_begin = callee.span.begin as usize
            let cidx = expansion.origins.partition_point(fn(read o: Origin): bool {
                o.start <= callee_begin
            })
            if cidx > 0usize {
                let callee_origin = expansion.origins[cidx - 1usize]
                let origin_file = callee_origin.spelling.source as usize
                if callee_origin.invocation.is_present() && origin_file < sources.len() {
                    let mod_scope = if origin_file == file {
                        if cached_boundaries.is_empty() {
                            cached_boundaries = try file_module_boundaries(sources, file)
                        }
                        module_at_offset(cached_boundaries, callee_origin.spelling.begin)
                    } else {
                        let other_bounds = try file_module_boundaries(sources, origin_file)
                        module_at_offset(other_bounds, callee_origin.spelling.begin)
                    }
                    target_scope_opt = present(mod_scope)
                }
            }
        }
        let present(target_scope) = target_scope_opt else { continue }
        let type_spelling = try name(bytes, expanded, callee)
        for apos in args.children.begin..args.children.end {
            let arg = node(expanded, expanded.children[apos as usize])
            if !arg.kind.is(NodeKind.NamedArgument) || arg.children.end == arg.children.begin { continue }
            let field_node = node(expanded, child(expanded, arg, 0u32))
            if !field_node.kind.is(NodeKind.Name) { continue }
            let field_spelling = try name(bytes, expanded, field_node)
            let present(vis) = try find_nominal_field_visibility(sources, target_scope,
                type_spelling.as_slice(), field_spelling.as_slice()) else { continue }
            if vis.exported() { continue }
            let field_begin = field_node.span.begin as usize
            let origin_idx = expansion.origins.partition_point(fn(read o: Origin): bool {
                o.start <= field_begin
            })
            if origin_idx == 0usize { continue }
            let origin = expansion.origins[origin_idx - 1usize]
            if origin.invocation.is_none() { continue }
            let origin_file = origin.spelling.source as usize
            if origin_file >= sources.len() { continue }
            let field_module = if origin_file == file {
                if cached_boundaries.is_empty() {
                    cached_boundaries = try file_module_boundaries(sources, file)
                }
                module_at_offset(cached_boundaries, origin.spelling.begin)
            } else {
                let other_bounds = try file_module_boundaries(sources, origin_file)
                module_at_offset(other_bounds, origin.spelling.begin)
            }
            if !visible_at(sources, target_scope, field_module, vis) {
                let delta = (field_node.span.begin as usize - origin.start) as u32
                let field_span = if delta == 0u32 { origin.spelling } else {
                    let b = origin.spelling.begin + delta
                    let len = field_node.span.end - field_node.span.begin
                    let e = if b + len <= origin.spelling.end { b + len } else { origin.spelling.end }
                    if b <= origin.spelling.end { Span(origin.spelling.source, b, e) } else { origin.spelling }
                }
                detail.push_str("private or restricted field '")
                detail.push_str(String.from_utf8_lossy(field_spelling.as_slice()).as_text())
                detail.push_str("' is inaccessible")
                throw CheckError(CheckPhase.Name, field_span, "private or restricted field is inaccessible")
            }
        }
    }
}

pub fn expand_modules(read sources: List<SourceModule>, read mounts: List<Map<List<u8>, usize>>,
    read libraries: Map<List<u8>, usize>, read feature_sets: List<List<String>>,
    debug_assertions: bool, mut detail: String): List<(Expansion, List<(u32, usize)>)?> throws CheckError {
    var calls = List<List<SyntaxNode>>()
    var local_macros_per_source = List<Map<List<u8>, List<LocalMacro>>>()
    var removed_defs_per_source = List<List<Span>>()
    var file_edits = with_capacity<List<Edit>>(sources.len())
    for _ in 0usize..sources.len() { file_edits.push(List<Edit>()) }
    var has_calls = false
    let no_features = List<String>()
    for index in 0usize..sources.len() {
        let scope = read sources[index]
        let source = source_file(sources, index)
        var found = List<SyntaxNode>()
        var local_macros = Map<List<u8>, List<LocalMacro>>()
        var removed_defs = List<Span>()
        let features = if scope.package_index < feature_sets.len() { read feature_sets[scope.package_index] }
            else { read no_features }
        for declaration in scope.items.as_slice() {
            let item = node(source.syntax, declaration.id)
            if declaration.offset != 0u32 {
                try append_derives(source, scope.items, item, mut file_edits[scope.file], mut detail)
            }
            append_member_extension(source, item, mut file_edits[scope.file])
            if item.kind.is(NodeKind.MacroDefinition) {
                try validate_macro(source, item, mut detail)
            } else if item.kind.is(NodeKind.MacroInvocation) {
                found.push(item)
            } else if item.kind.is(NodeKind.Extension) {
                try append_member_assembly(source, item, features, debug_assertions, scope.target_facts(), mut found, mut local_macros, mut removed_defs, mut detail)
            } else if item.kind.is(NodeKind.Function) || item.kind.is(NodeKind.Constructor) ||
                item.kind.is(NodeKind.Constant) || item.kind.is(NodeKind.Static) {
                try walk_node_macros(source, declaration.id, item.span, mut found, mut local_macros, mut removed_defs, mut detail)
            }
        }
        found.sort_by_key(fn(read invocation: SyntaxNode): u32 { invocation.span.begin })
        has_calls = has_calls || !found.is_empty() || !removed_defs.is_empty()
        calls.push(take found)
        local_macros_per_source.push(take local_macros)
        removed_defs_per_source.push(take removed_defs)
    }
    for edits in file_edits.as_slice() { has_calls = has_calls || !edits.is_empty() }
    var expansions = List<(Expansion, List<(u32, usize)>)?>()
    if !has_calls {
        for _ in 0usize..sources.len() { expansions.push(none) }
        return expansions
    }
    var macro_store = TypeStore.new()
    macro_store.intern_generic_params()
    let (scopes, _) = try collect_scopes(mut macro_store, sources, mounts, libraries, true)
    var file_assembly = with_capacity<List<Span>>(sources.len())
    var item_macros = Map<usize, Map<List<u8>, NodeId>>()
    let no_macros = Map<List<u8>, NodeId>()
    for _ in 0usize..sources.len() {
        file_assembly.push(List<Span>())
    }
    for index in 0usize..sources.len() {
        let source = source_file(sources, index)
        for def_span in removed_defs_per_source[index].as_slice() {
            file_edits[sources[index].file].push(try empty_macro_edit(def_span, mut detail))
        }
        if calls[index].is_empty() { continue }
        for invocation in calls[index].as_slice() {
            let builtin = nylon_syntax.assembly.candidate(source.bytes.as_slice(), source.syntax, invocation)
            if builtin.is_none(), let present(local_decl) = try resolve_local_macro(source, local_macros_per_source[index], invocation) {
                let edit = match take capture nylon_syntax.macros.expand_invocation(source.bytes.as_slice(), source.syntax,
                    node(source.syntax, local_decl), source.bytes.as_slice(), source.syntax, invocation, mut detail, no_macros) {
                    success(edit) => take edit,
                    failure(error) => { throw macro_error(error) }
                }
                file_edits[sources[index].file].push(take edit)
                continue
            }
            if builtin.is_none() {
                let feat_opt = try feature_detector_edit(source.bytes.as_slice(), source.syntax, invocation, sources[index].target_facts(), mut detail)
                match take feat_opt {
                    present(edit) => {
                        file_edits[sources[index].file].push(take edit)
                        continue
                    },
                    none => {}
                }
            }
            let present(target) = try invocation_target(sources, scopes, mounts[sources[index].package_index], libraries, index,
                invocation, builtin.is_present(), mut detail) else {
                if let present(arguments) = try select_assembly(source, source.bytes.as_slice(), source.syntax, invocation, builtin.or_panic(), sources[index].target_facts()) {
                    file_assembly[sources[index].file].push(arguments)
                }
                continue
            }
            let owner = source_file(sources, target.module_index)
            let scope = target.module_index
            let item_macro = invocation.operation.is_none() && sources[index].file == sources[scope].file
            if item_macro && !item_macros.contains_key(scope) {
                var definitions = Map<List<u8>, NodeId>()
                let macros = read scopes[scope].macros
                var names = macros.keys()
                while let present(spelling) = names.next() {
                    let declaration = macros.get(spelling).or_panic().declaration
                    let _ = definitions.insert(spelling.as_slice().to_vec(), declaration)
                }
                let local_file_macros = read scopes[index].macros
                var local_names = local_file_macros.keys()
                while let present(spelling) = local_names.next() {
                    if !definitions.contains_key(spelling) {
                        let declaration = local_file_macros.get(spelling).or_panic().declaration
                        let _ = definitions.insert(spelling.as_slice().to_vec(), declaration)
                    }
                }
                let key = scope
                let _ = item_macros.insert(key, take definitions)
            }
            let locals = if item_macro { item_macros.get(scope).or_panic() } else { read no_macros }
            let edit = match take capture nylon_syntax.macros.expand_invocation(owner.bytes.as_slice(), owner.syntax,
                node(owner.syntax, target.declaration), source.bytes.as_slice(), source.syntax, invocation, mut detail, locals) {
                success(edit) => take edit,
                failure(error) => { throw macro_error(error) }
            }
            file_edits[sources[index].file].push(take edit)
        }
    }
    for edits in take file_edits {
        let assembly = read file_assembly[expansions.len()]
        if edits.is_empty() && assembly.is_empty() { expansions.push(none); continue }
        let source = source_file(sources, expansions.len())
        let expanded = match take capture nylon_syntax.macros.apply_with_assembly(source.bytes.as_slice(), take edits, assembly.as_slice()) {
            success(expanded) => take expanded,
            failure(error) => { throw macro_error(error) }
        }
        let expansion = expanded.or_panic()
        let references = try macro_reference_scopes(sources, expansions.len(), expansion.origins.as_slice())
        try check_macro_captured_field_authority(sources, expansions.len(), expansion, references, mut detail)
        expansions.push(present((take expansion, take references)))
    }
    expansions
}
