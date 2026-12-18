import alloc.hash_map.{ Set }
import alloc.vec.{ List }
import super.super.doctest.decimal
import super.super.html.json_string
import super.super.symbols.{ SymbolKind, lexical_index }
import super.super.text.{ LineIndex, Position, line_index }
import super.{ LspSession, Receiver, Target, Workspace }
import super.module_resolution.{ find_members_of_type, resolve_import_entry }
import super.navigation.{ emit_completion_symbol, find_dot_token_before, offer, resolve_targets_at }
import super.paths.{ is_word_byte }
import super.protocol_replies.{ lsp_session, owned, position, result }
import super.receiver_resolution.{ resolve_receiver_at }

pub parent fn workspace_completion_reply(read session: LspSession, read space: Workspace, read id: [u8], position: Position): List<u8> {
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

pub parent fn single_doc_session(read uri: [u8], read document: LineIndex): LspSession {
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

pub parent fn workspace_signature_reply(read session: LspSession, read space: Workspace, read id: [u8], position: Position): List<u8> {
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

pub parent fn workspace_item_count(read session: LspSession, read space: Workspace, read name: [u8]): usize {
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

pub parent fn target_list_contains(read targets: [Target], expected: Target): bool {
    for t in targets {
        if t.file == expected.file && t.symbol == expected.symbol { return true }
    }
    false
}
