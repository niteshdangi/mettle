import alloc.hash_map.{ Set }
import alloc.vec.{ List }
import super.super.doctest.decimal
import super.super.html.json_string
import super.super.symbols.{ Symbol, SymbolIndex, SymbolKind, SymbolRole }
import super.super.text.{ LineIndex, Position, TextRange }
import super.{ LspSession, Navigation, Receiver, Site, Target, Workspace }
import super.module_resolution.{ enclosing_type_name, find_external_module_file, find_in_module, find_members_of_type, find_type_targets, resolve_binding_type, resolve_lexical_nonscoped }
import super.protocol_replies.{ owned, range, result }
import super.receiver_resolution.{ resolve_import_occurrence, resolve_receiver_at }
import super.type_text.{ push_unique_target }

pub parent fn resolve_targets_at(read session: LspSession, read space: Workspace, file: usize, offset: usize): List<Target> {
    var out = List<Target>()
    let idx = session.file_index(space.files[file])
    let bytes = session.file_lines(space.files[file]).contents()
    let present(use) = idx.occurrence(offset) else { return out }
    if let SymbolRole.Label = use.role { return out }
    match take resolve_import_occurrence(session, space, file, use.begin) {
        present(imp_hits) => {
            if !imp_hits.is_empty() { return imp_hits }
        },
        none => {}
    }
    if let SymbolRole.Declaration = use.role {
        if let present(id) = use.target { out.push(Target(file, id)) }
        return out
    }
    if let SymbolRole.Lexical = use.role {
        if let present(id) = use.target {
            out.push(Target(file, id))
            return out
        }
        let name = read bytes[use.begin..use.end]
        if name == "self".as_bytes() || name == "Self".as_bytes() {
            if let present((t_name, _)) = enclosing_type_name(session, space, file, use.begin) {
                return find_type_targets(session, space, file, t_name.as_slice(), "".as_bytes())
            }
        }
        return resolve_lexical_nonscoped(session, space, file, use.begin, name)
    }
    if let SymbolRole.Member = use.role {
        let member_name = read bytes[use.begin..use.end]
        if let present(tok) = idx.token_at_offset(use.begin), tok != 0 {
            let dot_tok = tok - 1
            let recv = resolve_receiver_at(session, space, file, dot_tok, 0usize)
            match recv {
                Receiver.Module(m_file, m_inline) => {
                    let mod_hits = find_in_module(session, space, m_file, m_inline, member_name, 0usize)
                    if !mod_hits.is_empty() { return mod_hits }
                    for m in session.file_index(space.files[m_file]).modules.as_slice() {
                        if m.parent == m_inline && m.name.as_slice() == member_name {
                            push_unique_target(mut out, Target(m_file, m.symbol_id))
                        }
                    }
                    if !out.is_empty() { return out }
                },
                Receiver.TypeName(t_name, qual, _) => {
                    let q_slice = if let present(q) = qual.as_view() { q.as_slice() } else { "".as_bytes() }
                    let mem_hits = find_members_of_type(session, space, file, t_name.as_slice(), q_slice, member_name, 0usize)
                    if !mem_hits.is_empty() { return mem_hits }
                },
                _ => ()
            }
        }
        var same_file = List<Target>()
        var other_files = List<Target>()
        for f in 0usize..space.files.len() {
            let f_idx = session.file_index(space.files[f])
            if let present(bucket) = f_idx.symbols_named(member_name) {
                for id in bucket.as_slice() {
                    let sym = read f_idx.symbols[id]
                    if sym.kind.scoped() || (sym.kind as u32) == (SymbolKind.Implementation as u32) { continue }
                    if f == file { push_unique_target(mut same_file, Target(f, id)) }
                    else { push_unique_target(mut other_files, Target(f, id)) }
                }
            }
        }
        if !same_file.is_empty() { return same_file }
        return other_files
    }
    out
}

pub parent fn references_at(read session: LspSession, read space: Workspace, file: usize, offset: usize,
    include_declaration: bool): List<Site> {
    var sites = List<Site>()
    let targets = resolve_targets_at(session, space, file, offset)
    if targets.len() != 1 { return sites }
    let target = targets[0usize]
    let t_idx = session.file_index(space.files[target.file])
    let item = read t_idx.symbols[target.symbol]
    if item.kind.scoped() {
        for occ in t_idx.uses.as_slice() {
            if let SymbolRole.Declaration = occ.role, !include_declaration { continue }
            if occ.target == present(target.symbol) {
                sites.push(Site(target.file, occ.begin, occ.end))
            }
        }
        return sites
    }
    let item_name = item.name.as_slice()
    for g in 0usize..space.files.len() {
        let g_idx = session.file_index(space.files[g])
        let g_bytes = session.file_lines(space.files[g]).contents()
        var aliases = Set<List<u8>>()
        for imp in g_idx.imports.as_slice() {
            if let present(m) = imp.member.as_view(), m.as_slice() == item_name {
                let _ = aliases.insert(owned(imp.bound_name.as_slice()))
            }
        }
        for occ in g_idx.uses.as_slice() {
            if let SymbolRole.Declaration = occ.role {
                if include_declaration && g == target.file && occ.target == present(target.symbol) {
                    sites.push(Site(g, occ.begin, occ.end))
                }
                continue
            }
            if let SymbolRole.Label = occ.role { continue }
            let spelling = read g_bytes[occ.begin..occ.end]
            if spelling != item_name && !aliases.contains(owned(spelling)) { continue }
            let resolved = resolve_targets_at(session, space, g, occ.begin)
            if resolved.len() == 1 && resolved[0usize].file == target.file && resolved[0usize].symbol == target.symbol {
                sites.push(Site(g, occ.begin, occ.end))
            }
        }
    }
    sites
}

