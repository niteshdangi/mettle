import std.{ path }
import alloc.vec.{ List }
import super.super.symbols.{ ImportEntry, InitKind, SymbolIndex, SymbolKind }
import super.{ LspSession, Target, Workspace }
import super.paths.{ join_fs_path, normalize_path_key, path_parent_dir, path_stem, trim_ascii }
import super.protocol_replies.{ owned }
import super.receiver_resolution.{ resolve_expr_type }
import super.type_text.{ push_unique_target, split_type_parts, strip_type_modifiers, substitute_type, unwrap_element_type, unwrap_optional_text, unwrap_tuple_element }

fn split_dot_path(read path_text: [u8]): List<List<u8>> {
    var segs = List<List<u8>>()
    var start = 0usize
    for i in 0usize..path_text.len() {
        if path_text[i] == b'.' {
            let s = trim_ascii(read path_text[start..i])
            if !s.is_empty() { segs.push(owned(s)) }
            start = i + 1
        }
    }
    if start < path_text.len() {
        let s = trim_ascii(read path_text[start..path_text.len()])
        if !s.is_empty() { segs.push(owned(s)) }
    }
    segs
}

pub parent fn find_external_module_file(read session: LspSession, read space: Workspace, from_file: usize, read mod_name: [u8]): usize? {
    let cur_path = space.files[from_file].path.as_slice()
    let dir = path_parent_dir(cur_path)
    let stem = path_stem(cur_path)
    let is_root_file = stem.as_slice() == "main".as_bytes() || stem.as_slice() == "module".as_bytes() ||
        stem.as_slice() == "lib".as_bytes()
    var mod_mt = owned(mod_name)
    mod_mt.extend_from_slice(".ny".as_bytes())
    var candidates = List<List<u8>>()
    if !is_root_file && !stem.is_empty() {
        let sub = join_fs_path(dir.as_slice(), stem.as_slice())
        candidates.push(normalize_path_key(join_fs_path(sub.as_slice(), mod_mt.as_slice()).as_slice()))
        let sub_mod = join_fs_path(sub.as_slice(), mod_name)
        candidates.push(normalize_path_key(join_fs_path(sub_mod.as_slice(), "module.ny".as_bytes()).as_slice()))
    }
    candidates.push(normalize_path_key(join_fs_path(dir.as_slice(), mod_mt.as_slice()).as_slice()))
    let dir_mod = join_fs_path(dir.as_slice(), mod_name)
    candidates.push(normalize_path_key(join_fs_path(dir_mod.as_slice(), "module.ny".as_bytes()).as_slice()))
    for cand in candidates.as_slice() {
        for f in 0usize..space.files.len() {
            if space.files[f].path.as_slice() == cand.as_slice() { return present(f) }
        }
    }
    none
}

pub parent fn find_parent_module_file(read session: LspSession, read space: Workspace, from_file: usize): usize? {
    for f in 0usize..space.files.len() {
        if f == from_file { continue }
        let idx = session.file_index(space.files[f])
        for m in idx.modules.as_slice() {
            if !m.is_external { continue }
            if let present(target) = find_external_module_file(session, space, f, m.name.as_slice()) {
                if target == from_file { return present(f) }
            }
        }
    }
    let cur_path = space.files[from_file].path.as_slice()
    let dir = path_parent_dir(cur_path)
    let stem = path_stem(cur_path)
    let search_dir = if stem.as_slice() == "module".as_bytes() || stem.as_slice() == "main".as_bytes() ||
        stem.as_slice() == "lib".as_bytes() {
        path_parent_dir(dir.as_slice())
    } else {
        dir
    }
    for root_name in ["module.ny", "main.ny", "lib.ny"] {
        let cand = normalize_path_key(join_fs_path(search_dir.as_slice(), root_name.as_bytes()).as_slice())
        for f in 0usize..space.files.len() {
            if space.files[f].path.as_slice() == cand.as_slice() { return present(f) }
        }
    }
    none
}

