import std.{ fs, path }
import alloc.hash_map.{ Map, Set }
import alloc.vec.{ List, with_capacity }
import core.iter.Iterator
import core.text.Text
import nylon_syntax.Kind
import super.doctest.decimal
import super.html.json_string
import super.json.{ Json, JsonKind, JsonNode, parse_json }
import super.protocol.{ LSP_MESSAGE_BYTES, lsp_formatting, uri_from_path }
import super.symbols.{ ImportEntry, InitKind, LocalRenameError, ModuleDecl, NamedArgSite, Occurrence, Symbol, SymbolIndex, SymbolKind, SymbolMeta, SymbolRole, call_signatures, document_symbols, lexical_index, named_argument_sites, valid_rename_identifier }
import super.text.{ LineIndex, Position, TextRange, line_index, path_from_uri }

pub type LspSession {
    documents: Map<List<u8>, LineIndex>
    open_indices: Map<List<u8>, SymbolIndex>
    disk_documents: Map<List<u8>, LineIndex>
    disk_indices: Map<List<u8>, SymbolIndex>
    disk_uris: Map<List<u8>, List<u8>>
    workspace_roots: List<List<u8>>
    open_bytes: usize
    disk_bytes: usize
    initialized: bool
    shutdown: bool
    exited: bool
}

pub type LspUpdate {
    pub reply: List<u8>?
    pub changed_uri: List<u8>?
}

pub type LspDiagnostic {
    pub begin: usize
    pub end: usize
    pub severity: usize
    pub phase: read Text from static
    pub message: List<u8>
}

pub fn lsp_session(): LspSession {
    LspSession(
        Map<List<u8>, LineIndex>(),
        Map<List<u8>, SymbolIndex>(),
        Map<List<u8>, LineIndex>(),
        Map<List<u8>, SymbolIndex>(),
        Map<List<u8>, List<u8>>(),
        List<List<u8>>(),
        0usize, 0usize, false, false, false
    )
}

fn owned(read bytes: [u8]): List<u8> {
    var result = with_capacity<u8>(bytes.len())
    result.extend_from_slice(bytes)
    result
}

fn position(mut out: List<u8>, value: Position): Unit {
    out.extend_from_slice("{\"line\":".as_bytes())
    decimal(mut out, value.line)
    out.extend_from_slice(",\"character\":".as_bytes())
    decimal(mut out, value.character)
    out.push(b'}')
}

fn range(mut out: List<u8>, value: TextRange): Unit {
    out.extend_from_slice("{\"start\":".as_bytes())
    position(mut out, value.start)
    out.extend_from_slice(",\"end\":".as_bytes())
    position(mut out, value.end)
    out.push(b'}')
}

pub fn lsp_diagnostics(read uri: [u8], read lines: LineIndex, read diagnostics: [LspDiagnostic]): List<u8> {
    var out = owned("{\"jsonrpc\":\"2.0\",\"method\":\"textDocument/publishDiagnostics\",\"params\":{\"uri\":".as_bytes())
    json_string(mut out, uri)
    out.extend_from_slice(",\"diagnostics\":[".as_bytes())
    for i in 0usize..diagnostics.len() {
        if i != 0 { out.push(b',') }
        let issue = read diagnostics[i]
        out.extend_from_slice("{\"range\":".as_bytes())
        range(mut out, TextRange(lines.position(issue.begin), lines.position(issue.end)))
        out.extend_from_slice(",\"severity\":".as_bytes())
        decimal(mut out, issue.severity)
        out.extend_from_slice(",\"code\":".as_bytes())
        json_string(mut out, issue.phase.as_bytes())
        out.extend_from_slice(",\"source\":\"nylon\",\"message\":".as_bytes())
        json_string(mut out, issue.message.as_slice())
        out.push(b'}')
    }
    out.extend_from_slice("]}}".as_bytes())
    out
}

fn result(read id: [u8], read body: [u8]): List<u8> {
    var out = owned("{\"jsonrpc\":\"2.0\",\"id\":".as_bytes())
    out.extend_from_slice(id)
    out.extend_from_slice(",\"result\":".as_bytes())
    out.extend_from_slice(body)
    out.push(b'}')
    out
}

fn failure_reply(read id: [u8], code: usize, read message: [u8]): List<u8> {
    var out = owned("{\"jsonrpc\":\"2.0\",\"id\":".as_bytes())
    out.extend_from_slice(id)
    out.extend_from_slice(",\"error\":{\"code\":-".as_bytes())
    decimal(mut out, code)
    out.extend_from_slice(",\"message\":".as_bytes())
    json_string(mut out, message)
    out.extend_from_slice("}}".as_bytes())
    out
}

fn integer(read input: [u8], read json: Json, index: usize?): usize {
    let present(i) = index else { return 0usize }
    let node = json.nodes[i]
    if (node.kind as u32) != (JsonKind.Number as u32) { return 0usize }
    var value = 0usize
    for j in node.start..node.end {
        let byte = input[j]
        if byte < b'0' || byte > b'9' { return 0usize }
        let digit = (byte - b'0') as usize
        if value > (isize.MAX as usize - digit) / 10 { return 0usize }
        value = value * 10 + digit
    }
    value
}

fn position_of(read input: [u8], read json: Json, member: usize?): Position {
    Position(integer(input, json, json.member(member, "line".as_bytes())),
        integer(input, json, json.member(member, "character".as_bytes())))
}

fn edit_range(read input: [u8], read json: Json, member: usize?): TextRange? {
    if !member.is_present() { return none }
    present(TextRange(position_of(input, json, json.member(member, "start".as_bytes())),
        position_of(input, json, json.member(member, "end".as_bytes()))))
}

fn formatting_reply(read id: [u8], read document: LineIndex): List<u8> {
    let present(edits) = take lsp_formatting(document) else { return result(id, "null".as_bytes()) }
    var body = owned("[".as_bytes())
    for i in 0usize..edits.len() {
        if i != 0 { body.push(b',') }
        let edit = read edits[i]
        body.extend_from_slice("{\"range\":".as_bytes())
        range(mut body, edit.range)
        body.extend_from_slice(",\"newText\":".as_bytes())
        json_string(mut body, edit.text.as_slice())
        body.push(b'}')
    }
    body.push(b']')
    result(id, body.as_slice())
}

copy type SymbolFrame { owner: usize; next: usize }

fn symbols_reply(read id: [u8], read document: LineIndex): List<u8> {
    let symbols = document_symbols(document.contents())
    let root = symbols.len()
    var children = with_capacity<List<usize>>(root + 1)
    for _ in 0usize..root + 1 { children.push(List<usize>()) }
    for i in 0usize..symbols.len() {
        let symbol = read symbols[i]
        if symbol.kind.scoped() { continue }
        let owner = if let present(parent) = symbol.parent { parent } else { root }
        children[owner].push(i)
    }
    var stack = List<SymbolFrame>()
    stack.push(SymbolFrame(root, 0usize))
    var body = owned("[".as_bytes())
    while !stack.is_empty() {
        let last = stack.len() - 1
        let frame = stack[last]
        if frame.next == children[frame.owner].len() {
            body.extend_from_slice("]".as_bytes())
            if frame.owner != root { body.push(b'}') }
            let _ = stack.pop()
            continue
        }
        if frame.next != 0 { body.push(b',') }
        let i = children[frame.owner][frame.next]
        stack[last].next += 1
        let symbol = read symbols[i]
        let parent = if let present(owner) = symbol.parent { present(symbols[owner].kind) } else { none }
        body.extend_from_slice("{\"name\":".as_bytes())
        json_string(mut body, symbol.name.as_slice())
        body.extend_from_slice(",\"detail\":".as_bytes())
        json_string(mut body, symbol.detail.as_slice())
        body.extend_from_slice(",\"kind\":".as_bytes())
        decimal(mut body, symbol.kind.lsp_kind(parent))
        body.extend_from_slice(",\"range\":".as_bytes())
        range(mut body, TextRange(document.position(symbol.begin), document.position(symbol.end)))
        body.extend_from_slice(",\"selectionRange\":".as_bytes())
        range(mut body, TextRange(document.position(symbol.name_begin), document.position(symbol.name_end)))
        body.extend_from_slice(",\"children\":[".as_bytes())
        stack.push(SymbolFrame(i, 0usize))
    }
    result(id, body.as_slice())
}

copy enum Navigation { Hover, Definition, References }

type WorkspaceRef {
    uri: List<u8>
    path: List<u8>
    is_open: bool
}

type Workspace {
    files: List<WorkspaceRef>
    current: usize
}

copy type Target { file: usize; symbol: usize }
copy type Site { file: usize; begin: usize; end: usize }

enum Receiver {
    Module(usize, usize?)
    TypeName(List<u8>, List<u8>?, List<List<u8>>)
    Tuple(List<List<u8>>)
    Unknown
}

fn is_ascii_alpha(b: u8): bool { (b >= b'a' && b <= b'z') || (b >= b'A' && b <= b'Z') }

fn is_word_byte(b: u8): bool {
    (b >= b'a' && b <= b'z') || (b >= b'A' && b <= b'Z') || (b >= b'0' && b <= b'9') || b == b'_' || b >= 128u8
}

@cfg(target_os = "windows")
fn is_windows(): bool { true }

@cfg(not(target_os = "windows"))
fn is_windows(): bool { false }

pub fn fs_path_from_uri(read uri: [u8]): List<u8> {
    var p = path_from_uri(uri)
    if is_windows() && p.len() >= 3 && p[0usize] == b'/' && is_ascii_alpha(p[1usize]) && p[2usize] == b':' {
        var trimmed = with_capacity<u8>(p.len() - 1)
        trimmed.extend_from_slice(read p.as_slice()[1usize..p.len()])
        return trimmed
    }
    p
}

