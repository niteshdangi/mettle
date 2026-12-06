import alloc.hash_map.Map
import alloc.string.String
import alloc.vec.{ List, with_capacity }
import core.iter.Iterator
import mettle_foundation.{ Phase, Span }
import mettle_syntax.{ NodeId, NodeKind, Parsed, SyntaxNode }
import mettle_syntax.macros.{ Edit, Expansion, ExpansionError, Origin, invocations }
import super.super.{ CheckError, CheckPhase, Declarations, MacroId, SourceFile, SourceModule, child, declared_module, implicit_module, imported_module, module_step, name, node, parent_scope, source_file, unsupported, inside_module }
import super.imports.{ collect_scopes, macro_binding }
import super.super.declaration.source_items.{ cfg_attribute, module_declarations }

fn invocation_target(read sources: List<SourceModule>, read declarations: List<Declarations>,
    read mounts: Map<List<u8>, usize>, read libraries: Map<List<u8>, usize>, from: usize,
    invocation: SyntaxNode, builtin: bool): MacroId? throws CheckError {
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
        if index != count - 2u32 && !builtin {
            throw CheckError(CheckPhase.Feature, invocation.span, "native item macro invocations must be unqualified")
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
    if !head.kind.is(NodeKind.Name) { throw unsupported(invocation.span) }
    let qualified = !components.is_empty()
    let selector = if qualified { components[0usize] } else { head }
    var scope = from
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
            scope = try module_step(sources, scope, from, link, invocation.span)
        }
    }
    let spelling = try name(bytes, parsed, selector)
    let present(link) = macro_binding(declarations, scope, spelling) else {
        if builtin { return none }
        throw CheckError(CheckPhase.Name, invocation.span, "unresolved or inaccessible macro invocation")
    }
    if !link.exported && !inside_module(sources, from, scope) {
        throw CheckError(CheckPhase.Name, invocation.span, "unresolved or inaccessible macro invocation")
    }
    if qualified && invocation.operation.is_none() {
        throw CheckError(CheckPhase.Feature, invocation.span, "native item macro invocations must be unqualified")
    }
    present(link.target)
}

fn macro_error(error: ExpansionError): CheckError {
    CheckError(if error.fault.unsupported() { CheckPhase.Feature } else { CheckPhase.Macro }, error.span, error.fault.message())
}

fn append_member_assembly(read source: SourceFile, item: SyntaxNode, read features: List<String>,
    debug_assertions: bool, mut calls: List<SyntaxNode>): Unit throws CheckError {
    let parsed = read source.syntax
    let bytes = source.bytes.as_slice()
    let members = node(parsed, child(parsed, item, item.children.end - item.children.begin - 1u32))
    if !members.kind.is(NodeKind.Members) { return }
    for index in members.children.begin..members.children.end {
        let id = parsed.children[index as usize]
        let member = node(parsed, id)
        if !member.kind.is(NodeKind.Function) && !member.kind.is(NodeKind.Constructor) { continue }
        var pending = List<NodeId>()
        var found = List<SyntaxNode>()
        var local_definition: Span? = none
        pending.push(id)
        while let present(next) = pending.pop() {
            let part = node(parsed, next)
            if part.kind.is(NodeKind.MacroDefinition) {
                local_definition = present(part.span)
            } else if part.kind.is(NodeKind.MacroInvocation) {
                if part.operation.is_present() && mettle_syntax.assembly.candidate(bytes, parsed, part).is_present() {
                    found.push(part)
                }
            } else {
                var reverse = part.children.end
                while reverse > part.children.begin {
                    reverse -= 1u32
                    let nested = parsed.children[reverse as usize]
                    pending.push(nested)
                }
            }
        }
        if found.is_empty() { continue }
        var active = true
        for offset in 0u32..(member.children.end - member.children.begin) {
            let attribute = node(parsed, child(parsed, member, offset))
            if !attribute.kind.is(NodeKind.Attribute) { break }
            let identifier = node(parsed, child(parsed, attribute, 0u32))
            if read bytes[identifier.span.begin as usize..identifier.span.end as usize] == b"cfg" {
                let included = try cfg_attribute(bytes, parsed, attribute, features, debug_assertions)
                active = active && included
            }
        }
        if !active { continue }
        if let present(span) = local_definition {
            throw CheckError(CheckPhase.Feature, span, "native macro expansion requires file-level definitions")
        }
        calls.append(mut found)
    }
}

fn select_assembly(read bytes: [u8], read parsed: Parsed, invocation: SyntaxNode,
    call: mettle_syntax.assembly.AssemblyCall): Span throws CheckError {
    if call.attributed {
        throw CheckError(CheckPhase.Feature, call.span, "attributes on global assembly are not implemented")
    }
    let arguments = mettle_syntax.assembly.arguments(bytes, parsed, call)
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
    let path = node(parsed, child(parsed, invocation, 0u32))
    let leaf = if path.kind.is(NodeKind.Field) { node(parsed, child(parsed, path, 1u32)) } else { path }
    if invocation.operation.is_none() ||
        (try name(bytes, parsed, leaf)).as_slice() != b"asm" {
        throw CheckError(CheckPhase.Feature, call.span, "native global and naked assembly are not supported")
    }
    call.arguments
}