pub parent fn find_workspace_module_by_name(read session: LspSession, read space: Workspace, read mod_name: [u8]): usize? {
    var mod_mt = owned(mod_name)
    mod_mt.extend_from_slice(".ny".as_bytes())
    var mod_dir_suffix = owned("/".as_bytes())
    mod_dir_suffix.extend_from_slice(mod_name)
    mod_dir_suffix.extend_from_slice("/module.ny".as_bytes())
    var mod_file_suffix = owned("/".as_bytes())
    mod_file_suffix.extend_from_slice(mod_mt.as_slice())
    var pkg_src_main = owned("/".as_bytes())
    let pkg_short = if mod_name.starts_with("nylon_".as_bytes()) { read mod_name["nylon_".as_bytes().len()..mod_name.len()] } else { read mod_name }
    pkg_src_main.extend_from_slice(pkg_short)
    pkg_src_main.extend_from_slice("/src/main.ny".as_bytes())
    var pkg_src_lib = owned("/".as_bytes())
    pkg_src_lib.extend_from_slice(pkg_short)
    pkg_src_lib.extend_from_slice("/src/lib.ny".as_bytes())
    var pkg_src_mod = owned("/".as_bytes())
    pkg_src_mod.extend_from_slice(pkg_short)
    pkg_src_mod.extend_from_slice("/src/module.ny".as_bytes())
    for f in 0usize..space.files.len() {
        let p = space.files[f].path.as_slice()
        if p.ends_with(mod_file_suffix.as_slice()) || p.ends_with(mod_dir_suffix.as_slice()) ||
            p.ends_with(pkg_src_main.as_slice()) || p.ends_with(pkg_src_lib.as_slice()) || p.ends_with(pkg_src_mod.as_slice()) {
            return present(f)
        }
    }
    none
}

pub parent fn resolve_module_target(read session: LspSession, read space: Workspace, from_file: usize, from_inline: usize?,
    read path_segs: [List<u8>], depth: usize): (usize, usize?)? {
    if depth > 6 { return none }
    var cur_file = from_file
    var cur_inline = from_inline
    for s in 0usize..path_segs.len() {
        let seg = path_segs[s].as_slice()
        if seg == "self".as_bytes() { continue }
        if seg == "super".as_bytes() {
            if let present(inline_id) = cur_inline {
                cur_inline = session.file_index(space.files[cur_file]).symbols[inline_id].parent
                continue
            }
            let present(parent_f) = find_parent_module_file(session, space, cur_file) else { return none }
            cur_file = parent_f
            cur_inline = none
            continue
        }
        let cur_idx = session.file_index(space.files[cur_file])
        var matched = false
        for m in cur_idx.modules.as_slice() {
            if m.parent != cur_inline || m.name.as_slice() != seg { continue }
            if !m.is_external {
                cur_inline = present(m.symbol_id)
                matched = true
                break
            } else if let present(ext_file) = find_external_module_file(session, space, cur_file, seg) {
                cur_file = ext_file
                cur_inline = none
                matched = true
                break
            }
        }
        if matched { continue }
        var imported_mod: (usize, usize?)? = none
        for imp in cur_idx.imports.as_slice() {
            if imp.parent != cur_inline || imp.is_glob { continue }
            if imp.bound_name.as_slice() == seg {
                if let present(next_mod) = resolve_module_target(session, space, cur_file, cur_inline, imp.path.as_slice(), depth + 1) {
                    imported_mod = present(next_mod)
                    break
                }
            }
        }
        if let present((next_f, next_in)) = imported_mod {
            cur_file = next_f
            cur_inline = next_in
            continue
        }
        if s == 0 {
            if let present(ext_file) = find_external_module_file(session, space, cur_file, seg) {
                cur_file = ext_file
                cur_inline = none
                continue
            }
            if let present(ws_file) = find_workspace_module_by_name(session, space, seg) {
                cur_file = ws_file
                cur_inline = none
                continue
            }
        }
        return none
    }
    present((cur_file, cur_inline))
}

pub parent fn find_in_module(read session: LspSession, read space: Workspace, mod_file: usize, inline_mod: usize?,
    read name: [u8], depth: usize): List<Target> {
    var out = List<Target>()
    if depth > 6 { return out }
    let idx = session.file_index(space.files[mod_file])
    for i in 0usize..idx.symbols.len() {
        let sym = read idx.symbols[i]
        if sym.kind.scoped() || (sym.kind as u32) == (SymbolKind.Implementation as u32) { continue }
        if sym.parent == inline_mod && sym.name.as_slice() == name {
            push_unique_target(mut out, Target(mod_file, i))
        }
    }
    if !out.is_empty() { return out }
    for imp in idx.imports.as_slice() {
        if !imp.is_pub || imp.parent != inline_mod { continue }
        if !imp.is_glob && imp.bound_name.as_slice() != name { continue }
        let target_name = if let present(m) = imp.member.as_view() { m.as_slice() } else { read name }
        let path_len = imp.path.len()
        if imp.is_glob || imp.member.is_present() && path_len > 0 && imp.member_begin != imp.path_offsets[path_len - 1].0 {
            if let present((tf, ti)) = resolve_module_target(session, space, mod_file, inline_mod, imp.path.as_slice(), depth + 1) {
                for found in find_in_module(session, space, tf, ti, target_name, depth + 1).as_slice() {
                    push_unique_target(mut out, found)
                }
            }
        } else if path_len > 1 {
            if let present((tf, ti)) = resolve_module_target(session, space, mod_file, inline_mod, read imp.path.as_slice()[0usize..path_len - 1], depth + 1) {
                for found in find_in_module(session, space, tf, ti, target_name, depth + 1).as_slice() {
                    push_unique_target(mut out, found)
                }
            }
        }
    }
    out
}