fn normalize_path_key(read raw: [u8]): List<u8> {
    var slash = with_capacity<u8>(raw.len())
    for b in raw {
        slash.push(if is_windows() && b == b'\\' { b'/' } else { b })
    }
    let slice = slash.as_slice()
    var prefix = List<u8>()
    var start = 0usize
    if is_windows() && slice.len() >= 2 && is_ascii_alpha(slice[0usize]) && slice[1usize] == b':' {
        let drive = if slice[0usize] >= b'A' && slice[0usize] <= b'Z' { slice[0usize] + (b'a' - b'A') } else { slice[0usize] }
        prefix.push(drive)
        prefix.push(b':')
        start = 2usize
        if start < slice.len() && slice[start] == b'/' {
            prefix.push(b'/')
            start += 1
        }
    } else if !slice.is_empty() && slice[0usize] == b'/' {
        prefix.push(b'/')
        start = 1usize
    }
    var parts = List<List<u8>>()
    var i = start
    while i <= slice.len() {
        var end = i
        while end < slice.len() && slice[end] != b'/' { end += 1 }
        if end > i {
            let seg = read slice[i..end]
            if seg == ".".as_bytes() {
                ()
            } else if seg == "..".as_bytes() {
                if !parts.is_empty() && parts[parts.len() - 1].as_slice() != "..".as_bytes() {
                    let _ = parts.pop()
                } else if prefix.is_empty() {
                    parts.push(owned(seg))
                }
            } else {
                parts.push(owned(seg))
            }
        }
        i = end + 1
    }
    var out = take prefix
    for k in 0usize..parts.len() {
        if k != 0 { out.push(b'/') }
        out.extend_from_slice(parts[k].as_slice())
    }
    out
}

fn uri_from_fs_path(read raw: [u8]): List<u8> {
    var slash = with_capacity<u8>(raw.len())
    for b in raw {
        slash.push(if is_windows() && b == b'\\' { b'/' } else { b })
    }
    if !slash.is_empty() && slash[0usize] == b'/' {
        return uri_from_path(slash.as_slice())
    }
    var prefixed = with_capacity<u8>(slash.len() + 1)
    prefixed.push(b'/')
    prefixed.extend_from_slice(slash.as_slice())
    uri_from_path(prefixed.as_slice())
}

fn path_parent_dir(read p: [u8]): List<u8> {
    var end = p.len()
    while end != 0 && (p[end - 1] == b'/' || (is_windows() && p[end - 1] == b'\\')) { end -= 1 }
    while end != 0 && p[end - 1] != b'/' && !(is_windows() && p[end - 1] == b'\\') { end -= 1 }
    while end > 1 && (p[end - 1] == b'/' || (is_windows() && p[end - 1] == b'\\')) {
        if is_windows() && end == 3 && p[1usize] == b':' { break }
        end -= 1
    }
    if end == 0 { return List<u8>() }
    owned(read p[0usize..end])
}

fn path_stem(read p: [u8]): List<u8> {
    var end = p.len()
    while end != 0 && (p[end - 1] == b'/' || (is_windows() && p[end - 1] == b'\\')) { end -= 1 }
    var start = end
    while start != 0 && p[start - 1] != b'/' && !(is_windows() && p[start - 1] == b'\\') { start -= 1 }
    var dot = end
    var k = end
    while k > start {
        k -= 1
        if p[k] == b'.' { dot = k; break }
    }
    if dot <= start { dot = end }
    owned(read p[start..dot])
}

fn join_fs_path(read dir: [u8], read child: [u8]): List<u8> {
    if dir.is_empty() { return owned(child) }
    var out = owned(dir)
    let last = out[out.len() - 1]
    if last != b'/' && !(is_windows() && last == b'\\') { out.push(b'/') }
    out.extend_from_slice(child)
    out
}

fn path_ends_with_mt(read p: [u8]): bool { p.ends_with(".ny".as_bytes()) }

fn trim_ascii(read bytes: [u8]): read [u8] from bytes {
    var s = 0usize
    var e = bytes.len()
    while s < e && " \t\r\n".as_bytes().contains(bytes[s]) { s += 1 }
    while e > s && " \t\r\n".as_bytes().contains(bytes[e - 1]) { e -= 1 }
    read bytes[s..e]
}

fn strip_type_modifiers(read raw: [u8]): List<u8> {
    var cur = trim_ascii(raw)
    loop {
        if cur.starts_with("read ".as_bytes()) { cur = trim_ascii(read cur[5usize..cur.len()]) }
        else if cur.starts_with("mut ".as_bytes()) { cur = trim_ascii(read cur[4usize..cur.len()]) }
        else if cur.starts_with("take ".as_bytes()) { cur = trim_ascii(read cur[5usize..cur.len()]) }
        else if cur.starts_with("pinned ".as_bytes()) { cur = trim_ascii(read cur[7usize..cur.len()]) }
        else { break }
    }
    var depth = 0i32
    var i = 0usize
    while i < cur.len() {
        let b = cur[i]
        if b == b'(' || b == b'[' || b == b'<' { depth += 1 }
        else if b == b')' || b == b']' || (b == b'>' && (i == 0 || cur[i - 1] != b'-')) {
            if depth > 0 { depth -= 1 }
        } else if depth == 0 && cur.len() - i >= 6 && (read cur[i..i + 6]) == " from ".as_bytes() {
            cur = trim_ascii(read cur[0usize..i])
            break
        }
        i += 1
    }
    owned(cur)
}

fn unwrap_optional_text(read raw: [u8]): List<u8>? {
    let cleaned = strip_type_modifiers(raw)
    let slice = cleaned.as_slice()
    if !slice.is_empty() && slice[slice.len() - 1] == b'?' {
        return present(strip_type_modifiers(read slice[0usize..slice.len() - 1]))
    }
    none
}

fn split_top_level_commas(read inner: [u8]): List<List<u8>> {
    var out = List<List<u8>>()
    var start = 0usize
    var depth = 0i32
    for i in 0usize..inner.len() {
        let b = inner[i]
        if b == b'(' || b == b'[' || b == b'<' { depth += 1 }
        else if b == b')' || b == b']' || (b == b'>' && (i == 0 || inner[i - 1] != b'-')) {
            if depth > 0 { depth -= 1 }
        } else if b == b',' && depth == 0 {
            let part = strip_type_modifiers(read inner[start..i])
            if !part.is_empty() { out.push(take part) }
            start = i + 1
        }
    }
    if start < inner.len() {
        let part = strip_type_modifiers(read inner[start..inner.len()])
        if !part.is_empty() { out.push(take part) }
    }
    out
}

fn split_type_parts(read raw: [u8]): (List<u8>, List<u8>?, List<List<u8>>) {
    let cleaned = strip_type_modifiers(raw)
    var s = cleaned.as_slice()
    if !s.is_empty() && s[s.len() - 1] == b'?' {
        s = trim_ascii(read s[0usize..s.len() - 1])
    }
    var args = List<List<u8>>()
    if !s.is_empty() && s[s.len() - 1] == b'>' {
        var depth = 0i32
        var i = s.len()
        var open_angle = s.len()
        while i != 0 {
            i -= 1
            if s[i] == b'>' { depth += 1 }
            else if s[i] == b'<' {
                depth -= 1
                if depth == 0 { open_angle = i; break }
            }
        }
        if open_angle < s.len() {
            args = split_top_level_commas(read s[open_angle + 1..s.len() - 1])
            s = trim_ascii(read s[0usize..open_angle])
        }
    }
    var last_dot: usize? = none
    for i in 0usize..s.len() {
        if s[i] == b'.' { last_dot = present(i) }
    }
    if let present(dot) = last_dot {
        (owned(trim_ascii(read s[dot + 1..s.len()])), present(owned(trim_ascii(read s[0usize..dot]))), take args)
    } else {
        (owned(s), none, take args)
    }
}

fn unwrap_element_type(read raw: [u8]): List<u8>? {
    let cleaned = strip_type_modifiers(raw)
    let s = cleaned.as_slice()
    if s.len() >= 2 && s[0usize] == b'[' && s[s.len() - 1] == b']' {
        var inner = read s[1usize..s.len() - 1]
        var depth = 0i32
        for i in 0usize..inner.len() {
            let b = inner[i]
            if b == b'(' || b == b'[' || b == b'<' { depth += 1 }
            else if b == b')' || b == b']' || b == b'>' { if depth > 0 { depth -= 1 } }
            else if b == b';' && depth == 0 {
                inner = read inner[0usize..i]
                break
            }
        }
        let elem = strip_type_modifiers(inner)
        if !elem.is_empty() { return present(take elem) }
    }
    let (base, _, args) = split_type_parts(s)
    if (base.as_slice() == "List".as_bytes() || base.as_slice() == "Set".as_bytes() ||
        base.as_slice() == "Slice".as_bytes()) && !args.is_empty() {
        return present(owned(args[0usize].as_slice()))
    }
    if base.as_slice() == "Map".as_bytes() && args.len() >= 2 {
        return present(owned(args[1usize].as_slice()))
    }
    none
}

fn unwrap_tuple_element(read raw: [u8], idx: usize): List<u8>? {
    let cleaned = strip_type_modifiers(raw)
    let s = cleaned.as_slice()
    if s.len() >= 2 && s[0usize] == b'(' && s[s.len() - 1] == b')' {
        let elems = split_top_level_commas(read s[1usize..s.len() - 1])
        if idx < elems.len() { return present(owned(elems[idx].as_slice())) }
    }
    none
}

fn substitute_type(read raw: [u8], read self_type: [u8], read params: [List<u8>], read args: [List<u8>]): List<u8> {
    let cleaned = strip_type_modifiers(raw)
    let s = cleaned.as_slice()
    if s == "Self".as_bytes() && !self_type.is_empty() { return owned(self_type) }
    for i in 0usize..params.len() {
        if i < args.len() && s == params[i].as_slice() {
            return owned(args[i].as_slice())
        }
    }
    if !s.is_empty() && s[s.len() - 1] == b'?' {
        let inner = substitute_type(read s[0usize..s.len() - 1], self_type, params, args)
        var out = take inner
        out.push(b'?')
        return out
    }
    if s.len() >= 2 && s[0usize] == b'[' && s[s.len() - 1] == b']' {
        let inner = substitute_type(read s[1usize..s.len() - 1], self_type, params, args)
        var out = owned("[".as_bytes())
        out.extend_from_slice(inner.as_slice())
        out.push(b']')
        return out
    }
    let (base, qual, t_args) = split_type_parts(s)
    if !t_args.is_empty() {
        var out = List<u8>()
        if let present(q) = qual {
            out.extend_from_slice(q.as_slice())
            out.push(b'.')
        }
        out.extend_from_slice(base.as_slice())
        out.push(b'<')
        for k in 0usize..t_args.len() {
            if k != 0 { out.extend_from_slice(", ".as_bytes()) }
            let sub = substitute_type(t_args[k].as_slice(), self_type, params, args)
            out.extend_from_slice(sub.as_slice())
        }
        out.push(b'>')
        return out
    }
    owned(s)
}