fn macro_reference_scopes(read sources: List<SourceModule>, file: usize, read origins: [Origin]): List<(u32, usize)> throws CheckError {
    var references = List<(u32, usize)>()
    var boundaries = List<(u32, usize)>()
    for origin in origins {
        if !origin.reference { continue }
        let authored = origin.spelling
        let present(site) = origin.invocation else { throw unsupported(authored) }
        if authored.source as usize != file || site.source as usize != file {
            throw unsupported(site)
        }
        if boundaries.is_empty() {
            boundaries.push((0u32, file))
            let source = source_file(sources, file)
            var pending = List<usize>()
            let root = file
            pending.push(root)
            while let present(owner) = pending.pop() {
                for declaration in try module_declarations(sources, owner) {
                    let present(body) = declaration.body else { continue }
                    let present(link) = declared_module(sources, owner, declaration.name) else { throw unsupported(declaration.span) }
                    let span = node(source.syntax, body).span
                    boundaries.push((span.begin, link.index))
                    boundaries.push((span.end, owner))
                    pending.push(link.index)
                }
            }
            boundaries.sort_by_key(fn(read boundary: (u32, usize)): u32 { boundary.0 })
        }
        let spelling = boundaries.partition_point(fn(read boundary: (u32, usize)): bool { boundary.0 <= authored.begin })
        references.push((origin.start as u32, boundaries[spelling - 1usize].1))
    }
    references
}

pub fn expand_modules(read sources: List<SourceModule>, read mounts: List<Map<List<u8>, usize>>,
    read libraries: Map<List<u8>, usize>, read feature_sets: List<List<String>>,
    debug_assertions: bool, mut detail: String): List<(Expansion, List<(u32, usize)>)?> throws CheckError {
    var calls = List<List<SyntaxNode>>()
    var has_calls = false
    let no_features = List<String>()
    for index in 0usize..sources.len() {
        let scope = read sources[index]
        let source = source_file(sources, index)
        var active = List<NodeId>()
        for item in scope.items.as_slice() { active.push(item.id) }
        var found = match take capture invocations(source.syntax, active.as_slice()) {
            success(found) => take found,
            failure(error) => { throw macro_error(error) }
        }
        let features = if scope.package_index < feature_sets.len() { read feature_sets[scope.package_index] }
            else { read no_features }
        for declaration in scope.items.as_slice() {
            let item = node(source.syntax, declaration.id)
            if item.kind.is(NodeKind.Extension) {
                try append_member_assembly(source, item, features, debug_assertions, mut found)
            }
        }
        found.sort_by_key(fn(read invocation: SyntaxNode): u32 { invocation.span.begin })
        has_calls = has_calls || !found.is_empty()
        calls.push(take found)
    }
    var expansions = List<(Expansion, List<(u32, usize)>)?>()
    if !has_calls {
        for _ in 0usize..sources.len() { expansions.push(none) }
        return expansions
    }
    let (scopes, _) = try collect_scopes(sources, mounts, libraries, true)
    var file_edits = with_capacity<List<Edit>>(sources.len())
    var file_assembly = with_capacity<List<Span>>(sources.len())
    var item_macros = Map<usize, Map<List<u8>, NodeId>>()
    let no_macros = Map<List<u8>, NodeId>()
    for _ in 0usize..sources.len() {
        file_edits.push(List<Edit>())
        file_assembly.push(List<Span>())
    }
    for index in 0usize..sources.len() {
        if calls[index].is_empty() { continue }
        let source = source_file(sources, index)
        for invocation in calls[index].as_slice() {
            let builtin = mettle_syntax.assembly.candidate(source.bytes.as_slice(), source.syntax, invocation)
            let present(target) = try invocation_target(sources, scopes, mounts[sources[index].package_index], libraries, index,
                invocation, builtin.is_present()) else {
                let arguments = try select_assembly(source.bytes.as_slice(), source.syntax, invocation, builtin.or_panic())
                file_assembly[sources[index].file].push(arguments)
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
                let key = scope
                let _ = item_macros.insert(key, take definitions)
            }
            let locals = if item_macro { item_macros.get(scope).or_panic() } else { read no_macros }
            let edit = match take capture mettle_syntax.macros.expand_invocation(owner.bytes.as_slice(), owner.syntax,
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
        let expanded = match take capture mettle_syntax.macros.apply_with_assembly(source.bytes.as_slice(), take edits, assembly.as_slice()) {
            success(expanded) => take expanded,
            failure(error) => { throw macro_error(error) }
        }
        let expansion = expanded.or_panic()
        let references = try macro_reference_scopes(sources, expansions.len(), expansion.origins.as_slice())
        expansions.push(present((take expansion, take references)))
    }
    expansions
}