pub parent fn resolve_import_entry(read session: LspSession, read space: Workspace, from_file: usize,
    read imp: ImportEntry, depth: usize): List<Target> {
    var out = List<Target>()
    if depth > 6 || imp.path.is_empty() { return out }
    let path_len = imp.path.len()
    let last_offset = imp.path_offsets[path_len - 1].0
    let is_group_item = imp.member.is_present() && imp.member_begin != last_offset
    if is_group_item {
        let present(member_ref) = imp.member.as_view() else { return out }
        let member_name = member_ref.as_slice()
        if let present((tf, ti)) = resolve_module_target(session, space, from_file, imp.parent, imp.path.as_slice(), depth + 1) {
            out = find_in_module(session, space, tf, ti, member_name, depth + 1)
            if out.is_empty() {
                for m in session.file_index(space.files[tf]).modules.as_slice() {
                    if m.parent == ti && m.name.as_slice() == member_name {
                        push_unique_target(mut out, Target(tf, m.symbol_id))
                    }
                }
            }
        }
        return out
    }
    if path_len > 1 {
        let item_name = imp.path[path_len - 1].as_slice()
        if let present((tf, ti)) = resolve_module_target(session, space, from_file, imp.parent, read imp.path.as_slice()[0usize..path_len - 1], depth + 1) {
            out = find_in_module(session, space, tf, ti, item_name, depth + 1)
            if !out.is_empty() { return out }
        }
    }
    if let present((tf, ti)) = resolve_module_target(session, space, from_file, imp.parent, imp.path.as_slice(), depth + 1) {
        if let present(inline_id) = ti {
            push_unique_target(mut out, Target(tf, inline_id))
        }
    }
    out
}

pub parent fn resolve_lexical_nonscoped(read session: LspSession, read space: Workspace, from_file: usize,
    at_offset: usize, read name: [u8]): List<Target> {
    var out = List<Target>()
    let idx = session.file_index(space.files[from_file])
    var scope_mod = idx.enclosing_module(at_offset)
    loop {
        for found in find_in_module(session, space, from_file, scope_mod, name, 0usize).as_slice() {
            push_unique_target(mut out, found)
        }
        if !out.is_empty() { return out }
        for imp in idx.imports.as_slice() {
            if imp.parent != scope_mod { continue }
            if !imp.is_glob && imp.bound_name.as_slice() != name { continue }
            if imp.is_glob {
                if let present((tf, ti)) = resolve_module_target(session, space, from_file, scope_mod, imp.path.as_slice(), 0usize) {
                    for found in find_in_module(session, space, tf, ti, name, 1usize).as_slice() {
                        push_unique_target(mut out, found)
                    }
                }
            } else {
                for found in resolve_import_entry(session, space, from_file, imp, 0usize).as_slice() {
                    push_unique_target(mut out, found)
                }
            }
        }
        if !out.is_empty() { return out }
        let present(parent_mod) = scope_mod else { break }
        scope_mod = idx.symbols[parent_mod].parent
    }
    var pub_hits = List<Target>()
    var any_hits = List<Target>()
    for f in 0usize..space.files.len() {
        if f == from_file { continue }
        let f_idx = session.file_index(space.files[f])
        if let present(bucket) = f_idx.symbols_named(name) {
            for id in bucket.as_slice() {
                let sym = read f_idx.symbols[id]
                if sym.kind.scoped() || (sym.kind as u32) == (SymbolKind.Implementation as u32) || !f_idx.top_level(id) { continue }
                if f_idx.meta[id].is_pub { push_unique_target(mut pub_hits, Target(f, id)) }
                else { push_unique_target(mut any_hits, Target(f, id)) }
            }
        }
    }
    if !pub_hits.is_empty() { return pub_hits }
    any_hits
}

pub parent fn is_type_declaration(kind: SymbolKind): bool {
    match kind {
        SymbolKind.Type | SymbolKind.Union | SymbolKind.Enumeration | SymbolKind.Interface | SymbolKind.Alias => true,
        _ => false
    }
}

