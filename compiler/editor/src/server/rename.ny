import std.{ fs, path }
import alloc.vec.{ List }
import super.super.doctest.decimal
import super.super.html.json_string
import super.super.symbols.{ LocalRenameError, NamedArgSite, SymbolKind, SymbolRole, named_argument_sites, valid_rename_identifier }
import super.super.text.{ LineIndex, Position, TextRange }
import super.{ CalleeMatch, LspSession, Receiver, Site, Target, Workspace }
import super.completion_signature.{ single_doc_session, target_list_contains, workspace_item_count }
import super.module_resolution.{ find_in_module, find_members_of_type, resolve_lexical_nonscoped }
import super.navigation.{ references_at, resolve_targets_at }
import super.paths.{ fs_path_from_uri, normalize_path_key }
import super.protocol_replies.{ failure_reply, owned, position, range, result }
import super.receiver_resolution.{ resolve_receiver_at }

fn resolve_callee_targets(read session: LspSession, read space: Workspace, file: usize, offset: usize): List<Target> {
    var out = List<Target>()
    let idx = session.file_index(space.files[file])
    let bytes = session.file_lines(space.files[file]).contents()
    let present(use) = idx.occurrence(offset) else { return out }
    if let SymbolRole.Label = use.role { return out }
    if let SymbolRole.Declaration = use.role { return out }
    if let SymbolRole.Lexical = use.role {
        if let present(id) = use.target {
            out.push(Target(file, id))
            return out
        }
        let name = read bytes[use.begin..use.end]
        return resolve_lexical_nonscoped(session, space, file, use.begin, name)
    }
    if let SymbolRole.Member = use.role {
        let member_name = read bytes[use.begin..use.end]
        if let present(tok) = idx.token_at_offset(use.begin), tok != 0 {
            let dot_tok = tok - 1
            let recv = resolve_receiver_at(session, space, file, dot_tok, 0usize)
            match recv {
                Receiver.Module(m_file, m_inline) => {
                    return find_in_module(session, space, m_file, m_inline, member_name, 0usize)
                },
                Receiver.TypeName(t_name, qual, _) => {
                    let q_slice = if let present(q) = qual.as_view() { q.as_slice() } else { "".as_bytes() }
                    return find_members_of_type(session, space, file, t_name.as_slice(), q_slice, member_name, 0usize)
                },
                _ => ()
            }
        }
    }
    out
}

fn match_callee_target(read session: LspSession, read space: Workspace, file: usize, site: NamedArgSite,
    owner_target: Target): CalleeMatch {
    if site.callee_name_begin >= site.callee_name_end { return CalleeMatch.No }
    let owner_idx = session.file_index(space.files[owner_target.file])
    let owner_sym = read owner_idx.symbols[owner_target.symbol]
    if let present(parent_id) = owner_sym.parent {
        let parent_sym = read owner_idx.symbols[parent_id]
        if (parent_sym.kind as u32) == (SymbolKind.Function as u32) {
            if file != owner_target.file { return CalleeMatch.No }
            if site.callee_name_begin < parent_sym.begin || site.callee_name_end > parent_sym.end {
                return CalleeMatch.No
            }
            let f_idx = session.file_index(space.files[file])
            let f_bytes = session.file_lines(space.files[file]).contents()
            let present(occ) = f_idx.occurrence(site.callee_name_begin) else { return CalleeMatch.No }
            if let SymbolRole.Lexical = occ.role {
                if occ.target.is_present() { return CalleeMatch.No }
                if (read f_bytes[occ.begin..occ.end]) != owner_sym.name.as_slice() { return CalleeMatch.No }
                var sibling_count = 0usize
                for s in owner_idx.symbols.as_slice() {
                    if s.parent == present(parent_id) && (s.kind as u32) == (SymbolKind.Function as u32) &&
                        s.name.as_slice() == owner_sym.name.as_slice() {
                        sibling_count += 1
                    }
                }
                if sibling_count == 1 { return CalleeMatch.Yes }
                return CalleeMatch.Ambiguous
            }
            return CalleeMatch.No
        }
    }
    let resolved = resolve_callee_targets(session, space, file, site.callee_name_begin)
    if resolved.len() == 1 && resolved[0usize].file == owner_target.file && resolved[0usize].symbol == owner_target.symbol {
        return CalleeMatch.Yes
    }
    if resolved.len() > 1 && target_list_contains(resolved.as_slice(), owner_target) {
        return CalleeMatch.Ambiguous
    }
    CalleeMatch.No
}

fn collect_parameter_argument_sites(read session: LspSession, read space: Workspace, owner_target: Target,
    read param_name: [u8], mut sites: List<Site>): Unit throws LocalRenameError {
    for f in 0usize..space.files.len() {
        let f_ref = read space.files[f]
        let f_idx = session.file_index(f_ref)
        let f_bytes = session.file_lines(f_ref).contents()
        if !f_idx.has_named_label(f_bytes, param_name) { continue }
        let arg_sites = try named_argument_sites(f_bytes, param_name)
        for site in arg_sites.as_slice() {
            match match_callee_target(session, space, f, site, owner_target) {
                CalleeMatch.Yes => sites.push(Site(f, site.label_begin, site.label_end)),
                CalleeMatch.Ambiguous => throw LocalRenameError.Unsupported,
                CalleeMatch.No => ()
            }
        }
    }
}

