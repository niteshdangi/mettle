import alloc.hash_map.Map
import alloc.vec.List
import core.iter.Iterator
import nylon_foundation.Span
import nylon_syntax.{ NodeKind, SyntaxNode }
import nylon_types.TypeStore
import super.super.{ CheckError, CheckPhase, Constant, Declarations, FunctionDeclaration, Imported, MacroId, MacroLink, ModuleVisibility, NominalType, SourceModule, child, collect, declared_module, inside_module, implicit_module, imported_module, mounted_module, name, node, parent_scope, source_file, visible_at }

internal fn macro_binding(read declarations: List<Declarations>, scope: usize, read spelling: List<u8>): MacroLink? {
    if let present(target) = declarations[scope].macros.get(spelling) {
        return present(MacroLink(*target, target.exported, false, false))
    }
    if let present(binding) = declarations[scope].imports.get(spelling) { return binding.macro_link }
    none
}

// A 'pub parent' macro is visible from the parent of the module that defines it.
internal fn parent_macro_access(read sources: List<SourceModule>, link: MacroLink, from: usize, scope: usize): bool {
    if !link.target.parent_visible || link.target.module_index != scope { return false }
    let present(parent) = sources[scope].parent else { return false }
    inside_module(sources, from, parent)
}

fn macro_target(read sources: List<SourceModule>, read declarations: List<Declarations>,
    scope: usize, from: usize, read spelling: List<u8>): MacroId? {
    let present(link) = macro_binding(declarations, scope, spelling) else { return none }
    if !link.denied && (link.exported || inside_module(sources, from, scope) || parent_macro_access(sources, link, from, scope)) {
        present(link.target)
    } else { none }
}

internal fn import_scope(read sources: List<SourceModule>, read declarations: List<Declarations>,
    read mounts: Map<List<u8>, usize>,
    read libraries: Map<List<u8>, usize>, from: usize,
    path: SyntaxNode, end: u32, macro_paths: bool = false): usize? throws CheckError {
    let source = source_file(sources, from)
    let parsed = read source.syntax
    let bytes = source.bytes.as_slice()
    var scope = from
    var relative = true
    for index in path.children.begin..end {
        let component = node(parsed, parsed.children[index as usize])
        let spelling = try name(bytes, parsed, component)
        let raw = read bytes[component.span.begin as usize..component.span.end as usize]
        if index == path.children.begin {
            if let present(mount) = implicit_module(sources, declarations, from, mounts, libraries, spelling) {
                scope = mount
                relative = false
                continue
            }
            if raw == b"self" { continue }
        }
        if relative && raw == b"super" {
            scope = try parent_scope(sources, scope, path.span)
            continue
        }
        let first = relative
        relative = false
        var link = if let present(link) = declared_module(sources, scope, spelling) {
            present(link)
        } else { imported_module(declarations, scope, spelling) }
        // Macro discovery also reads an import path from the package root.
        if macro_paths && first && link.is_none() {
            var root = from
            while let present(parent) = sources[root].parent { root = parent }
            link = declared_module(sources, root, spelling)
            if link.is_present() { scope = root }
        }
        let present(link) = link else { return none }
        if !visible_at(sources, scope, from, link.visibility) { return none }
        scope = link.index
    }
    present(scope)
}