pub parent fn find_type_targets(read session: LspSession, read space: Workspace, from_file: usize,
    read type_name: [u8], read qualifier: [u8]): List<Target> {
    var out = List<Target>()
    if !qualifier.is_empty() {
        let segs = split_dot_path(qualifier)
        if let present((tf, ti)) = resolve_module_target(session, space, from_file, none, segs.as_slice(), 0usize) {
            for t in find_in_module(session, space, tf, ti, type_name, 0usize).as_slice() {
                if is_type_declaration(session.file_index(space.files[t.file]).symbols[t.symbol].kind) {
                    push_unique_target(mut out, t)
                }
            }
            if !out.is_empty() { return out }
        }
    }
    for t in resolve_lexical_nonscoped(session, space, from_file, 0usize, type_name).as_slice() {
        if is_type_declaration(session.file_index(space.files[t.file]).symbols[t.symbol].kind) {
            push_unique_target(mut out, t)
        }
    }
    out
}

fn resolve_alias_target(read session: LspSession, read space: Workspace, from_file: usize,
    read type_name: [u8], read qualifier: [u8], read type_args: [List<u8>], depth: usize): (List<u8>, List<u8>?, List<List<u8>>) {
    if depth > 6 { return (owned(type_name), if !qualifier.is_empty() { present(owned(qualifier)) } else { none }, List<List<u8>>()) }
    let targets = find_type_targets(session, space, from_file, type_name, qualifier)
    for t in targets.as_slice() {
        let t_idx = session.file_index(space.files[t.file])
        let sym = read t_idx.symbols[t.symbol]
        if (sym.kind as u32) == (SymbolKind.Alias as u32) && !t_idx.meta[t.symbol].type_expr.is_empty() {
            let sub = substitute_type(t_idx.meta[t.symbol].type_expr.as_slice(), type_name,
                t_idx.meta[t.symbol].generic_params.as_slice(), type_args)
            let (nb, nq, na) = split_type_parts(sub.as_slice())
            let nq_slice = if let present(q) = nq.as_view() { q.as_slice() } else { "".as_bytes() }
            return resolve_alias_target(session, space, t.file, nb.as_slice(), nq_slice, na.as_slice(), depth + 1)
        }
    }
    var copy_args = List<List<u8>>()
    for a in type_args { copy_args.push(owned(a.as_slice())) }
    (owned(type_name), if !qualifier.is_empty() { present(owned(qualifier)) } else { none }, take copy_args)
}

pub parent fn find_members_of_type(read session: LspSession, read space: Workspace, from_file: usize,
    read raw_type_name: [u8], read raw_qualifier: [u8], read member_name: [u8], depth: usize): List<Target> {
    var out = List<Target>()
    if depth > 6 { return out }
    let empty_args = List<List<u8>>()
    let (type_name_list, qual_opt, _) = resolve_alias_target(session, space, from_file, raw_type_name, raw_qualifier, empty_args.as_slice(), 0usize)
    let type_name = type_name_list.as_slice()
    let qualifier = if let present(q) = qual_opt.as_view() { q.as_slice() } else { "".as_bytes() }
    let type_targets = find_type_targets(session, space, from_file, type_name, qualifier)
    var ifaces = List<List<u8>>()
    for t in type_targets.as_slice() {
        let t_idx = session.file_index(space.files[t.file])
        for i in 0usize..t_idx.symbols.len() {
            let sym = read t_idx.symbols[i]
            if sym.parent != present(t.symbol) || sym.kind.scoped() { continue }
            if !member_name.is_empty() && sym.name.as_slice() != member_name { continue }
            push_unique_target(mut out, Target(t.file, i))
        }
        for iface in t_idx.meta[t.symbol].implements_types.as_slice() {
            ifaces.push(owned(iface.as_slice()))
        }
    }
    for f in 0usize..space.files.len() {
        let f_idx = session.file_index(space.files[f])
        for i in 0usize..f_idx.symbols.len() {
            let sym = read f_idx.symbols[i]
            if (sym.kind as u32) != (SymbolKind.Implementation as u32) { continue }
            let ext_type = f_idx.meta[i].type_expr.as_slice()
            if ext_type.is_empty() { continue }
            let (ext_base, _, _) = split_type_parts(ext_type)
            if ext_base.as_slice() != type_name { continue }
            for c in 0usize..f_idx.symbols.len() {
                let child = read f_idx.symbols[c]
                if child.parent != present(i) || child.kind.scoped() { continue }
                if !member_name.is_empty() && child.name.as_slice() != member_name { continue }
                push_unique_target(mut out, Target(f, c))
            }
            for iface in f_idx.meta[i].implements_types.as_slice() {
                ifaces.push(owned(iface.as_slice()))
            }
        }
    }
    for iface in ifaces.as_slice() {
        let (ib, iq, _) = split_type_parts(iface.as_slice())
        let q_slice = if let present(q) = iq.as_view() { q.as_slice() } else { "".as_bytes() }
        for found in find_members_of_type(session, space, from_file, ib.as_slice(), q_slice, member_name, depth + 1).as_slice() {
            push_unique_target(mut out, found)
        }
    }
    out
}