fn sort_and_dedup_sites(read raw: [Site]): List<Site> {
    var sorted = List<Site>()
    for site in raw { sorted.push(site) }
    var i = 1usize
    while i < sorted.len() {
        let key = sorted[i]
        var j = i
        while j > 0 && (sorted[j - 1].begin > key.begin ||
            (sorted[j - 1].begin == key.begin && sorted[j - 1].end > key.end)) {
            sorted[j] = sorted[j - 1]
            j -= 1
        }
        sorted[j] = key
        i += 1
    }
    var unique = List<Site>()
    for site in sorted.as_slice() {
        if !unique.is_empty() {
            let prev = unique[unique.len() - 1]
            if prev.file == site.file && prev.begin == site.begin && prev.end == site.end { continue }
        }
        unique.push(site)
    }
    unique
}

fn emit_workspace_edits(read session: LspSession, read space: Workspace, read id: [u8],
    read sites: [Site], read replacement: [u8]): List<u8> {
    var body = owned("{\"changes\":{".as_bytes())
    var emitted_files = 0usize
    for f in 0usize..space.files.len() {
        var file_sites = List<Site>()
        for site in sites {
            if site.file == f { file_sites.push(site) }
        }
        if file_sites.is_empty() { continue }
        let ordered = sort_and_dedup_sites(file_sites.as_slice())
        let s_ref = read space.files[f]
        let s_doc = session.file_lines(s_ref)
        if emitted_files != 0 { body.push(b',') }
        emitted_files += 1
        json_string(mut body, s_ref.uri.as_slice())
        body.extend_from_slice(":[".as_bytes())
        for i in 0usize..ordered.len() {
            if i != 0 { body.push(b',') }
            let site = ordered[i]
            body.extend_from_slice("{\"range\":".as_bytes())
            range(mut body, TextRange(s_doc.position(site.begin), s_doc.position(site.end)))
            body.extend_from_slice(",\"newText\":".as_bytes())
            json_string(mut body, replacement)
            body.push(b'}')
        }
        body.push(b']')
    }
    body.extend_from_slice("}}".as_bytes())
    result(id, body.as_slice())
}