fn import_binding(read sources: List<SourceModule>, mut declarations: List<Declarations>,
    read constants: List<Constant>,
    read mounts: Map<List<u8>, usize>, read libraries: Map<List<u8>, usize>, from: usize, scope: usize, bare: bool,
    selector: SyntaxNode, renamed: SyntaxNode?, exported: bool,
    origin: u32, span: Span): (bool, bool) throws CheckError {
    let source = source_file(sources, from)
    let spelling = try name(source.bytes.as_slice(), source.syntax, selector)
    var namespace: usize? = none
    var function: FunctionDeclaration? = none
    var nominal: NominalType? = none
    var constant: usize? = none
    var namespace_public = true
    var function_public = true
    var nominal_public = true
    var constant_public = true
    let accessible = inside_module(sources, from, scope)
    if bare {
        namespace = mounted_module(sources, from, mounts, libraries, spelling)
    }
    if namespace.is_none() {
        if let present(link) = declared_module(sources, scope, spelling) {
            if visible_at(sources, scope, from, link.visibility) {
                namespace = present(link.index)
                namespace_public = if let ModuleVisibility.Public = link.visibility { true } else { false }
            }
        } else if let present(imported) = declarations[scope].imports.get(spelling) {
            if imported.namespace_exported || accessible {
                namespace = imported.namespace
                namespace_public = imported.namespace_public_target
            }
        }
    }
    if let present(index) = declarations[scope].names.get(spelling) {
        let visibility = declarations[scope].function_headers[*index].visibility
        function_public = visibility.exported()
        if visible_at(sources, scope, from, visibility) {
            function = present(FunctionDeclaration(scope, *index))
        }
    } else if let present(imported) = declarations[scope].imports.get(spelling) {
        let imported = *imported
        if accessible || imported.function_exported {
            if let present(target) = imported.function {
                function = present(target)
                function_public = declarations[target.module_index].function_headers[target.index].visibility.exported()
            }
        }
    }
    if let present(target) = declarations[scope].type_names.get(spelling) {
        let visibility = target.visibility(declarations)
        nominal_public = visibility.exported()
        if visible_at(sources, scope, from, visibility) { nominal = present(*target) }
    } else if let present(imported) = declarations[scope].imports.get(spelling) {
        let binding = *imported
        if accessible || binding.nominal_exported {
            if let present(target) = binding.nominal {
                nominal = present(target)
                nominal_public = target.visibility(declarations).exported()
            }
        }
    }
    if let present(index) = declarations[scope].constant_names.get(spelling) {
        let visibility = constants[*index].visibility
        constant_public = visibility.exported()
        if visible_at(sources, scope, from, visibility) { constant = present(*index) }
    } else if let present(imported) = declarations[scope].imports.get(spelling) {
        if (accessible || imported.constant_exported), let present(index) = imported.constant {
            constant = present(index)
            constant_public = constants[index].visibility.exported()
        }
    }
    let macro_definition = macro_target(sources, declarations, scope, from, spelling)
    var denied_macro: MacroLink? = none
    if namespace.is_none() && function.is_none() && nominal.is_none() && constant.is_none() && macro_definition.is_none() {
        if let present(hidden) = macro_binding(declarations, scope, spelling) {
            if exported {
                throw CheckError(CheckPhase.Name, span, "cannot reexport private or restricted item")
            }
            denied_macro = present(hidden)
        } else {
            return (false, false)
        }
    }
    if exported, let present(target) = macro_definition, !target.exported {
        throw CheckError(CheckPhase.Name, span, "cannot reexport private or restricted item")
    }
    if exported && ((namespace.is_present() && !namespace_public) || (function.is_present() && !function_public) ||
                    (nominal.is_present() && !nominal_public) || (constant.is_present() && !constant_public)) {
        throw CheckError(CheckPhase.Name, span, "cannot reexport private or restricted item")
    }
    let bound = if let present(renaming) = renamed {
        try name(source.bytes.as_slice(), source.syntax, node(source.syntax, child(source.syntax, renaming, 0)))
    } else { take spelling }
    var binding = if let present(previous) = declarations[from].imports.get(bound) {
        *previous
    } else { Imported(none, none, none, none, 0u32, 0u32, 0u32, 0u32, false, false, false, false, false, none, 0u32) }
    var changed = false
    if let present(target) = namespace {
        let conflict = if let present(prior) = binding.namespace {
            binding.namespace_origin < 4294967294u32 && (binding.namespace_origin != origin || prior != target)
        } else { sources[from].modules.contains_key(bound) }
        if conflict { throw CheckError(CheckPhase.Name, span, "duplicate explicit import binding") }
        changed = binding.namespace.is_none() || binding.namespace_origin >= 4294967294u32
        binding.namespace = present(target)
        binding.namespace_origin = origin
        binding.namespace_exported = exported
        binding.namespace_public_target = namespace_public
    }
    if let present(target) = function {
        let conflict = if let present(prior) = binding.function {
            binding.function_origin < 4294967294u32 &&
                (binding.function_origin != origin || prior.module_index != target.module_index || prior.index != target.index)
        } else { (binding.constant.is_present() && binding.constant_origin < 4294967294u32) ||
            declarations[from].names.contains_key(bound) || declarations[from].constant_names.contains_key(bound) }
        if conflict { throw CheckError(CheckPhase.Name, span, "duplicate explicit import binding") }
        changed = changed || binding.function.is_none() || binding.function_origin >= 4294967294u32
        binding.function = present(target)
        binding.function_origin = origin
        binding.function_exported = exported
    }
    if let present(target) = nominal {
        let conflict = if let present(prior) = binding.nominal {
            binding.nominal_origin < 4294967294u32 && (binding.nominal_origin != origin || !prior.is(target))
        } else { declarations[from].type_names.contains_key(bound) }
        if conflict { throw CheckError(CheckPhase.Name, span, "duplicate explicit import binding") }
        changed = changed || binding.nominal.is_none() || binding.nominal_origin >= 4294967294u32
        binding.nominal = present(target)
        binding.nominal_origin = origin
        binding.nominal_exported = exported
    }
    if let present(target) = constant {
        let conflict = if let present(prior) = binding.constant {
            binding.constant_origin < 4294967294u32 && (binding.constant_origin != origin || prior != target)
        } else { (binding.function.is_present() && binding.function_origin < 4294967294u32) ||
            declarations[from].names.contains_key(bound) || declarations[from].constant_names.contains_key(bound) }
        if conflict { throw CheckError(CheckPhase.Name, span, "duplicate explicit import binding") }
        changed = changed || binding.constant.is_none() || binding.constant_origin >= 4294967294u32
        binding.constant = present(target)
        binding.constant_origin = origin
        binding.constant_exported = exported
    }
    if let present(target) = macro_definition {
        // Resolve import ambiguity at the use site. Keep the first target
        // stable across fixed-point iterations, even for conflicting aliases.
        if declarations[from].macros.contains_key(bound) {
            throw CheckError(CheckPhase.Name, span, "duplicate explicit import binding")
        }
        let inherited = if let present(link) = macro_binding(declarations, scope,
            try name(source.bytes.as_slice(), source.syntax, selector)) { link.ambiguous } else { false }
        if let present(prior) = binding.macro_link {
            if !prior.ambiguous && (inherited || prior.target.module_index != target.module_index ||
                prior.target.declaration.index != target.declaration.index) {
                binding.macro_link = present(MacroLink(prior.target, prior.exported, true, prior.denied))
                changed = true
            }
        } else {
            binding.macro_origin = origin
            binding.macro_link = present(MacroLink(target, exported, inherited, false))
            changed = true
        }
    } else if let present(hidden) = denied_macro {
        if binding.macro_link.is_none() {
            binding.macro_origin = origin
            binding.macro_link = present(MacroLink(hidden.target, false, hidden.ambiguous, true))
            changed = true
        }
    }
    if changed { let _ = declarations[from].imports.insert(take bound, take binding) }
    (true, changed)
}

