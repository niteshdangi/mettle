import std.{ fs, path }
import alloc.vec.{ List }
import super.super.doctest.decimal
import super.super.html.json_string
import super.super.symbols.{ LocalRenameError, NamedArgSite, SymbolIndex, SymbolKind, SymbolRole, named_argument_sites, valid_rename_identifier }
import super.super.text.{ LineIndex, Position, TextRange }
import super.{ CalleeMatch, LspSession, Receiver, Site, Target, Workspace }
import super.completion_signature.{ single_doc_session, target_list_contains, workspace_item_count }
import super.module_resolution.{ find_in_module, find_members_of_type, resolve_lexical_nonscoped }
import super.navigation.{ references_at, resolve_targets_at }
import super.paths.{ fs_path_from_uri, normalize_path_key }
import super.protocol_replies.{ failure_reply, owned, position, range, result }
import super.receiver_resolution.{ resolve_receiver_at }

enum ParameterRenameError { Unsupported, Ambiguous(Site, List<Target>) }

const MAX_CALLEE_CANDIDATES: usize = 8

fn nested_callee_targets(read idx: SymbolIndex, file: usize, offset: usize, read name: [u8]): List<Target> {
    var out = List<Target>()
    var scope: usize? = none
    var scope_begin = 0usize
    let present(candidates) = idx.symbols_named(name) else { return out }
    for id in candidates.as_slice() {
        let sym = read idx.symbols[id]
        if (sym.kind as u32) != (SymbolKind.Function as u32) { continue }
        let present(parent) = sym.parent else { continue }
        let parent_sym = read idx.symbols[parent]
        if (parent_sym.kind as u32) != (SymbolKind.Function as u32) ||
            offset < parent_sym.begin || offset >= parent_sym.end { continue }
        if !scope.is_present() || parent_sym.begin > scope_begin {
            out = List<Target>()
            scope = present(parent)
            scope_begin = parent_sym.begin
        }
        if scope == present(parent) { out.push(Target(file, id)) }
    }
    out
}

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
        let nested = nested_callee_targets(idx, file, use.begin, name)
        if !nested.is_empty() { return nested }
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
                let siblings = nested_callee_targets(f_idx, file, site.callee_name_begin, owner_sym.name.as_slice())
                if siblings.len() == 1 && target_list_contains(siblings.as_slice(), owner_target) { return CalleeMatch.Yes }
                if siblings.len() > 1 && target_list_contains(siblings.as_slice(), owner_target) {
                    return CalleeMatch.Ambiguous(take siblings)
                }
            }
            return CalleeMatch.No
        }
    }
    let resolved = resolve_callee_targets(session, space, file, site.callee_name_begin)
    if resolved.len() == 1 && resolved[0usize].file == owner_target.file && resolved[0usize].symbol == owner_target.symbol {
        return CalleeMatch.Yes
    }
    if resolved.len() > 1 && target_list_contains(resolved.as_slice(), owner_target) {
        return CalleeMatch.Ambiguous(take resolved)
    }
    CalleeMatch.No
}

fn collect_parameter_argument_sites(read session: LspSession, read space: Workspace, owner_target: Target,
    read param_name: [u8], mut sites: List<Site>): Unit throws ParameterRenameError {
    var ambiguity: Site? = none
    var ambiguity_targets = List<Target>()
    var unsupported = false
    for f in 0usize..space.files.len() {
        let f_ref = read space.files[f]
        let f_idx = session.file_index(f_ref)
        let f_bytes = session.file_lines(f_ref).contents()
        if !f_idx.has_named_label(f_bytes, param_name) { continue }
        let arg_sites = match take capture named_argument_sites(f_bytes, param_name) {
            success(found) => take found,
            failure(_) => { unsupported = true; continue }
        }
        for site in arg_sites.as_slice() {
            match take match_callee_target(session, space, f, site, owner_target) {
                CalleeMatch.Yes => sites.push(Site(f, site.label_begin, site.label_end)),
                CalleeMatch.Ambiguous(targets) => {
                    let call = Site(f, site.callee_name_begin, site.callee_name_end)
                    var replace = true
                    if let present(prior) = ambiguity { replace = site_before(space, call, prior) }
                    if replace {
                        ambiguity = present(call)
                        ambiguity_targets = take targets
                    }
                },
                CalleeMatch.No => ()
            }
        }
    }
    if let present(site) = ambiguity { throw ParameterRenameError.Ambiguous(site, take ambiguity_targets) }
    if unsupported { throw ParameterRenameError.Unsupported }
}