pub parent fn enclosing_type_name(read session: LspSession, read space: Workspace, file: usize, offset: usize): (List<u8>, List<List<u8>>)? {
    let idx = session.file_index(space.files[file])
    let present(owner) = idx.enclosing_owner(offset) else { return none }
    let sym = read idx.symbols[owner]
    if (sym.kind as u32) == (SymbolKind.Implementation as u32) {
        let ext = idx.meta[owner].type_expr.as_slice()
        if ext.is_empty() { return none }
        let (base, _, args) = split_type_parts(ext)
        return present((take base, take args))
    }
    present((owned(sym.name.as_slice()), List<List<u8>>()))
}

pub parent fn find_visible_scoped(read idx: SymbolIndex, read name: [u8], offset: usize): usize? {
    let present(bucket) = idx.symbols_named(name) else { return none }
    var candidate: usize? = none
    var scope = 0usize
    for id in bucket.as_slice() {
        let item = read idx.symbols[id]
        if !item.kind.scoped() || item.scope_begin > offset || offset >= item.scope_end { continue }
        if !candidate.is_present() || item.scope_begin > scope {
            candidate = present(id)
            scope = item.scope_begin
        }
    }
    candidate
}

fn apply_init_kind(read raw: [u8], kind: InitKind): List<u8>? {
    match kind {
        InitKind.None => none,
        InitKind.Expr => present(strip_type_modifiers(raw)),
        InitKind.UnwrapOptional => unwrap_optional_text(raw),
        InitKind.UnwrapSuccess => {
            let (base, _, args) = split_type_parts(raw)
            if base.as_slice() == "Outcome".as_bytes() && !args.is_empty() {
                present(owned(args[0usize].as_slice()))
            } else {
                present(strip_type_modifiers(raw))
            }
        },
        InitKind.UnwrapFailure => {
            let (base, _, args) = split_type_parts(raw)
            if base.as_slice() == "Outcome".as_bytes() && args.len() >= 2 {
                present(owned(args[1usize].as_slice()))
            } else {
                none
            }
        },
        InitKind.LoopElement => {
            match take unwrap_element_type(raw) {
                present(elem) => present(take elem),
                none => {
                    if raw.contains(b'.') { present(owned("usize".as_bytes())) }
                    else { none }
                }
            }
        },
        InitKind.TupleElement(idx) => unwrap_tuple_element(raw, idx)
    }
}

pub parent fn resolve_binding_type(read session: LspSession, read space: Workspace, file: usize, sym_id: usize, depth: usize): List<u8>? {
    if depth > 8 { return none }
    let idx = session.file_index(space.files[file])
    let meta = read idx.meta[sym_id]
    if !meta.type_expr.is_empty() {
        let cleaned = strip_type_modifiers(meta.type_expr.as_slice())
        if cleaned.as_slice() == "Self".as_bytes() {
            match take enclosing_type_name(session, space, file, idx.symbols[sym_id].begin) {
                present((enc, _)) => { return present(take enc) },
                none => {}
            }
        }
        return present(take cleaned)
    }
    if meta.init_begin < meta.init_end {
        if let present(rhs) = resolve_expr_type(session, space, file, meta.init_begin, meta.init_end, depth + 1) {
            return apply_init_kind(rhs.as_slice(), meta.init_kind)
        }
    }
    none
}

pub parent fn find_matching_angle_open(read idx: SymbolIndex, read bytes: [u8], close_tok: usize, floor: usize): usize? {
    var i = close_tok
    var depth = 0i32
    loop {
        let s = idx.token_spelling(bytes, i)
        if s == ">".as_bytes() { depth += 1 }
        else if s == ">>".as_bytes() { depth += 2 }
        else if s == "<".as_bytes() {
            depth -= 1
            if depth <= 0 { return present(i) }
        }
        if i <= floor { break }
        i -= 1
    }
    none
}