fn import_glob(read sources: List<SourceModule>, mut declarations: List<Declarations>,
    read constants: List<Constant>, from: usize, scope: usize, exported: bool): bool {
    let accessible = inside_module(sources, from, scope)
    var mod_entries = List<(List<u8>, usize, bool)>()
    {
        var keys = sources[scope].modules.keys()
        while let present(key) = keys.next() {
            let link = *sources[scope].modules.get(key).or_panic()
            let is_pub = if let ModuleVisibility.Public = link.visibility { true } else { false }
            if visible_at(sources, scope, from, link.visibility) && (!exported || is_pub) {
                mod_entries.push((key.as_slice().to_vec(), link.index, is_pub))
            }
        }
    }
    var fn_entries = List<(List<u8>, FunctionDeclaration)>()
    {
        var keys = declarations[scope].names.keys()
        while let present(key) = keys.next() {
            let idx = *declarations[scope].names.get(key).or_panic()
            let vis = declarations[scope].function_headers[idx].visibility
            if visible_at(sources, scope, from, vis) && (!exported || vis.exported()) {
                fn_entries.push((key.as_slice().to_vec(), FunctionDeclaration(scope, idx)))
            }
        }
    }
    var type_entries = List<(List<u8>, NominalType)>()
    {
        var keys = declarations[scope].type_names.keys()
        while let present(key) = keys.next() {
            let target = *declarations[scope].type_names.get(key).or_panic()
            let vis = target.visibility(declarations)
            if visible_at(sources, scope, from, vis) && (!exported || vis.exported()) {
                type_entries.push((key.as_slice().to_vec(), target))
            }
        }
    }
    var const_entries = List<(List<u8>, usize)>()
    {
        var keys = declarations[scope].constant_names.keys()
        while let present(key) = keys.next() {
            let idx = *declarations[scope].constant_names.get(key).or_panic()
            let vis = constants[idx].visibility
            if visible_at(sources, scope, from, vis) && (!exported || vis.exported()) {
                const_entries.push((key.as_slice().to_vec(), idx))
            }
        }
    }
    var changed = false
    for entry in take mod_entries {
        let (bound, target, is_pub) = take entry
        if sources[from].modules.contains_key(bound) { continue }
        var binding = if let present(prev) = declarations[from].imports.get(bound) { *prev }
            else { Imported(none, none, none, none, 0u32, 0u32, 0u32, 0u32, false, false, false, false, false, none, 0u32) }
        var updated = false
        if let present(prior) = binding.namespace {
            if binding.namespace_origin >= 4294967294u32 && prior != target && binding.namespace_origin != 4294967295u32 {
                binding.namespace_origin = 4294967295u32
                updated = true
            }
        } else {
            binding.namespace = present(target)
            binding.namespace_origin = 4294967294u32
            binding.namespace_exported = exported
            binding.namespace_public_target = is_pub
            updated = true
        }
        if updated {
            let _ = declarations[from].imports.insert(take bound, take binding)
            changed = true
        }
    }
    for (bound, target) in take fn_entries {
        if declarations[from].names.contains_key(bound) || declarations[from].constant_names.contains_key(bound) { continue }
        var binding = if let present(prev) = declarations[from].imports.get(bound) { *prev }
            else { Imported(none, none, none, none, 0u32, 0u32, 0u32, 0u32, false, false, false, false, false, none, 0u32) }
        if binding.constant.is_present() && binding.constant_origin < 4294967294u32 { continue }
        var updated = false
        if let present(prior) = binding.function {
            if binding.function_origin >= 4294967294u32 &&
                (prior.module_index != target.module_index || prior.index != target.index) &&
                binding.function_origin != 4294967295u32 {
                binding.function_origin = 4294967295u32
                updated = true
            }
        } else {
            binding.function = present(target)
            binding.function_origin = 4294967294u32
            binding.function_exported = exported
            updated = true
        }
        if updated {
            let _ = declarations[from].imports.insert(take bound, take binding)
            changed = true
        }
    }
    for (bound, target) in take type_entries {
        if declarations[from].type_names.contains_key(bound) { continue }
        var binding = if let present(prev) = declarations[from].imports.get(bound) { *prev }
            else { Imported(none, none, none, none, 0u32, 0u32, 0u32, 0u32, false, false, false, false, false, none, 0u32) }
        var updated = false
        if let present(prior) = binding.nominal {
            if binding.nominal_origin >= 4294967294u32 && !prior.is(target) && binding.nominal_origin != 4294967295u32 {
                binding.nominal_origin = 4294967295u32
                updated = true
            }
        } else {
            binding.nominal = present(target)
            binding.nominal_origin = 4294967294u32
            binding.nominal_exported = exported
            updated = true
        }
        if updated {
            let _ = declarations[from].imports.insert(take bound, take binding)
            changed = true
        }
    }
    for (bound, target) in take const_entries {
        if declarations[from].names.contains_key(bound) || declarations[from].constant_names.contains_key(bound) { continue }
        var binding = if let present(prev) = declarations[from].imports.get(bound) { *prev }
            else { Imported(none, none, none, none, 0u32, 0u32, 0u32, 0u32, false, false, false, false, false, none, 0u32) }
        if binding.function.is_present() && binding.function_origin < 4294967294u32 { continue }
        var updated = false
        if let present(prior) = binding.constant {
            if binding.constant_origin >= 4294967294u32 && prior != target && binding.constant_origin != 4294967295u32 {
                binding.constant_origin = 4294967295u32
                updated = true
            }
        } else {
            binding.constant = present(target)
            binding.constant_origin = 4294967294u32
            binding.constant_exported = exported
            updated = true
        }
        if updated {
            let _ = declarations[from].imports.insert(take bound, take binding)
            changed = true
        }
    }
    let _ = accessible
    changed
}