fn uri_before(read a: [u8], read b: [u8]): bool {
    var i = 0usize
    while i < a.len() && i < b.len() {
        if a[i] != b[i] { return a[i] < b[i] }
        i += 1
    }
    a.len() < b.len()
}

fn site_before(read space: Workspace, a: Site, b: Site): bool {
    let a_uri = space.files[a.file].uri.as_slice()
    let b_uri = space.files[b.file].uri.as_slice()
    if a_uri != b_uri { return uri_before(a_uri, b_uri) }
    a.begin < b.begin
}

fn target_before(read session: LspSession, read space: Workspace, a: Target, b: Target): bool {
    let a_uri = space.files[a.file].uri.as_slice()
    let b_uri = space.files[b.file].uri.as_slice()
    if a_uri != b_uri { return uri_before(a_uri, b_uri) }
    let a_sym = read session.file_index(space.files[a.file]).symbols[a.symbol]
    let b_sym = read session.file_index(space.files[b.file]).symbols[b.symbol]
    if a_sym.name_begin != b_sym.name_begin { return a_sym.name_begin < b_sym.name_begin }
    a.symbol < b.symbol
}

fn location_in_message(mut message: List<u8>, read session: LspSession, read space: Workspace, file: usize, offset: usize): Unit {
    let ref = read space.files[file]
    let pos = session.file_lines(ref).position(offset)
    message.extend_from_slice(ref.uri.as_slice())
    message.push(b':')
    decimal(mut message, pos.line + 1)
    message.push(b':')
    decimal(mut message, pos.character + 1)
}

fn ambiguous_callee_message(read session: LspSession, read space: Workspace, site: Site,
    read targets: [Target], read param_name: [u8]): List<u8> {
    var ordered = List<Target>()
    for target in targets {
        var i = 0usize
        while i < ordered.len() && !target_before(session, space, target, ordered[i]) { i += 1 }
        if i >= MAX_CALLEE_CANDIDATES { continue }
        if ordered.len() == MAX_CALLEE_CANDIDATES { let _ = ordered.pop() }
        ordered.insert(i, target)
    }
    let ref = read space.files[site.file]
    let bytes = session.file_lines(ref).contents()
    var message = owned("ambiguous callee '".as_bytes())
    message.extend_from_slice(read bytes[site.begin..site.end])
    message.extend_from_slice("' at ".as_bytes())
    location_in_message(mut message, session, space, site.file, site.begin)
    message.extend_from_slice(" (".as_bytes())
    decimal(mut message, targets.len())
    message.extend_from_slice(" declarations): ".as_bytes())
    for i in 0usize..ordered.len() {
        if i != 0 { message.extend_from_slice(", ".as_bytes()) }
        let target = ordered[i]
        let symbol = read session.file_index(space.files[target.file]).symbols[target.symbol]
        location_in_message(mut message, session, space, target.file, symbol.name_begin)
        message.extend_from_slice(" (".as_bytes())
        message.extend_from_slice(symbol.name.as_slice())
        message.push(b')')
    }
    if targets.len() > ordered.len() {
        message.extend_from_slice(", and ".as_bytes())
        decimal(mut message, targets.len() - ordered.len())
        message.extend_from_slice(" more".as_bytes())
    }
    message.extend_from_slice("; rename of parameter '".as_bytes())
    message.extend_from_slice(param_name)
    message.extend_from_slice("' requires checked binding information".as_bytes())
    message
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
                match take capture collect_parameter_argument_sites(session, space, Target(target.file, owner),
                    item.name.as_slice(), mut sites) {
                    success(_) => (),
                    failure(error) => {
                        match take error {
                            ParameterRenameError.Unsupported => {
                                return failure_reply(id, 32803usize, "this symbol requires checked binding information to rename".as_bytes())
                            },
                            ParameterRenameError.Ambiguous(site, targets) => {
                                let message = ambiguous_callee_message(session, space, site, targets.as_slice(), item.name.as_slice())
                                return failure_reply(id, 32803usize, message.as_slice())
                            }
                        }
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