pub parent fn workspace_rename_reply(read session: LspSession, read space: Workspace, read id: [u8], at: Position,
    prepare: bool, read replacement: [u8]): List<u8> {
    let cur_ref = read space.files[space.current]
    let document = session.file_lines(cur_ref)
    let index = session.file_index(cur_ref)
    let bytes = document.contents()
    if !prepare && replacement.is_empty() {
        return failure_reply(id, 32803usize, "the new name must not be empty".as_bytes())
    }
    let missing = "no renameable symbol at this position".as_bytes()
    let offset = document.offset(at)
    let present(use) = index.occurrence(offset) else { return failure_reply(id, 32803usize, missing) }
    let targets = resolve_targets_at(session, space, space.current, offset)
    if targets.is_empty() { return failure_reply(id, 32803usize, missing) }
    if targets.len() > 1 {
        var message = owned("'".as_bytes())
        message.extend_from_slice(read bytes[use.begin..use.end])
        message.extend_from_slice("' could refer to ".as_bytes())
        decimal(mut message, targets.len())
        message.extend_from_slice(" declarations".as_bytes())
        return failure_reply(id, 32803usize, message.as_slice())
    }
    let target = targets[0usize]
    let t_idx = session.file_index(space.files[target.file])
    let item = read t_idx.symbols[target.symbol]
    if (item.kind as u32) == (SymbolKind.Local as u32) ||
        ((item.kind as u32) == (SymbolKind.Parameter as u32) && target.file == space.current) {
        let local_edits = match take capture index.local_rename(bytes, target.symbol, replacement) {
            success(sites) => take sites,
            failure(error) => {
                if let LocalRenameError.Unsupported = error {
                    return failure_reply(id, 32803usize, "this symbol requires checked binding information to rename".as_bytes())
                }
                var message = owned("'".as_bytes())
                message.extend_from_slice(replacement)
                let suffix = match error {
                    LocalRenameError.InvalidName => "' is not a valid identifier",
                    LocalRenameError.DuplicateBinding => "' would duplicate a binding",
                    _ => "' would change a binding"
                }
                message.extend_from_slice(suffix.as_bytes())
                return failure_reply(id, 32803usize, message.as_slice())
            }
        }
        var sites = List<Site>()
        for edit in local_edits.as_slice() {
            sites.push(Site(space.current, edit.begin, edit.end))
        }
        if (item.kind as u32) == (SymbolKind.Parameter as u32) {
            if let present(owner) = item.parent {
                match capture collect_parameter_argument_sites(session, space, Target(target.file, owner),
                    item.name.as_slice(), mut sites) {
                    success(_) => (),
                    failure(_) => {
                        return failure_reply(id, 32803usize, "this symbol requires checked binding information to rename".as_bytes())
                    }
                }
            }
        }
        if prepare {
            var body = owned("{\"range\":".as_bytes())
            range(mut body, TextRange(document.position(use.begin), document.position(use.end)))
            body.extend_from_slice(",\"placeholder\":".as_bytes())
            json_string(mut body, read bytes[use.begin..use.end])
            body.push(b'}')
            return result(id, body.as_slice())
        }
        return emit_workspace_edits(session, space, id, sites.as_slice(), replacement)
    }
    let unsupported_kind = match item.kind {
        SymbolKind.Field | SymbolKind.Variant | SymbolKind.Module | SymbolKind.Implementation | SymbolKind.Parameter => true,
        SymbolKind.Function => item.name.as_slice() == "main".as_bytes(),
        _ => false
    }
    if unsupported_kind || workspace_item_count(session, space, item.name.as_slice()) != 1 {
        return failure_reply(id, 32803usize, "this symbol requires checked binding information to rename".as_bytes())
    }
    if !prepare && !valid_rename_identifier(replacement) {
        var message = owned("'".as_bytes())
        message.extend_from_slice(replacement)
        message.extend_from_slice("' is not a valid identifier".as_bytes())
        return failure_reply(id, 32803usize, message.as_slice())
    }
    if !prepare && item.name.as_slice() != replacement {
        for f in 0usize..space.files.len() {
            let f_idx = session.file_index(space.files[f])
            let f_bytes = session.file_lines(space.files[f]).contents()
            for sym in f_idx.symbols.as_slice() {
                if !sym.kind.scoped() && sym.name.as_slice() == replacement {
                    var message = owned("'".as_bytes())
                    message.extend_from_slice(replacement)
                    message.extend_from_slice("' would conflict with a declaration".as_bytes())
                    return failure_reply(id, 32803usize, message.as_slice())
                }
            }
            for occ in f_idx.uses.as_slice() {
                if let SymbolRole.Lexical = occ.role, !occ.target.is_present(),
                    (read f_bytes[occ.begin..occ.end]) == replacement {
                    var message = owned("'".as_bytes())
                    message.extend_from_slice(replacement)
                    message.extend_from_slice("' would capture an existing use".as_bytes())
                    return failure_reply(id, 32803usize, message.as_slice())
                }
            }
        }
    }
    if prepare {
        var body = owned("{\"range\":".as_bytes())
        range(mut body, TextRange(document.position(use.begin), document.position(use.end)))
        body.extend_from_slice(",\"placeholder\":".as_bytes())
        json_string(mut body, read bytes[use.begin..use.end])
        body.push(b'}')
        return result(id, body.as_slice())
    }
    let sites = references_at(session, space, space.current, offset, true)
    emit_workspace_edits(session, space, id, sites.as_slice(), replacement)
}

fn rename_reply(read id: [u8], read uri: [u8], read document: LineIndex, at: Position,
    prepare: bool, read replacement: [u8]): List<u8> {
    let session = single_doc_session(uri, document)
    let space = session.build_workspace(uri)
    workspace_rename_reply(session, space, id, at, prepare, replacement)
}

pub parent fn dir_exists_on_disk(read raw_path: [u8]): bool {
    if raw_path.is_empty() { return false }
    let p = path.path_buf_from_bytes(raw_path)
    match take capture fs.metadata(p.as_path()) {
        success(info) => info.is_dir(),
        failure(_) => false
    }
}

pub parent fn try_read_disk_mt(read raw_path: [u8]): (List<u8>, List<u8>)? {
    let p = path.path_buf_from_bytes(raw_path)
    let is_reg = match take capture fs.metadata(p.as_path()) {
        success(info) => info.is_file() && info.len() <= (4u64 << 20),
        failure(_) => false
    }
    if !is_reg { return none }
    let canonical = match take capture fs.canonicalize(p.as_path()) {
        success(c) => owned(c.as_path().as_os_str().as_bytes()),
        failure(_) => owned(raw_path)
    }
    match take capture fs.read_bytes(p.as_path()) {
        success(bytes) => {
            if bytes.len() > (4usize << 20) { return none }
            present((take canonical, take bytes))
        },
        failure(_) => none
    }
}

pub parent fn skip_workspace_dir(read name: [u8]): bool {
    let name_s = read name
    name_s.is_empty() || name_s[0usize] == b'.' ||
        name_s == "target".as_bytes() || name_s == "build".as_bytes() || name_s == "node_modules".as_bytes()
}

pub parent fn is_open_path(read session: LspSession, read norm_key: [u8]): bool {
    let norm_s = read norm_key
    var it = session.documents.keys()
    while let present(key) = it.next() {
        let p = normalize_path_key(fs_path_from_uri(key.as_slice()).as_slice())
        if p.as_slice() == norm_s { return true }
    }
    false
}