fn resolve_imports(read sources: List<SourceModule>, mut declarations: List<Declarations>,
    read constants: List<Constant>,
    read mounts: Map<List<u8>, usize>, read libraries: Map<List<u8>, usize>, from: usize, macro_paths: bool): (bool, Span?) throws CheckError {
    let source = source_file(sources, from)
    let parsed = read source.syntax
    let bytes = source.bytes.as_slice()
    var changed = false
    var unresolved: Span? = none
    for index in 0usize..declarations[from].import_items.len() {
        let declaration = declarations[from].import_items[index]
        let item = node(parsed, declaration.id)
        let path = node(parsed, child(parsed, item, declaration.offset))
        if path.children.begin < path.children.end {
            let head_seg = node(parsed, child(parsed, path, 0u32))
            if read bytes[head_seg.span.begin as usize..head_seg.span.end as usize] == b"package" {
                throw CheckError(CheckPhase.Name, item.span, "'package' is not a path head; use the package name `main` instead")
            }
        }
        if item.children.end - item.children.begin > declaration.offset + 1u32 {
            let selection = node(parsed, child(parsed, item, declaration.offset + 1u32))
            if selection.kind.is(NodeKind.ImportGlob) {
                let present(scope) = try import_scope(sources, declarations, mounts, libraries, from, path, path.children.end, macro_paths) else {
                    if unresolved.is_none() { unresolved = present(item.span) }
                    continue
                }
                if import_glob(sources, mut declarations, constants, from, scope, declaration.exported) { changed = true }
                continue
            }
            if selection.kind.is(NodeKind.ImportGroup) {
                let present(scope) = try import_scope(sources, declarations, mounts, libraries, from, path, path.children.end, macro_paths) else {
                    if unresolved.is_none() {
                        let entry = node(parsed, parsed.children[selection.children.begin as usize])
                        unresolved = present(node(parsed, child(parsed, entry, 0u32)).span)
                    }
                    continue
                }
                for index in selection.children.begin..selection.children.end {
                    let entry = node(parsed, parsed.children[index as usize])
                    let renamed = if entry.children.end - entry.children.begin == 2u32 {
                        present(node(parsed, child(parsed, entry, 1)))
                    } else { none }
                    let (found, added) = try import_binding(sources, mut declarations, constants, mounts, libraries, from, scope, false,
                        node(parsed, child(parsed, entry, 0)), renamed, declaration.exported, item.span.begin, entry.span)
                    changed = changed || added
                    if !found && unresolved.is_none() { unresolved = present(node(parsed, child(parsed, entry, 0u32)).span) }
                }
                continue
            }
        }
        let end = path.children.end - 1u32
        let present(scope) = try import_scope(sources, declarations, mounts, libraries, from, path, end, macro_paths) else {
            if unresolved.is_none() { unresolved = present(item.span) }
            continue
        }
        let renamed = if item.children.end - item.children.begin > declaration.offset + 1u32 {
            present(node(parsed, child(parsed, item, declaration.offset + 1u32)))
        } else { none }
        let (found, added) = try import_binding(sources, mut declarations, constants, mounts, libraries, from, scope, end == path.children.begin,
            node(parsed, parsed.children[end as usize]), renamed, declaration.exported, item.span.begin, item.span)
        changed = changed || added
        if !found && unresolved.is_none() { unresolved = present(item.span) }
    }
    (changed, unresolved)
}

internal fn collect_scopes(mut store: TypeStore, read sources: List<SourceModule>, read mounts: List<Map<List<u8>, usize>>,
    read libraries: Map<List<u8>, usize>, macro_only: bool): (List<Declarations>, List<Constant>) throws CheckError {
    var declarations = List<Declarations>()
    var constant_items = List<Constant>()
    var static_count = 0usize
    for index in 0usize..sources.len() {
        declarations.push(try collect(mut store, sources, index, mut constant_items, mut static_count, mounts[sources[index].package_index], libraries, macro_only))
    }
    while true {
        var changed = false
        var unresolved: Span? = none
        for index in 0usize..sources.len() {
            let (added, missing) = try resolve_imports(sources, mut declarations, constant_items, mounts[sources[index].package_index], libraries, index, macro_only)
            changed = changed || added
            if unresolved.is_none() { unresolved = missing }
        }
        if !changed {
            if !macro_only, let present(span) = unresolved {
                throw CheckError(CheckPhase.Name, span, "unresolved or inaccessible import")
            }
            break
        }
    }
    (take declarations, take constant_items)
}