fn receiver_from_type_text(read raw: [u8]): Receiver {
    let cleaned = strip_type_modifiers(raw)
    let s = cleaned.as_slice()
    if s.is_empty() { return Receiver.Unknown }
    if s.len() >= 2 && s[0usize] == b'(' && s[s.len() - 1] == b')' {
        return Receiver.Tuple(split_top_level_commas(read s[1usize..s.len() - 1]))
    }
    let (base, qual, args) = split_type_parts(s)
    if base.is_empty() { return Receiver.Unknown }
    Receiver.TypeName(take base, take qual, take args)
}

fn push_unique_target(mut out: List<Target>, t: Target): Unit {
    for existing in out.as_slice() {
        if existing.file == t.file && existing.symbol == t.symbol { return }
    }
    out.push(t)
}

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

fn find_external_module_file(read session: LspSession, read space: Workspace, from_file: usize, read mod_name: [u8]): usize? {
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

fn find_parent_module_file(read session: LspSession, read space: Workspace, from_file: usize): usize? {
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

fn find_workspace_module_by_name(read session: LspSession, read space: Workspace, read mod_name: [u8]): usize? {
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

fn resolve_module_target(read session: LspSession, read space: Workspace, from_file: usize, from_inline: usize?,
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

fn find_in_module(read session: LspSession, read space: Workspace, mod_file: usize, inline_mod: usize?,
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

fn resolve_import_entry(read session: LspSession, read space: Workspace, from_file: usize,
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

fn resolve_lexical_nonscoped(read session: LspSession, read space: Workspace, from_file: usize,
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

fn is_type_declaration(kind: SymbolKind): bool {
    match kind {
        SymbolKind.Type | SymbolKind.Union | SymbolKind.Enumeration | SymbolKind.Interface | SymbolKind.Alias => true,
        _ => false
    }
}

fn find_type_targets(read session: LspSession, read space: Workspace, from_file: usize,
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

fn find_members_of_type(read session: LspSession, read space: Workspace, from_file: usize,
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

fn enclosing_type_name(read session: LspSession, read space: Workspace, file: usize, offset: usize): (List<u8>, List<List<u8>>)? {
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

fn find_visible_scoped(read idx: SymbolIndex, read name: [u8], offset: usize): usize? {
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

fn resolve_binding_type(read session: LspSession, read space: Workspace, file: usize, sym_id: usize, depth: usize): List<u8>? {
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

fn find_matching_angle_open(read idx: SymbolIndex, read bytes: [u8], close_tok: usize, floor: usize): usize? {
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

fn resolve_receiver_tokens(read session: LspSession, read space: Workspace, file: usize,
    expr_begin: usize, expr_end: usize, depth: usize): Receiver {
    if depth > 8 || expr_begin >= expr_end { return Receiver.Unknown }
    let idx = session.file_index(space.files[file])
    let bytes = session.file_lines(space.files[file]).contents()
    var b = expr_begin
    var e = expr_end
    while b < e && idx.tokens[b].kind.is(Kind.Newline) { b += 1 }
    while e > b && idx.tokens[e - 1].kind.is(Kind.Newline) { e -= 1 }
    if b >= e { return Receiver.Unknown }
    if b + 1 == e {
        let tok = idx.tokens[b]
        if tok.kind.is(Kind.Word) {
            let name = idx.token_spelling(bytes, b)
            let off = tok.span.begin as usize
            if name == "self".as_bytes() {
                match take enclosing_type_name(session, space, file, off) {
                    present((t_name, t_args)) => { return Receiver.TypeName(take t_name, none, take t_args) },
                    none => {}
                }
            }
            if name == "super".as_bytes() {
                let inline_mod = idx.enclosing_module(off)
                if let present(m) = inline_mod {
                    return Receiver.Module(file, idx.symbols[m].parent)
                }
                if let present(pf) = find_parent_module_file(session, space, file) {
                    return Receiver.Module(pf, none)
                }
                return Receiver.Unknown
            }
            if let present(local_id) = find_visible_scoped(idx, name, off) {
                if let present(t_str) = resolve_binding_type(session, space, file, local_id, depth + 1) {
                    return receiver_from_type_text(t_str.as_slice())
                }
                return Receiver.Unknown
            }
            let scope_mod = idx.enclosing_module(off)
            for m in idx.modules.as_slice() {
                if m.parent != scope_mod || m.name.as_slice() != name { continue }
                if !m.is_external { return Receiver.Module(file, present(m.symbol_id)) }
                if let present(ef) = find_external_module_file(session, space, file, name) {
                    return Receiver.Module(ef, none)
                }
            }
            for imp in idx.imports.as_slice() {
                if imp.parent != scope_mod || imp.is_glob || imp.bound_name.as_slice() != name { continue }
                let imp_targets = resolve_import_entry(session, space, file, imp, 0usize)
                if !imp_targets.is_empty() {
                    let t = imp_targets[0usize]
                    let t_idx = session.file_index(space.files[t.file])
                    let sym = read t_idx.symbols[t.symbol]
                    if (sym.kind as u32) == (SymbolKind.Module as u32) {
                        return Receiver.Module(t.file, present(t.symbol))
                    }
                    if is_type_declaration(sym.kind) {
                        return Receiver.TypeName(owned(sym.name.as_slice()), none, List<List<u8>>())
                    }
                    if let present(t_str) = resolve_binding_type(session, space, t.file, t.symbol, depth + 1) {
                        return receiver_from_type_text(t_str.as_slice())
                    }
                }
                if let present((tf, ti)) = resolve_module_target(session, space, file, scope_mod, imp.path.as_slice(), 0usize) {
                    return Receiver.Module(tf, ti)
                }
            }
            for t in resolve_lexical_nonscoped(session, space, file, off, name).as_slice() {
                let t_idx = session.file_index(space.files[t.file])
                let sym = read t_idx.symbols[t.symbol]
                if (sym.kind as u32) == (SymbolKind.Module as u32) {
                    if !t_idx.modules.is_empty() {
                        for m in t_idx.modules.as_slice() {
                            if m.symbol_id == t.symbol {
                                if !m.is_external { return Receiver.Module(t.file, present(t.symbol)) }
                                if let present(ef) = find_external_module_file(session, space, t.file, name) {
                                    return Receiver.Module(ef, none)
                                }
                            }
                        }
                    }
                    return Receiver.Module(t.file, present(t.symbol))
                }
                if is_type_declaration(sym.kind) {
                    return Receiver.TypeName(owned(sym.name.as_slice()), none, List<List<u8>>())
                }
                if (sym.kind as u32) == (SymbolKind.Static as u32) || (sym.kind as u32) == (SymbolKind.Constant as u32) {
                    if let present(t_str) = resolve_binding_type(session, space, t.file, t.symbol, depth + 1) {
                        return receiver_from_type_text(t_str.as_slice())
                    }
                }
            }
            if let present(ws_f) = find_workspace_module_by_name(session, space, name) {
                return Receiver.Module(ws_f, none)
            }
            return Receiver.Unknown
        }
    }
    if e - b >= 3 && idx.tokens[e - 1].kind.is(Kind.Word) {
        let dot_s = idx.token_spelling(bytes, e - 2)
        if dot_s == ".".as_bytes() || dot_s == "?.".as_bytes() {
            let member = idx.token_spelling(bytes, e - 1)
            let left = resolve_receiver_tokens(session, space, file, b, e - 2, depth + 1)
            match left {
                Receiver.Module(m_file, m_inline) => {
                    let m_idx = session.file_index(space.files[m_file])
                    for m in m_idx.modules.as_slice() {
                        if m.parent != m_inline || m.name.as_slice() != member { continue }
                        if !m.is_external { return Receiver.Module(m_file, present(m.symbol_id)) }
                        if let present(ef) = find_external_module_file(session, space, m_file, member) {
                            return Receiver.Module(ef, none)
                        }
                    }
                    for found in find_in_module(session, space, m_file, m_inline, member, 0usize).as_slice() {
                        let f_idx = session.file_index(space.files[found.file])
                        let sym = read f_idx.symbols[found.symbol]
                        if (sym.kind as u32) == (SymbolKind.Module as u32) {
                            return Receiver.Module(found.file, present(found.symbol))
                        }
                        if is_type_declaration(sym.kind) {
                            return Receiver.TypeName(owned(sym.name.as_slice()), none, List<List<u8>>())
                        }
                        if let present(t_str) = resolve_binding_type(session, space, found.file, found.symbol, depth + 1) {
                            return receiver_from_type_text(t_str.as_slice())
                        }
                    }
                    return Receiver.Unknown
                },
                Receiver.TypeName(t_name, qual, t_args) => {
                    let q_slice = if let present(q) = qual.as_view() { q.as_slice() } else { "".as_bytes() }
                    let hits = find_members_of_type(session, space, file, t_name.as_slice(), q_slice, member, 0usize)
                    for h in hits.as_slice() {
                        let h_idx = session.file_index(space.files[h.file])
                        let h_sym = read h_idx.symbols[h.symbol]
                        if (h_sym.kind as u32) == (SymbolKind.Field as u32) {
                            if let present(f_type) = resolve_binding_type(session, space, h.file, h.symbol, depth + 1) {
                                let empty_params = List<List<u8>>()
                                let params = if let present(parent_id) = h_sym.parent {
                                    read h_idx.meta[parent_id].generic_params
                                } else { read empty_params }
                                var sub = substitute_type(f_type.as_slice(), t_name.as_slice(), params.as_slice(), t_args.as_slice())
                                if dot_s == "?.".as_bytes() {
                                    match take unwrap_optional_text(sub.as_slice()) {
                                        present(unwrapped) => { sub = take unwrapped },
                                        none => {}
                                    }
                                }
                                return receiver_from_type_text(sub.as_slice())
                            }
                        } else if (h_sym.kind as u32) == (SymbolKind.Variant as u32) {
                            return Receiver.TypeName(owned(t_name.as_slice()), if let present(q) = qual.as_view() { present(owned(q.as_slice())) } else { none }, List<List<u8>>())
                        }
                    }
                    return Receiver.Unknown
                },
                _ => { return Receiver.Unknown }
            }
        }
    }
    if let present(t_str) = resolve_expr_type(session, space, file, b, e, depth + 1) {
        return receiver_from_type_text(t_str.as_slice())
    }
    Receiver.Unknown
}

fn resolve_expr_type(read session: LspSession, read space: Workspace, file: usize,
    expr_begin: usize, expr_end: usize, depth: usize): List<u8>? {
    if depth > 8 || expr_begin >= expr_end { return none }
    let idx = session.file_index(space.files[file])
    let bytes = session.file_lines(space.files[file]).contents()
    var b = expr_begin
    var e = expr_end
    while b < e && idx.tokens[b].kind.is(Kind.Newline) { b += 1 }
    while e > b && (idx.tokens[e - 1].kind.is(Kind.Newline) || idx.token_spelling(bytes, e - 1) == ";".as_bytes()) { e -= 1 }
    while b < e {
        let s = idx.token_spelling(bytes, b)
        if s == "try".as_bytes() || s == "capture".as_bytes() || s == "take".as_bytes() ||
            s == "read".as_bytes() || s == "mut".as_bytes() || s == "await".as_bytes() ||
            s == "unsafe".as_bytes() || s == "*".as_bytes() {
            b += 1
        } else { break }
    }
    if b >= e { return none }
    var k = b
    while k < e {
        let s = idx.token_spelling(bytes, k)
        if s == "(".as_bytes() || s == "[".as_bytes() || s == "{".as_bytes() {
            let p = idx.pairs[k]
            if p < e { k = p + 1; continue }
        }
        if s == "as".as_bytes() && k + 1 < e {
            var out = List<u8>()
            for t in k + 1..e {
                if !idx.tokens[t].kind.is(Kind.Newline) {
                    if !out.is_empty() && idx.tokens[t].kind.is(Kind.Word) && idx.tokens[t - 1].kind.is(Kind.Word) {
                        out.push(b' ')
                    }
                    out.extend_from_slice(idx.token_spelling(bytes, t))
                }
            }
            if !out.is_empty() { return present(take out) }
        }
        k += 1
    }
    if b + 1 == e {
        let tok = idx.tokens[b]
        let s = idx.token_spelling(bytes, b)
        if tok.kind.is(Kind.Text) || tok.kind.is(Kind.PrefixedText) || tok.kind.is(Kind.FormatClose) {
            return present(owned("Text".as_bytes()))
        }
        if tok.kind.is(Kind.Character) { return present(owned("char".as_bytes())) }
        if tok.kind.is(Kind.Byte) { return present(owned("u8".as_bytes())) }
        if tok.kind.is(Kind.Integer) {
            for suf in ["usize", "isize", "u64", "i64", "u32", "i32", "u16", "i16", "u8", "i8"] {
                if s.ends_with(suf.as_bytes()) { return present(owned(suf.as_bytes())) }
            }
            return present(owned("i32".as_bytes()))
        }
        if tok.kind.is(Kind.Floating) {
            if s.ends_with("f32".as_bytes()) { return present(owned("f32".as_bytes())) }
            return present(owned("f64".as_bytes()))
        }
        if s == "true".as_bytes() || s == "false".as_bytes() { return present(owned("bool".as_bytes())) }
        if tok.kind.is(Kind.Word) {
            let off = tok.span.begin as usize
            if s == "self".as_bytes() {
                match take enclosing_type_name(session, space, file, off) {
                    present((t_name, _)) => { return present(take t_name) },
                    none => {}
                }
            }
            if let present(local_id) = find_visible_scoped(idx, s, off) {
                return resolve_binding_type(session, space, file, local_id, depth + 1)
            }
            for t in resolve_lexical_nonscoped(session, space, file, off, s).as_slice() {
                let t_idx = session.file_index(space.files[t.file])
                let sym = read t_idx.symbols[t.symbol]
                if is_type_declaration(sym.kind) { return present(owned(sym.name.as_slice())) }
                if (sym.kind as u32) == (SymbolKind.Static as u32) || (sym.kind as u32) == (SymbolKind.Constant as u32) {
                    return resolve_binding_type(session, space, t.file, t.symbol, depth + 1)
                }
            }
        }
        return none
    }
    let last = e - 1
    let last_tok = idx.tokens[last]
    let last_s = idx.token_spelling(bytes, last)
    if last_tok.kind.is(Kind.FormatClose) { return present(owned("String".as_bytes())) }
    if last_s == ")".as_bytes() {
        let open = idx.rev_pairs[last]
        if open >= idx.tokens.len() || open < b { return none }
        if open == b {
            return resolve_expr_type(session, space, file, open + 1, last, depth + 1)
        }
        var callee = open - 1
        var gen_args = List<u8>()
        let cs = idx.token_spelling(bytes, callee)
        if (cs == ">".as_bytes() || cs == ">>".as_bytes()) && callee > b {
            if let present(g_open) = find_matching_angle_open(idx, bytes, callee, b) {
                for gt in g_open..callee + 1 { gen_args.extend_from_slice(idx.token_spelling(bytes, gt)) }
                if g_open > b { callee = g_open - 1 } else { return none }
            }
        }
        if !idx.tokens[callee].kind.is(Kind.Word) { return none }
        let c_name = idx.token_spelling(bytes, callee)
        if callee == b {
            if c_name == "present".as_bytes() {
                let present(inner) = take resolve_expr_type(session, space, file, open + 1, last, depth + 1) else { return none }
                var opt = take inner
                opt.push(b'?')
                return present(take opt)
            }
            if c_name == "success".as_bytes() || c_name == "failure".as_bytes() {
                return present(owned("Outcome".as_bytes()))
            }
            let off = idx.tokens[callee].span.begin as usize
            for t in resolve_lexical_nonscoped(session, space, file, off, c_name).as_slice() {
                let t_idx = session.file_index(space.files[t.file])
                let sym = read t_idx.symbols[t.symbol]
                if is_type_declaration(sym.kind) {
                    var out = owned(sym.name.as_slice())
                    out.extend_from_slice(gen_args.as_slice())
                    return present(take out)
                }
                if (sym.kind as u32) == (SymbolKind.Function as u32) && !t_idx.meta[t.symbol].type_expr.is_empty() {
                    return present(strip_type_modifiers(t_idx.meta[t.symbol].type_expr.as_slice()))
                }
            }
            return none
        }
        if callee >= b + 2 {
            let dot_s = idx.token_spelling(bytes, callee - 1)
            if dot_s == ".".as_bytes() || dot_s == "?.".as_bytes() {
                let recv = resolve_receiver_tokens(session, space, file, b, callee - 1, depth + 1)
                match recv {
                    Receiver.Module(m_file, m_inline) => {
                        for found in find_in_module(session, space, m_file, m_inline, c_name, 0usize).as_slice() {
                            let f_idx = session.file_index(space.files[found.file])
                            let f_sym = read f_idx.symbols[found.symbol]
                            if is_type_declaration(f_sym.kind) {
                                var out = owned(f_sym.name.as_slice())
                                out.extend_from_slice(gen_args.as_slice())
                                return present(take out)
                            }
                            if (f_sym.kind as u32) == (SymbolKind.Function as u32) && !f_idx.meta[found.symbol].type_expr.is_empty() {
                                return present(strip_type_modifiers(f_idx.meta[found.symbol].type_expr.as_slice()))
                            }
                        }
                    },
                    Receiver.TypeName(t_name, qual, t_args) => {
                        let q_slice = if let present(q) = qual.as_view() { q.as_slice() } else { "".as_bytes() }
                        for found in find_members_of_type(session, space, file, t_name.as_slice(), q_slice, c_name, 0usize).as_slice() {
                            let f_idx = session.file_index(space.files[found.file])
                            let f_sym = read f_idx.symbols[found.symbol]
                            if (f_sym.kind as u32) == (SymbolKind.Function as u32) && !f_idx.meta[found.symbol].type_expr.is_empty() {
                                let empty_params = List<List<u8>>()
                                let params = if let present(parent_id) = f_sym.parent {
                                    read f_idx.meta[parent_id].generic_params
                                } else { read empty_params }
                                var sub = substitute_type(f_idx.meta[found.symbol].type_expr.as_slice(),
                                    t_name.as_slice(), params.as_slice(), t_args.as_slice())
                                if dot_s == "?.".as_bytes() {
                                    match take unwrap_optional_text(sub.as_slice()) {
                                        present(unwrapped) => { sub = take unwrapped },
                                        none => {}
                                    }
                                }
                                return present(take sub)
                            }
                        }
                    },
                    _ => ()
                }
            }
        }
        return none
    }
    if last_s == "]".as_bytes() {
        let open = idx.rev_pairs[last]
        if open >= idx.tokens.len() || open < b { return none }
        if open > b {
            if let present(arr_t) = resolve_expr_type(session, space, file, b, open, depth + 1) {
                return unwrap_element_type(arr_t.as_slice())
            }
        }
        return none
    }
    if e - b >= 3 && idx.tokens[last].kind.is(Kind.Word) {
        let dot_s = idx.token_spelling(bytes, last - 1)
        if dot_s == ".".as_bytes() || dot_s == "?.".as_bytes() {
            let member = idx.token_spelling(bytes, last)
            let recv = resolve_receiver_tokens(session, space, file, b, last - 1, depth + 1)
            match recv {
                Receiver.Module(m_file, m_inline) => {
                    for found in find_in_module(session, space, m_file, m_inline, member, 0usize).as_slice() {
                        let f_idx = session.file_index(space.files[found.file])
                        let f_sym = read f_idx.symbols[found.symbol]
                        if is_type_declaration(f_sym.kind) { return present(owned(f_sym.name.as_slice())) }
                        if (f_sym.kind as u32) == (SymbolKind.Static as u32) || (f_sym.kind as u32) == (SymbolKind.Constant as u32) {
                            return resolve_binding_type(session, space, found.file, found.symbol, depth + 1)
                        }
                    }
                },
                Receiver.TypeName(t_name, qual, t_args) => {
                    let q_slice = if let present(q) = qual.as_view() { q.as_slice() } else { "".as_bytes() }
                    for found in find_members_of_type(session, space, file, t_name.as_slice(), q_slice, member, 0usize).as_slice() {
                        let f_idx = session.file_index(space.files[found.file])
                        let f_sym = read f_idx.symbols[found.symbol]
                        if (f_sym.kind as u32) == (SymbolKind.Field as u32) {
                            if let present(ft) = resolve_binding_type(session, space, found.file, found.symbol, depth + 1) {
                                let empty_params = List<List<u8>>()
                                let params = if let present(parent_id) = f_sym.parent {
                                    read f_idx.meta[parent_id].generic_params
                                } else { read empty_params }
                                var sub = substitute_type(ft.as_slice(), t_name.as_slice(), params.as_slice(), t_args.as_slice())
                                if dot_s == "?.".as_bytes() {
                                    match take unwrap_optional_text(sub.as_slice()) {
                                        present(unwrapped) => { sub = take unwrapped },
                                        none => {}
                                    }
                                }
                                return present(take sub)
                            }
                        } else if (f_sym.kind as u32) == (SymbolKind.Variant as u32) {
                            return present(owned(t_name.as_slice()))
                        }
                    }
                },
                _ => ()
            }
        }
    }
    none
}

fn find_receiver_expr_start(read idx: SymbolIndex, read bytes: [u8], dot_tok: usize): usize {
    var cur = dot_tok
    while cur != 0 {
        let prev = cur - 1
        let s = idx.token_spelling(bytes, prev)
        if s == ")".as_bytes() || s == "]".as_bytes() {
            let open = idx.rev_pairs[prev]
            if open >= idx.tokens.len() { return cur }
            cur = open
            if cur == 0 { return cur }
            let before = idx.token_spelling(bytes, cur - 1)
            if before == ">".as_bytes() || before == ">>".as_bytes() {
                if let present(g_open) = find_matching_angle_open(idx, bytes, cur - 1, 0usize) {
                    cur = g_open
                    if cur == 0 { return cur }
                } else { return cur }
            }
            let b_tok = idx.tokens[cur - 1]
            let b_s = idx.token_spelling(bytes, cur - 1)
            if b_tok.kind.is(Kind.Word) || b_s == ")".as_bytes() || b_s == "]".as_bytes() {
                continue
            }
            return cur
        }
        if s == ">".as_bytes() || s == ">>".as_bytes() {
            if let present(g_open) = find_matching_angle_open(idx, bytes, prev, 0usize) {
                cur = g_open
                continue
            }
            return cur
        }
        let tok = idx.tokens[prev]
        if tok.kind.is(Kind.Word) || tok.kind.is(Kind.Text) || tok.kind.is(Kind.PrefixedText) ||
            tok.kind.is(Kind.Integer) || tok.kind.is(Kind.Floating) || tok.kind.is(Kind.Character) ||
            tok.kind.is(Kind.Byte) || tok.kind.is(Kind.FormatClose) {
            cur = prev
            if cur >= 2 {
                let d = idx.token_spelling(bytes, cur - 1)
                if d == ".".as_bytes() || d == "?.".as_bytes() {
                    cur -= 1
                    continue
                }
            }
            return cur
        }
        return cur
    }
    cur
}

fn resolve_receiver_at(read session: LspSession, read space: Workspace, file: usize, dot_tok: usize, depth: usize): Receiver {
    let idx = session.file_index(space.files[file])
    let bytes = session.file_lines(space.files[file]).contents()
    let expr_begin = find_receiver_expr_start(idx, bytes, dot_tok)
    if expr_begin >= dot_tok { return Receiver.Unknown }
    resolve_receiver_tokens(session, space, file, expr_begin, dot_tok, depth)
}

fn resolve_import_occurrence(read session: LspSession, read space: Workspace, file: usize, offset: usize): List<Target>? {
    let idx = session.file_index(space.files[file])
    for imp in idx.imports.as_slice() {
        for p_idx in 0usize..imp.path_offsets.len() {
            let (sb, se) = imp.path_offsets[p_idx]
            if offset >= sb && offset <= se {
                let segs = read imp.path.as_slice()[0usize..p_idx + 1]
                let is_group_item = imp.member.is_present() && imp.member_begin != imp.path_offsets[imp.path.len() - 1].0
                if p_idx + 1 == imp.path.len() && !imp.is_glob && !is_group_item {
                    let hits = resolve_import_entry(session, space, file, imp, 0usize)
                    if !hits.is_empty() { return present(take hits) }
                }
                if let present((tf, ti)) = resolve_module_target(session, space, file, imp.parent, segs, 0usize) {
                    var out = List<Target>()
                    if let present(inline_id) = ti { out.push(Target(tf, inline_id)) }
                    else {
                        let t_idx = session.file_index(space.files[tf])
                        if !t_idx.symbols.is_empty() { out.push(Target(tf, 0usize)) }
                    }
                    return present(take out)
                }
                return present(List<Target>())
            }
        }
        if imp.member.is_present() && offset >= imp.member_begin && offset <= imp.member_end {
            return present(resolve_import_entry(session, space, file, imp, 0usize))
        }
        if !imp.is_glob && offset >= imp.span_begin && offset <= imp.span_end {
            return present(resolve_import_entry(session, space, file, imp, 0usize))
        }
    }
    none
}

fn resolve_targets_at(read session: LspSession, read space: Workspace, file: usize, offset: usize): List<Target> {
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

fn references_at(read session: LspSession, read space: Workspace, file: usize, offset: usize,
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

fn workspace_navigation_reply(read session: LspSession, read space: Workspace, read id: [u8], at: Position,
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

fn offer(mut out: List<u8>, read name: [u8], kind: usize): Unit {
    if out.len() != 1 { out.push(b',') }
    out.extend_from_slice("{\"label\":".as_bytes())
    json_string(mut out, name)
    out.extend_from_slice(",\"kind\":".as_bytes())
    decimal(mut out, kind)
}

fn emit_completion_symbol(mut body: List<u8>, mut emitted: Set<List<u8>>, read item: Symbol, read prefix: [u8]): Unit {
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

fn find_dot_token_before(read idx: SymbolIndex, before: usize): usize? {
    if before == 0 { return none }
    for t in 0usize..idx.tokens.len() {
        if (idx.tokens[t].span.end as usize) == before { return present(t) }
    }
    none
}

fn workspace_completion_reply(read session: LspSession, read space: Workspace, read id: [u8], position: Position): List<u8> {
    let cur_ref = read space.files[space.current]
    let document = session.file_lines(cur_ref)
    let index = session.file_index(cur_ref)
    let bytes = document.contents()
    let offset = document.offset(position)
    var begin = offset
    while begin != 0 {
        if !is_word_byte(bytes[begin - 1]) { break }
        begin -= 1
    }
    let prefix = read bytes[begin..offset]
    var before = begin
    while before != 0 && " \t\r\n\u{b}\u{c}".as_bytes().contains(bytes[before - 1]) { before -= 1 }
    let member = before != 0 && bytes[before - 1] == b'.'
    var emitted = Set<List<u8>>()
    var body = owned("[".as_bytes())
    if member {
        var resolved = false
        if let present(dot_tok) = find_dot_token_before(index, before) {
            let recv = resolve_receiver_at(session, space, space.current, dot_tok, 0usize)
            match recv {
                Receiver.Module(m_file, m_inline) => {
                    resolved = true
                    let m_idx = session.file_index(space.files[m_file])
                    let same_file = m_file == space.current
                    for i in 0usize..m_idx.symbols.len() {
                        let sym = read m_idx.symbols[i]
                        if sym.parent != m_inline || sym.kind.scoped() { continue }
                        if !same_file && !m_idx.meta[i].is_pub { continue }
                        emit_completion_symbol(mut body, mut emitted, sym, prefix)
                    }
                    for imp in m_idx.imports.as_slice() {
                        if !imp.is_pub || imp.parent != m_inline || imp.is_glob { continue }
                        for found in resolve_import_entry(session, space, m_file, imp, 0usize).as_slice() {
                            let f_sym = read session.file_index(space.files[found.file]).symbols[found.symbol]
                            if !f_sym.name.as_slice().starts_with(prefix) { continue }
                            if emitted.insert(owned(imp.bound_name.as_slice())) {
                                let kind = match f_sym.kind {
                                    SymbolKind.Field => 5usize,
                                    SymbolKind.Function => 3usize,
                                    _ => 9usize
                                }
                                offer(mut body, imp.bound_name.as_slice(), kind)
                                body.extend_from_slice(",\"detail\":".as_bytes())
                                json_string(mut body, f_sym.detail.as_slice())
                                body.push(b'}')
                            }
                        }
                    }
                },
                Receiver.TypeName(t_name, qual, _) => {
                    resolved = true
                    let q_slice = if let present(q) = qual.as_view() { q.as_slice() } else { "".as_bytes() }
                    let members = find_members_of_type(session, space, space.current, t_name.as_slice(), q_slice, "".as_bytes(), 0usize)
                    for m in members.as_slice() {
                        let m_sym = read session.file_index(space.files[m.file]).symbols[m.symbol]
                        emit_completion_symbol(mut body, mut emitted, m_sym, prefix)
                    }
                },
                _ => ()
            }
        }
        if !resolved {
            for item in index.symbols.as_slice() {
                if item.kind.scoped() { continue }
                emit_completion_symbol(mut body, mut emitted, item, prefix)
            }
            for f in 0usize..space.files.len() {
                if f == space.current { continue }
                let f_idx = session.file_index(space.files[f])
                for i in 0usize..f_idx.symbols.len() {
                    let item = read f_idx.symbols[i]
                    if item.kind.scoped() || !f_idx.meta[i].is_pub { continue }
                    emit_completion_symbol(mut body, mut emitted, item, prefix)
                }
            }
        }
    } else {
        for item in index.symbols.as_slice() {
            if item.kind.scoped() && (item.scope_begin > offset || offset >= item.scope_end) { continue }
            emit_completion_symbol(mut body, mut emitted, item, prefix)
        }
        let scope_mod = index.enclosing_module(offset)
        for imp in index.imports.as_slice() {
            if imp.parent != scope_mod || imp.is_glob { continue }
            if !imp.bound_name.as_slice().starts_with(prefix) { continue }
            for found in resolve_import_entry(session, space, space.current, imp, 0usize).as_slice() {
                let f_sym = read session.file_index(space.files[found.file]).symbols[found.symbol]
                if emitted.insert(owned(imp.bound_name.as_slice())) {
                    let kind = match f_sym.kind {
                        SymbolKind.Field => 5usize,
                        SymbolKind.Function => 3usize,
                        _ => 9usize
                    }
                    offer(mut body, imp.bound_name.as_slice(), kind)
                    body.extend_from_slice(",\"detail\":".as_bytes())
                    json_string(mut body, f_sym.detail.as_slice())
                    body.push(b'}')
                }
            }
        }
        for f in 0usize..space.files.len() {
            if f == space.current { continue }
            let f_idx = session.file_index(space.files[f])
            for i in 0usize..f_idx.symbols.len() {
                let item = read f_idx.symbols[i]
                if item.kind.scoped() || !f_idx.top_level(i) || !f_idx.meta[i].is_pub { continue }
                emit_completion_symbol(mut body, mut emitted, item, prefix)
            }
        }
        for keyword in ["as", "break", "const", "continue", "else", "enum", "extend", "false", "fn", "for", "if",
            "in", "let", "loop", "match", "module", "return", "static", "true", "type", "var", "while"] {
            let name = keyword.as_bytes()
            if name.starts_with(prefix) && emitted.insert(owned(name)) {
                offer(mut body, name, 14usize)
                body.push(b'}')
            }
        }
    }
    body.push(b']')
    result(id, body.as_slice())
}

fn single_doc_session(read uri: [u8], read document: LineIndex): LspSession {
    var session = lsp_session()
    let _ = session.documents.insert(owned(uri), line_index(owned(document.contents())))
    let _ = session.open_indices.insert(owned(uri), lexical_index(document.contents()))
    session
}

fn completion_reply(read id: [u8], read document: LineIndex, position: Position): List<u8> {
    let uri = "file:///document.ny".as_bytes()
    let session = single_doc_session(uri, document)
    let space = session.build_workspace(uri)
    workspace_completion_reply(session, space, id, position)
}

fn signature_parameter(mut body: List<u8>, read text: [u8], mut added: bool): Unit {
    if added { body.push(b',') }
    added = true
    body.extend_from_slice("{\"label\":".as_bytes())
    json_string(mut body, text)
    body.push(b'}')
}

fn signature_parameters(mut body: List<u8>, read signature: [u8]): Unit {
    var open = 0usize
    while open < signature.len() && signature[open] != b'(' { open += 1 }
    if open == signature.len() { return }
    var begin = open + 1
    var depth = 0usize
    var added = false
    for i in begin..signature.len() {
        let byte = signature[i]
        if "([<".as_bytes().contains(byte) { depth += 1 }
        else if byte == b')' || byte == b']' || byte == b'>' && signature[i - 1] != b'-' {
            if depth == 0 {
                if i > begin { signature_parameter(mut body, read signature[begin..i], mut added) }
                return
            }
            depth -= 1
        } else if byte == b',' && depth == 0 {
            signature_parameter(mut body, read signature[begin..i], mut added)
            begin = i + 1
        }
    }
    if begin < signature.len() { signature_parameter(mut body, read signature[begin..signature.len()], mut added) }
}

fn workspace_signature_reply(read session: LspSession, read space: Workspace, read id: [u8], position: Position): List<u8> {
    let cur_ref = read space.files[space.current]
    let document = session.file_lines(cur_ref)
    let index = session.file_index(cur_ref)
    let bytes = document.contents()
    let offset = document.offset(position)
    let present((callee_tok, active)) = index.call_at_offset(bytes, offset) else {
        return result(id, "null".as_bytes())
    }
    let callee_begin = index.tokens[callee_tok].span.begin as usize
    let spelling = index.token_spelling(bytes, callee_tok)
    var details = List<List<u8>>()
    var seen_details = Set<List<u8>>()
    for t in resolve_targets_at(session, space, space.current, callee_begin).as_slice() {
        let sym = read session.file_index(space.files[t.file]).symbols[t.symbol]
        if (sym.kind as u32) == (SymbolKind.Function as u32) && seen_details.insert(owned(sym.detail.as_slice())) {
            details.push(owned(sym.detail.as_slice()))
        }
    }
    if details.is_empty() {
        for f in 0usize..space.files.len() {
            let f_idx = session.file_index(space.files[f])
            if let present(bucket) = f_idx.symbols_named(spelling) {
                for sym_id in bucket.as_slice() {
                    let sym = read f_idx.symbols[sym_id]
                    if (sym.kind as u32) == (SymbolKind.Function as u32) && seen_details.insert(owned(sym.detail.as_slice())) {
                        details.push(owned(sym.detail.as_slice()))
                    }
                }
            }
        }
    }
    if details.is_empty() { return result(id, "null".as_bytes()) }
    var body = owned("{\"signatures\":[".as_bytes())
    for i in 0usize..details.len() {
        if i != 0 { body.push(b',') }
        let detail = details[i].as_slice()
        body.extend_from_slice("{\"label\":".as_bytes())
        json_string(mut body, detail)
        body.extend_from_slice(",\"parameters\":[".as_bytes())
        signature_parameters(mut body, detail)
        body.extend_from_slice("]}".as_bytes())
    }
    body.extend_from_slice("],\"activeSignature\":0,\"activeParameter\":".as_bytes())
    decimal(mut body, active)
    body.push(b'}')
    result(id, body.as_slice())
}

fn signature_reply(read id: [u8], read document: LineIndex, position: Position): List<u8> {
    let uri = "file:///document.ny".as_bytes()
    let session = single_doc_session(uri, document)
    let space = session.build_workspace(uri)
    workspace_signature_reply(session, space, id, position)
}

fn workspace_item_count(read session: LspSession, read space: Workspace, read name: [u8]): usize {
    var count = 0usize
    for f in 0usize..space.files.len() {
        let f_idx = session.file_index(space.files[f])
        if let present(bucket) = f_idx.symbols_named(name) {
            for id in bucket.as_slice() {
                let sym = read f_idx.symbols[id]
                if !sym.kind.scoped() && (sym.kind as u32) != (SymbolKind.Implementation as u32) {
                    count += 1
                }
            }
        }
    }
    count
}

copy enum CalleeMatch { Yes, No, Ambiguous }

fn target_list_contains(read targets: [Target], expected: Target): bool {
    for t in targets {
        if t.file == expected.file && t.symbol == expected.symbol { return true }
    }
    false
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

fn workspace_rename_reply(read session: LspSession, read space: Workspace, read id: [u8], at: Position,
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

fn dir_exists_on_disk(read raw_path: [u8]): bool {
    if raw_path.is_empty() { return false }
    let p = path.path_buf_from_bytes(raw_path)
    match take capture fs.metadata(p.as_path()) {
        success(info) => info.is_dir(),
        failure(_) => false
    }
}

fn try_read_disk_mt(read raw_path: [u8]): (List<u8>, List<u8>)? {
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

fn skip_workspace_dir(read name: [u8]): bool {
    let name_s = read name
    name_s.is_empty() || name_s[0usize] == b'.' ||
        name_s == "target".as_bytes() || name_s == "build".as_bytes() || name_s == "node_modules".as_bytes()
}

fn is_open_path(read session: LspSession, read norm_key: [u8]): bool {
    let norm_s = read norm_key
    var it = session.documents.keys()
    while let present(key) = it.next() {
        let p = normalize_path_key(fs_path_from_uri(key.as_slice()).as_slice())
        if p.as_slice() == norm_s { return true }
    }
    false
}

extend LspSession {
    pub fn finished(): bool { self.exited }
    pub fn exit_status(): i32 { if self.exited && self.shutdown { 0 } else { 1 } }

    pub fn document(read uri: [u8]): (read LineIndex from self)? {
        self.documents.get(owned(uri))
    }

    pub fn open_document_uris(): List<List<u8>> {
        var uris = List<List<u8>>()
        var it = self.documents.keys()
        while let present(uri) = it.next() {
            uris.push(owned(uri.as_slice()))
        }
        uris
    }

    fn file_lines(read entry: WorkspaceRef): read LineIndex from self {
        if entry.is_open { self.documents.get(entry.uri).or_panic() } else { self.disk_documents.get(entry.path).or_panic() }
    }

    fn file_index(read entry: WorkspaceRef): read SymbolIndex from self {
        if entry.is_open { self.open_indices.get(entry.uri).or_panic() } else { self.disk_indices.get(entry.path).or_panic() }
    }

    fn build_workspace(read target_uri: [u8]): Workspace {
        var files = List<WorkspaceRef>()
        var seen_paths = Set<List<u8>>()
        var current = 0usize
        var doc_it = self.documents.keys()
        while let present(key) = doc_it.next() {
            let p = normalize_path_key(fs_path_from_uri(key.as_slice()).as_slice())
            if key.as_slice() == target_uri { current = files.len() }
            let _ = seen_paths.insert(owned(p.as_slice()))
            files.push(WorkspaceRef(owned(key.as_slice()), take p, true))
        }
        var disk_it = self.disk_documents.keys()
        while let present(key) = disk_it.next() {
            if seen_paths.contains(*key) { continue }
            let present(d_uri) = self.disk_uris.get(*key) else { continue }
            let _ = seen_paths.insert(owned(key.as_slice()))
            files.push(WorkspaceRef(owned(d_uri.as_slice()), owned(key.as_slice()), false))
        }
        Workspace(take files, current)
    }

    mut fn cache_disk_file(read raw_path: [u8]): List<u8>? {
        if self.disk_bytes >= (32usize << 20) || self.disk_documents.len() >= 512usize { return none }
        let quick_key = normalize_path_key(raw_path)
        if self.disk_documents.contains_key(quick_key) || is_open_path(self, quick_key.as_slice()) {
            return present(take quick_key)
        }
        let present((canonical, bytes)) = try_read_disk_mt(raw_path) else { return none }
        let key = normalize_path_key(canonical.as_slice())
        if self.disk_documents.contains_key(key) || is_open_path(self, key.as_slice()) {
            return present(take key)
        }
        if bytes.len() > (32usize << 20) - self.disk_bytes { return none }
        self.disk_bytes += bytes.len()
        let uri = uri_from_fs_path(canonical.as_slice())
        let idx = lexical_index(bytes.as_slice())
        let doc = line_index(take bytes)
        let _ = self.disk_uris.insert(owned(key.as_slice()), take uri)
        let _ = self.disk_indices.insert(owned(key.as_slice()), take idx)
        let _ = self.disk_documents.insert(owned(key.as_slice()), take doc)
        present(take key)
    }

    mut fn scan_workspace_roots(): Unit {
        var dirs = List<(List<u8>, usize)>()
        for root in self.workspace_roots.as_slice() {
            if dir_exists_on_disk(root.as_slice()) { dirs.push((owned(root.as_slice()), 0usize)) }
        }
        var cursor = 0usize
        while cursor < dirs.len() && self.disk_documents.len() < 512usize && self.disk_bytes < (32usize << 20) {
            let dir_path = owned(dirs[cursor].0.as_slice())
            let depth = dirs[cursor].1
            cursor += 1
            let p = path.path_buf_from_bytes(dir_path.as_slice())
            match take capture fs.read_dir(p.as_path()) {
                success(raw_entries) => {
                    var entries = take raw_entries
                    loop {
                        match take capture entries.next_entry() {
                            success(present(entry)) => {
                                let name = entry.file_name()
                                let name_bytes = name.as_os_str().as_bytes()
                                let child_path = entry.path()
                                let child_bytes = child_path.as_path().as_os_str().as_bytes()
                                let is_dir = match capture entry.file_type() {
                                    success(ft) => ft.is_dir(),
                                    failure(_) => false
                                }
                                if is_dir {
                                    if depth < 8usize && !skip_workspace_dir(name_bytes) {
                                        dirs.push((owned(child_bytes), depth + 1))
                                    }
                                } else if path_ends_with_mt(name_bytes) {
                                    let _ = self.cache_disk_file(child_bytes)
                                }
                            },
                            _ => { break }
                        }
                    }
                },
                failure(_) => ()
            }
        }
    }

    fn collect_candidate_paths(read source_path: [u8], read idx: SymbolIndex, mut out: List<List<u8>>): Unit {
        let dir = path_parent_dir(source_path)
        let stem = path_stem(source_path)
        let is_root = stem.as_slice() == "main".as_bytes() || stem.as_slice() == "module".as_bytes() ||
            stem.as_slice() == "lib".as_bytes()
        for m in idx.modules.as_slice() {
            if !m.is_external { continue }
            var mt_name = owned(m.name.as_slice())
            mt_name.extend_from_slice(".ny".as_bytes())
            if !is_root && !stem.is_empty() {
                let sub = join_fs_path(dir.as_slice(), stem.as_slice())
                out.push(join_fs_path(sub.as_slice(), mt_name.as_slice()))
                let sub_dir = join_fs_path(sub.as_slice(), m.name.as_slice())
                out.push(join_fs_path(sub_dir.as_slice(), "module.ny".as_bytes()))
            }
            out.push(join_fs_path(dir.as_slice(), mt_name.as_slice()))
            let mod_dir = join_fs_path(dir.as_slice(), m.name.as_slice())
            out.push(join_fs_path(mod_dir.as_slice(), "module.ny".as_bytes()))
        }
        for imp in idx.imports.as_slice() {
            if imp.path.is_empty() { continue }
            var base_dir = owned(dir.as_slice())
            var start = 0usize
            while start < imp.path.len() {
                let seg = imp.path[start].as_slice()
                if seg == "self".as_bytes() { start += 1 }
                else if seg == "super".as_bytes() {
                    if start == 0 && !is_root {
                        ()
                    } else {
                        base_dir = path_parent_dir(base_dir.as_slice())
                    }
                    start += 1
                } else { break }
            }
            if start >= imp.path.len() {
                for root_name in ["module.ny", "main.ny", "lib.ny"] {
                    out.push(join_fs_path(base_dir.as_slice(), root_name.as_bytes()))
                }
                continue
            }
            let first = imp.path[start].as_slice()
            var roots = List<List<u8>>()
            roots.push(owned(base_dir.as_slice()))
            if start == 0 && !is_root && !stem.is_empty() {
                roots.push(join_fs_path(dir.as_slice(), stem.as_slice()))
            }
            for r in self.workspace_roots.as_slice() {
                roots.push(owned(r.as_slice()))
                roots.push(join_fs_path(r.as_slice(), "src".as_bytes()))
            }
            var anc = path_parent_dir(dir.as_slice())
            for _ in 0usize..3usize {
                if anc.is_empty() { break }
                roots.push(owned(anc.as_slice()))
                let anc_src = join_fs_path(anc.as_slice(), first)
                roots.push(join_fs_path(anc_src.as_slice(), "src".as_bytes()))
                if first.starts_with("nylon_".as_bytes()) {
                    let short_pkg = join_fs_path(anc.as_slice(), read first["nylon_".as_bytes().len()..first.len()])
                    roots.push(join_fs_path(short_pkg.as_slice(), "src".as_bytes()))
                }
                anc = path_parent_dir(anc.as_slice())
            }
            for root_base in roots.as_slice() {
                var rel = owned(root_base.as_slice())
                for k in start..imp.path.len() {
                    if k > start {
                        var as_mt = owned(rel.as_slice())
                        as_mt.extend_from_slice(".ny".as_bytes())
                        out.push(take as_mt)
                        out.push(join_fs_path(rel.as_slice(), "module.ny".as_bytes()))
                    }
                    rel = join_fs_path(rel.as_slice(), imp.path[k].as_slice())
                }
                var full_mt = owned(rel.as_slice())
                full_mt.extend_from_slice(".ny".as_bytes())
                out.push(take full_mt)
                out.push(join_fs_path(rel.as_slice(), "module.ny".as_bytes()))
                out.push(join_fs_path(root_base.as_slice(), "main.ny".as_bytes()))
                out.push(join_fs_path(root_base.as_slice(), "lib.ny".as_bytes()))
                out.push(join_fs_path(root_base.as_slice(), "module.ny".as_bytes()))
            }
        }
    }

    mut fn discover_for_uri(read uri: [u8]): Unit {
        if !uri.starts_with("file://".as_bytes()) { return }
        let start_path = fs_path_from_uri(uri)
        let dir = path_parent_dir(start_path.as_slice())
        if !dir_exists_on_disk(dir.as_slice()) { return }
        var queue = List<List<u8>>()
        var visited = Set<List<u8>>()
        let start_key = normalize_path_key(start_path.as_slice())
        let _ = visited.insert(owned(start_key.as_slice()))
        var initial_candidates = List<List<u8>>()
        if let present(idx) = self.open_indices.get(owned(uri)) {
            self.collect_candidate_paths(start_path.as_slice(), idx, mut initial_candidates)
        }
        for c in initial_candidates.as_slice() {
            match take self.cache_disk_file(c.as_slice()) {
                present(key) => {
                    if visited.insert(owned(key.as_slice())) { queue.push(take key) }
                },
                none => {}
            }
        }
        var cursor = 0usize
        var added = 0usize
        while cursor < queue.len() && added < 64usize {
            let key = owned(queue[cursor].as_slice())
            cursor += 1
            var more = List<List<u8>>()
            if let present(idx) = self.disk_indices.get(key) {
                self.collect_candidate_paths(key.as_slice(), idx, mut more)
            }
            for c in more.as_slice() {
                if added >= 64usize { break }
                match take self.cache_disk_file(c.as_slice()) {
                    present(next_key) => {
                        if visited.insert(owned(next_key.as_slice())) {
                            queue.push(take next_key)
                            added += 1
                        }
                    },
                    none => {}
                }
            }
        }
    }

    mut fn add_workspace_root(read raw_path: [u8]): Unit {
        if raw_path.is_empty() { return }
        let norm = normalize_path_key(raw_path)
        for existing in self.workspace_roots.as_slice() {
            if existing.as_slice() == norm.as_slice() { return }
        }
        self.workspace_roots.push(take norm)
    }

    mut fn initialize_workspace(read json: Json, params: usize?): Unit {
        if let present(folders_id) = json.member(params, "workspaceFolders".as_bytes()) {
            let f_node = json.nodes[folders_id]
            if (f_node.kind as u32) == (JsonKind.Array as u32) {
                var next = f_node.first_child
                loop {
                    let cur = next
                    let present(child_id) = cur else { break }
                    next = json.nodes[child_id].next
                    if let present(f_uri) = json.string(json.member(present(child_id), "uri".as_bytes())) {
                        let p = fs_path_from_uri(f_uri)
                        self.add_workspace_root(p.as_slice())
                    }
                }
            }
        }
        if let present(root_uri) = json.string(json.member(params, "rootUri".as_bytes())) {
            let p = fs_path_from_uri(root_uri)
            self.add_workspace_root(p.as_slice())
        }
        if self.workspace_roots.is_empty() {
            if let present(root_path) = json.string(json.member(params, "rootPath".as_bytes())) {
                self.add_workspace_root(root_path)
            }
        }
        self.scan_workspace_roots()
    }

    mut fn open(read json: Json, item: usize?, read uri: [u8]): LspUpdate {
        let present(bytes) = json.string(json.member(item, "text".as_bytes())) else { return LspUpdate(none, none) }
        let key = owned(uri)
        let previous = if let present(doc) = self.documents.get(key) { doc.contents().len() } else { 0usize }
        let remaining = self.open_bytes - previous
        if bytes.len() > LSP_MESSAGE_BYTES - remaining { return LspUpdate(none, none) }
        let idx = lexical_index(bytes)
        let _ = self.open_indices.insert(owned(uri), take idx)
        let _ = self.documents.insert(take key, line_index(owned(bytes)))
        self.open_bytes = remaining + bytes.len()
        self.discover_for_uri(uri)
        LspUpdate(none, present(owned(uri)))
    }

    mut fn change(read input: [u8], read json: Json, params: usize?, read uri: [u8]): LspUpdate {
        let present(id) = json.member(params, "contentChanges".as_bytes()) else { return LspUpdate(none, none) }
        let node = json.nodes[id]
        if (node.kind as u32) != (JsonKind.Array as u32) { return LspUpdate(none, none) }
        let key = owned(uri)
        let present(old) = self.documents.get(key) else { return LspUpdate(none, none) }
        let remaining = self.open_bytes - old.contents().len()
        var current = line_index(owned(old.contents()))
        var next = node.first_child
        loop {
            let present(change) = take next else { break }
            next = json.nodes[change].next
            let present(replacement) = json.string(json.member(present(change), "text".as_bytes())) else { continue }
            let edit = edit_range(input, json, json.member(present(change), "range".as_bytes()))
            let retained = if let present(extent) = edit {
                let begin = current.offset(extent.start)
                let end = current.offset(extent.end)
                current.contents().len() - if end < begin { begin - end } else { end - begin }
            } else { 0usize }
            if replacement.len() > LSP_MESSAGE_BYTES - remaining - retained { return LspUpdate(none, none) }
            current.replace(edit, replacement)
        }
        if old.contents() == current.contents() { return LspUpdate(none, none) }
        self.open_bytes = remaining + current.contents().len()
        let idx = lexical_index(current.contents())
        let _ = self.open_indices.insert(owned(uri), take idx)
        let _ = self.documents.insert(take key, take current)
        self.discover_for_uri(uri)
        LspUpdate(none, present(owned(uri)))
    }

    mut fn close(read uri: [u8]): LspUpdate {
        let key = owned(uri)
        let present(doc) = self.documents.get(key) else { return LspUpdate(none, none) }
        self.open_bytes -= doc.contents().len()
        let empty = List<LspDiagnostic>()
        let reply = lsp_diagnostics(uri, doc, empty.as_slice())
        let _ = self.documents.remove(key)
        let _ = self.open_indices.remove(owned(uri))
        if uri.starts_with("file://".as_bytes()) {
            let p = fs_path_from_uri(uri)
            let _ = self.cache_disk_file(p.as_slice())
        }
        LspUpdate(present(take reply), present(owned(uri)))
    }

    pub mut fn receive(read input: [u8], read version: [u8]): LspUpdate {
        let success(json) = capture parse_json(input) else {
            return LspUpdate(present(failure_reply("null".as_bytes(), 32700usize, "invalid JSON".as_bytes())), none)
        }
        let root = json.nodes[json.root]
        if (root.kind as u32) != (JsonKind.Object as u32) {
            return LspUpdate(present(failure_reply("null".as_bytes(), 32600usize, "a message must be an object".as_bytes())), none)
        }
        let object = present(json.root)
        let present(method) = json.string(json.member(object, "method".as_bytes())) else { return LspUpdate(none, none) }
        if method == "exit".as_bytes() {
            self.exited = true
            return LspUpdate(none, none)
        }
        var request_id: JsonNode? = none
        if let present(i) = json.member(object, "id".as_bytes()) {
            let node = json.nodes[i]
            if (node.kind as u32) != (JsonKind.String as u32) && (node.kind as u32) != (JsonKind.Number as u32) {
                return LspUpdate(present(failure_reply("null".as_bytes(), 32600usize, "invalid request id".as_bytes())), none)
            }
            request_id = present(node)
        }
        if self.shutdown {
            let present(id) = request_id else { return LspUpdate(none, none) }
            let request = read input[id.start..id.end]
            return LspUpdate(present(failure_reply(request, 32600usize, "the server is shut down".as_bytes())), none)
        }
        let params = json.member(object, "params".as_bytes())
        if method == "initialize".as_bytes() {
            let present(id) = request_id else {
                return LspUpdate(present(failure_reply("null".as_bytes(), 32600usize, "initialize requires a request id".as_bytes())), none)
            }
            let request = read input[id.start..id.end]
            if self.initialized {
                return LspUpdate(present(failure_reply(request, 32600usize, "the server is already initialized".as_bytes())), none)
            }
            self.initialized = true
            self.initialize_workspace(json, params)
            var capabilities = owned(INITIALIZE.as_bytes())
            json_string(mut capabilities, version)
            capabilities.extend_from_slice("}}".as_bytes())
            return LspUpdate(present(result(request, capabilities.as_slice())), none)
        }
        if !self.initialized {
            let present(id) = request_id else { return LspUpdate(none, none) }
            let request = read input[id.start..id.end]
            return LspUpdate(present(failure_reply(request, 32002usize, "the server is not initialized".as_bytes())), none)
        }
        if method == "shutdown".as_bytes() {
            let present(id) = request_id else {
                return LspUpdate(present(failure_reply("null".as_bytes(), 32600usize, "shutdown requires a request id".as_bytes())), none)
            }
            self.shutdown = true
            return LspUpdate(present(result(read input[id.start..id.end], "null".as_bytes())), none)
        }
        let item = json.member(params, "textDocument".as_bytes())
        let uri = json.string(json.member(item, "uri".as_bytes()))
        if method == "textDocument/didOpen".as_bytes() {
            let present(name) = uri else { return LspUpdate(none, none) }
            return self.open(json, item, name)
        }
        if method == "textDocument/didChange".as_bytes() {
            let present(name) = uri else { return LspUpdate(none, none) }
            return self.change(input, json, params, name)
        }
        if method == "textDocument/didClose".as_bytes() {
            let present(name) = uri else { return LspUpdate(none, none) }
            return self.close(name)
        }
        let present(id) = request_id else { return LspUpdate(none, none) }
        let request = read input[id.start..id.end]
        if method == "textDocument/formatting".as_bytes() {
            if let present(name) = uri, let present(doc) = self.document(name) {
                return LspUpdate(present(formatting_reply(request, doc)), none)
            }
            return LspUpdate(present(failure_reply(request, 32600usize, "the document is not open".as_bytes())), none)
        }
        if method == "textDocument/documentSymbol".as_bytes() {
            if let present(name) = uri, let present(doc) = self.document(name) {
                return LspUpdate(present(symbols_reply(request, doc)), none)
            }
            return LspUpdate(present(failure_reply(request, 32600usize, "the document is not open".as_bytes())), none)
        }
        let navigation = if method == "textDocument/hover".as_bytes() { present(Navigation.Hover) }
            else if method == "textDocument/definition".as_bytes() { present(Navigation.Definition) }
            else if method == "textDocument/references".as_bytes() { present(Navigation.References) }
            else { none }
        if let present(operation) = navigation {
            if let present(name) = uri, self.document(name).is_present() {
                let at = position_of(input, json, json.member(params, "position".as_bytes()))
                let context = json.member(params, "context".as_bytes())
                let include_declaration = if let present(i) = json.member(context, "includeDeclaration".as_bytes()) {
                    let value = json.nodes[i]
                    (value.kind as u32) == (JsonKind.Boolean as u32) && input[value.start] == b't'
                } else { false }
                let space = self.build_workspace(name)
                return LspUpdate(present(workspace_navigation_reply(self, space, request, at, operation, include_declaration)), none)
            }
            return LspUpdate(present(failure_reply(request, 32600usize, "the document is not open".as_bytes())), none)
        }
        let completion = method == "textDocument/completion".as_bytes()
        if completion || method == "textDocument/signatureHelp".as_bytes() {
            if let present(name) = uri, self.document(name).is_present() {
                let at = position_of(input, json, json.member(params, "position".as_bytes()))
                let space = self.build_workspace(name)
                let reply = if completion { workspace_completion_reply(self, space, request, at) }
                    else { workspace_signature_reply(self, space, request, at) }
                return LspUpdate(present(take reply), none)
            }
            return LspUpdate(present(failure_reply(request, 32600usize, "the document is not open".as_bytes())), none)
        }
        let prepare = method == "textDocument/prepareRename".as_bytes()
        if prepare || method == "textDocument/rename".as_bytes() {
            if let present(name) = uri, self.document(name).is_present() {
                let at = position_of(input, json, json.member(params, "position".as_bytes()))
                let replacement = if prepare { "".as_bytes() } else {
                    if let present(value) = json.string(json.member(params, "newName".as_bytes())) { value }
                    else { "".as_bytes() }
                }
                let space = self.build_workspace(name)
                return LspUpdate(present(workspace_rename_reply(self, space, request, at, prepare, replacement)), none)
            }
            return LspUpdate(present(failure_reply(request, 32600usize, "the document is not open".as_bytes())), none)
        }
        var message = owned("unsupported method ".as_bytes())
        message.extend_from_slice(method)
        LspUpdate(present(failure_reply(request, 32601usize, message.as_slice())), none)
    }
}

const INITIALIZE: read Text from static = "{\"capabilities\":{\"textDocumentSync\":{\"openClose\":true,\"change\":2},\"hoverProvider\":true,\"definitionProvider\":true,\"referencesProvider\":true,\"documentSymbolProvider\":true,\"completionProvider\":{\"resolveProvider\":false,\"triggerCharacters\":[\".\"]},\"signatureHelpProvider\":{\"triggerCharacters\":[\"(\",\",\"]},\"renameProvider\":{\"prepareProvider\":true},\"documentFormattingProvider\":true,\"positionEncoding\":\"utf-16\"},\"serverInfo\":{\"name\":\"nylon\",\"version\":"