fn location(mut out: List<u8>, read uri: [u8], read document: LineIndex, begin: usize, end: usize): Unit {
    out.extend_from_slice("{\"uri\":".as_bytes())
    json_string(mut out, uri)
    out.extend_from_slice(",\"range\":".as_bytes())
    range(mut out, TextRange(document.position(begin), document.position(end)))
    out.push(b'}')
}

pub parent fn workspace_navigation_reply(read session: LspSession, read space: Workspace, read id: [u8], at: Position,
    operation: Navigation, include_declaration: bool): List<u8> {
    let cur_ref = read space.files[space.current]
    let document = session.file_lines(cur_ref)
    let index = session.file_index(cur_ref)
    let offset = document.offset(at)
    let is_hover = (operation as u32) == (Navigation.Hover as u32)
    let present(use) = index.occurrence(offset) else {
        if is_hover { return result(id, "null".as_bytes()) }
        return result(id, "[]".as_bytes())
    }
    let targets = resolve_targets_at(session, space, space.current, offset)
    if is_hover {
        if targets.is_empty() { return result(id, "null".as_bytes()) }
        var markdown = List<u8>()
        for i in 0usize..targets.len() {
            if i != 0 { markdown.extend_from_slice("\n\n".as_bytes()) }
            let t = targets[i]
            let t_idx = session.file_index(space.files[t.file])
            let sym = read t_idx.symbols[t.symbol]
            markdown.extend_from_slice("```nylon\n".as_bytes())
            markdown.extend_from_slice(sym.detail.as_slice())
            if (sym.kind as u32) == (SymbolKind.Local as u32) && t_idx.meta[t.symbol].type_expr.is_empty() {
                if let present(inferred) = resolve_binding_type(session, space, t.file, t.symbol, 0usize) {
                    markdown.extend_from_slice(" // : ".as_bytes())
                    markdown.extend_from_slice(inferred.as_slice())
                }
            }
            markdown.extend_from_slice("\n```".as_bytes())
        }
        var body = owned("{\"contents\":{\"kind\":\"markdown\",\"value\":".as_bytes())
        json_string(mut body, markdown.as_slice())
        body.extend_from_slice("},\"range\":".as_bytes())
        range(mut body, TextRange(document.position(use.begin), document.position(use.end)))
        body.push(b'}')
        return result(id, body.as_slice())
    }
    var body = owned("[".as_bytes())
    if let Navigation.Definition = operation {
        var emitted = Set<(usize, usize, usize)>()
        for i in 0usize..targets.len() {
            let t = targets[i]
            let t_idx = session.file_index(space.files[t.file])
            let sym = read t_idx.symbols[t.symbol]
            var dest_file = t.file
            var dest_begin = sym.name_begin
            var dest_end = sym.name_end
            if (sym.kind as u32) == (SymbolKind.Module as u32) {
                for m in t_idx.modules.as_slice() {
                    if m.symbol_id == t.symbol && m.is_external {
                        if let present(ext_file) = find_external_module_file(session, space, t.file, m.name.as_slice()) {
                            dest_file = ext_file
                            dest_begin = 0usize
                            dest_end = 0usize
                        }
                        break
                    }
                }
            }
            if !emitted.insert((dest_file, dest_begin, dest_end)) { continue }
            if body.len() != 1 { body.push(b',') }
            let target_ref = read space.files[dest_file]
            location(mut body, target_ref.uri.as_slice(), session.file_lines(target_ref), dest_begin, dest_end)
        }
    } else {
        let sites = references_at(session, space, space.current, offset, include_declaration)
        for i in 0usize..sites.len() {
            if i != 0 { body.push(b',') }
            let site = sites[i]
            let s_ref = read space.files[site.file]
            location(mut body, s_ref.uri.as_slice(), session.file_lines(s_ref), site.begin, site.end)
        }
    }
    body.push(b']')
    result(id, body.as_slice())
}

pub parent fn offer(mut out: List<u8>, read name: [u8], kind: usize): Unit {
    if out.len() != 1 { out.push(b',') }
    out.extend_from_slice("{\"label\":".as_bytes())
    json_string(mut out, name)
    out.extend_from_slice(",\"kind\":".as_bytes())
    decimal(mut out, kind)
}

pub parent fn emit_completion_symbol(mut body: List<u8>, mut emitted: Set<List<u8>>, read item: Symbol, read prefix: [u8]): Unit {
    if (item.kind as u32) == (SymbolKind.Implementation as u32) || !item.name.as_slice().starts_with(prefix) { return }
    if !emitted.insert(owned(item.name.as_slice())) { return }
    let kind = match item.kind {
        SymbolKind.Field => 5usize,
        SymbolKind.Function => 3usize,
        SymbolKind.Local | SymbolKind.Parameter => 6usize,
        SymbolKind.Enumeration | SymbolKind.Variant => 13usize,
        SymbolKind.Interface => 8usize,
        SymbolKind.Type | SymbolKind.Union => 22usize,
        _ => 9usize
    }
    offer(mut body, item.name.as_slice(), kind)
    body.extend_from_slice(",\"detail\":".as_bytes())
    json_string(mut body, item.detail.as_slice())
    body.push(b'}')
}

pub parent fn find_dot_token_before(read idx: SymbolIndex, before: usize): usize? {
    if before == 0 { return none }
    for t in 0usize..idx.tokens.len() {
        if (idx.tokens[t].span.end as usize) == before { return present(t) }
    }
    none
}
