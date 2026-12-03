import alloc.hash_map.{ Map, Set }
import alloc.vec.{ List, with_capacity }
import core.text.Text
import super.doctest.decimal
import super.html.json_string
import super.json.{ Json, JsonKind, parse_json }
import super.protocol.{ LSP_MESSAGE_BYTES, lsp_formatting }
import super.symbols.{ LocalRenameError, Occurrence, SymbolKind, SymbolRole, call_signatures, document_symbols, lexical_index }
import super.text.{ LineIndex, Position, TextRange, line_index }

pub type LspSession {
    documents: Map<List<u8>, LineIndex>
    open_bytes: usize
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
    LspSession(Map<List<u8>, LineIndex>(), 0usize, false, false, false)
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
        out.extend_from_slice(",\"source\":\"mettle\",\"message\":".as_bytes())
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

fn location(mut out: List<u8>, read uri: [u8], read document: LineIndex, begin: usize, end: usize): Unit {
    out.extend_from_slice("{\"uri\":".as_bytes())
    json_string(mut out, uri)
    out.extend_from_slice(",\"range\":".as_bytes())
    range(mut out, TextRange(document.position(begin), document.position(end)))
    out.push(b'}')
}

fn navigation_reply(read id: [u8], read uri: [u8], read document: LineIndex, at: Position,
    operation: Navigation, include_declaration: bool): List<u8> {
    let bytes = document.contents()
    let index = lexical_index(bytes)
    let is_hover = (operation as u32) == (Navigation.Hover as u32)
    let present(use) = index.occurrence(document.offset(at)) else {
        if is_hover { return result(id, "null".as_bytes()) }
        return result(id, "[]".as_bytes())
    }
    let targets = index.targets(bytes, use)
    if is_hover {
        if targets.is_empty() { return result(id, "null".as_bytes()) }
        var markdown = List<u8>()
        for i in 0usize..targets.len() {
            if i != 0 { markdown.extend_from_slice("\n\n".as_bytes()) }
            markdown.extend_from_slice("```mettle\n".as_bytes())
            markdown.extend_from_slice(index.symbols[targets[i]].detail.as_slice())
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
        for i in 0usize..targets.len() {
            if i != 0 { body.push(b',') }
            let symbol = read index.symbols[targets[i]]
            location(mut body, uri, document, symbol.name_begin, symbol.name_end)
        }
    } else if targets.len() == 1 {
        let target = targets[0usize]
        let item = read index.symbols[target]
        let lexical = index.targets(bytes, Occurrence(item.name_begin, item.name_end, SymbolRole.Lexical, none))
        let members = index.targets(bytes, Occurrence(item.name_begin, item.name_end, SymbolRole.Member, none))
        for occurrence in index.uses.as_slice() {
            if let SymbolRole.Declaration = occurrence.role, !include_declaration { continue }
            var matches = occurrence.target == present(target)
            if !matches && !occurrence.target.is_present() && !item.kind.scoped() {
                let name = read bytes[occurrence.begin..occurrence.end]
                if item.name.as_slice() == name {
                    if let SymbolRole.Lexical = occurrence.role {
                        matches = lexical.len() == 1 && lexical[0usize] == target
                    } else if let SymbolRole.Member = occurrence.role {
                        matches = members.len() == 1 && members[0usize] == target
                    }
                }
            }
            if matches {
                if body.len() != 1 { body.push(b',') }
                location(mut body, uri, document, occurrence.begin, occurrence.end)
            }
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

fn completion_reply(read id: [u8], read document: LineIndex, position: Position): List<u8> {
    let bytes = document.contents()
    let offset = document.offset(position)
    var begin = offset
    while begin != 0 {
        let byte = bytes[begin - 1]
        if !(byte >= b'a' && byte <= b'z' || byte >= b'A' && byte <= b'Z' ||
            byte >= b'0' && byte <= b'9' || byte == b'_' || byte >= 128u8) { break }
        begin -= 1
    }
    let prefix = read bytes[begin..offset]
    var before = begin
    while before != 0 && " \t\r\n\u{b}\u{c}".as_bytes().contains(bytes[before - 1]) { before -= 1 }
    let member = before != 0 && bytes[before - 1] == b'.'
    let symbols = document_symbols(bytes)
    var emitted = Set<List<u8>>()
    var body = owned("[".as_bytes())
    for item in symbols.as_slice() {
        if (item.kind as u32) == (SymbolKind.Implementation as u32) || !item.name.as_slice().starts_with(prefix) { continue }
        if item.kind.scoped() && (member || item.scope_begin > offset || offset >= item.scope_end) { continue }
        if !emitted.insert(owned(item.name.as_slice())) { continue }
        let kind = match item.kind {
            SymbolKind.Field => 5usize,
            SymbolKind.Function => 3usize,
            SymbolKind.Local | SymbolKind.Parameter => 6usize,
            _ => 9usize
        }
        offer(mut body, item.name.as_slice(), kind)
        body.extend_from_slice(",\"detail\":".as_bytes())
        json_string(mut body, item.detail.as_slice())
        body.push(b'}')
    }
    if !member {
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

fn signature_reply(read id: [u8], read document: LineIndex, position: Position): List<u8> {
    let present(call) = take call_signatures(document.contents(), document.offset(position)) else {
        return result(id, "null".as_bytes())
    }
    var body = owned("{\"signatures\":[".as_bytes())
    for i in 0usize..call.details.len() {
        if i != 0 { body.push(b',') }
        let detail = call.details[i].as_slice()
        body.extend_from_slice("{\"label\":".as_bytes())
        json_string(mut body, detail)
        body.extend_from_slice(",\"parameters\":[".as_bytes())
        signature_parameters(mut body, detail)
        body.extend_from_slice("]}".as_bytes())
    }
    body.extend_from_slice("],\"activeSignature\":0,\"activeParameter\":".as_bytes())
    decimal(mut body, call.active)
    body.push(b'}')
    result(id, body.as_slice())
}

fn rename_reply(read id: [u8], read uri: [u8], read document: LineIndex, at: Position,
    prepare: bool, read replacement: [u8]): List<u8> {
    let bytes = document.contents()
    let index = lexical_index(bytes)
    if !prepare && replacement.is_empty() {
        return failure_reply(id, 32803usize, "the new name must not be empty".as_bytes())
    }
    let missing = "no renameable symbol at this position".as_bytes()
    let present(use) = index.occurrence(document.offset(at)) else { return failure_reply(id, 32803usize, missing) }
    let targets = index.targets(bytes, use)
    if targets.is_empty() { return failure_reply(id, 32803usize, missing) }
    if targets.len() > 1 {
        var message = owned("'".as_bytes())
        message.extend_from_slice(read bytes[use.begin..use.end])
        message.extend_from_slice("' could refer to ".as_bytes())
        decimal(mut message, targets.len())
        message.extend_from_slice(" declarations".as_bytes())
        return failure_reply(id, 32803usize, message.as_slice())
    }
    let edits = match take capture index.local_rename(bytes, targets[0usize], replacement) {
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
    if prepare {
        var body = owned("{\"range\":".as_bytes())
        range(mut body, TextRange(document.position(use.begin), document.position(use.end)))
        body.extend_from_slice(",\"placeholder\":".as_bytes())
        json_string(mut body, read bytes[use.begin..use.end])
        body.push(b'}')
        return result(id, body.as_slice())
    }
    var body = owned("{\"changes\":{".as_bytes())
    json_string(mut body, uri)
    body.extend_from_slice(":[".as_bytes())
    for i in 0usize..edits.len() {
        if i != 0 { body.push(b',') }
        let edit = edits[i]
        body.extend_from_slice("{\"range\":".as_bytes())
        range(mut body, TextRange(document.position(edit.begin), document.position(edit.end)))
        body.extend_from_slice(",\"newText\":".as_bytes())
        json_string(mut body, replacement)
        body.push(b'}')
    }
    body.extend_from_slice("]}}".as_bytes())
    result(id, body.as_slice())
}

extend LspSession {
    pub fn finished(): bool { self.exited }
    pub fn exit_status(): i32 { if self.exited && self.shutdown { 0 } else { 1 } }

    pub fn document(read uri: [u8]): (read LineIndex from self)? {
        self.documents.get(owned(uri))
    }

    mut fn open(read json: Json, item: usize?, read uri: [u8]): LspUpdate {
        let present(bytes) = json.string(json.member(item, "text".as_bytes())) else { return LspUpdate(none, none) }
        let key = owned(uri)
        let previous = if let present(doc) = self.documents.get(key) { doc.contents().len() } else { 0usize }
        let remaining = self.open_bytes - previous
        if bytes.len() > LSP_MESSAGE_BYTES - remaining { return LspUpdate(none, none) }
        let _ = self.documents.insert(take key, line_index(owned(bytes)))
        self.open_bytes = remaining + bytes.len()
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
        let _ = self.documents.insert(take key, take current)
        LspUpdate(none, present(owned(uri)))
    }

    mut fn close(read uri: [u8]): LspUpdate {
        let key = owned(uri)
        let present(doc) = self.documents.get(key) else { return LspUpdate(none, none) }
        self.open_bytes -= doc.contents().len()
        let empty = List<LspDiagnostic>()
        let reply = lsp_diagnostics(uri, doc, empty.as_slice())
        let _ = self.documents.remove(key)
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
        let request_id = if let present(i) = json.member(object, "id".as_bytes()) {
            let node = json.nodes[i]
            if (node.kind as u32) == (JsonKind.Null as u32) { none } else { present(node) }
        } else { none }
        if method == "exit".as_bytes() {
            self.exited = true
            return LspUpdate(none, none)
        }
        if method == "initialize".as_bytes() {
            self.initialized = true
            let present(id) = request_id else { return LspUpdate(none, none) }
            var capabilities = owned(INITIALIZE.as_bytes())
            json_string(mut capabilities, version)
            capabilities.extend_from_slice("}}".as_bytes())
            return LspUpdate(present(result(read input[id.start..id.end], capabilities.as_slice())), none)
        }
        if !self.initialized || self.shutdown {
            let present(id) = request_id else { return LspUpdate(none, none) }
            let request = read input[id.start..id.end]
            let reply = if self.shutdown {
                failure_reply(request, 32600usize, "the server is shut down".as_bytes())
            } else { failure_reply(request, 32002usize, "the server is not initialized".as_bytes()) }
            return LspUpdate(present(take reply), none)
        }
        if method == "shutdown".as_bytes() {
            self.shutdown = true
            let present(id) = request_id else { return LspUpdate(none, none) }
            return LspUpdate(present(result(read input[id.start..id.end], "null".as_bytes())), none)
        }
        let params = json.member(object, "params".as_bytes())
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
            if let present(name) = uri, let present(doc) = self.document(name) {
                let at = position_of(input, json, json.member(params, "position".as_bytes()))
                let context = json.member(params, "context".as_bytes())
                let include_declaration = if let present(i) = json.member(context, "includeDeclaration".as_bytes()) {
                    let value = json.nodes[i]
                    (value.kind as u32) == (JsonKind.Boolean as u32) && input[value.start] == b't'
                } else { false }
                return LspUpdate(present(navigation_reply(request, name, doc, at, operation, include_declaration)), none)
            }
            return LspUpdate(present(failure_reply(request, 32600usize, "the document is not open".as_bytes())), none)
        }
        let completion = method == "textDocument/completion".as_bytes()
        if completion || method == "textDocument/signatureHelp".as_bytes() {
            if let present(name) = uri, let present(doc) = self.document(name) {
                let at = position_of(input, json, json.member(params, "position".as_bytes()))
                let reply = if completion { completion_reply(request, doc, at) } else { signature_reply(request, doc, at) }
                return LspUpdate(present(take reply), none)
            }
            return LspUpdate(present(failure_reply(request, 32600usize, "the document is not open".as_bytes())), none)
        }
        let prepare = method == "textDocument/prepareRename".as_bytes()
        if prepare || method == "textDocument/rename".as_bytes() {
            if let present(name) = uri, let present(doc) = self.document(name) {
                let at = position_of(input, json, json.member(params, "position".as_bytes()))
                let replacement = if prepare { "".as_bytes() } else {
                    if let present(value) = json.string(json.member(params, "newName".as_bytes())) { value }
                    else { "".as_bytes() }
                }
                return LspUpdate(present(rename_reply(request, name, doc, at, prepare, replacement)), none)
            }
            return LspUpdate(present(failure_reply(request, 32600usize, "the document is not open".as_bytes())), none)
        }
        var message = owned("unsupported method ".as_bytes())
        message.extend_from_slice(method)
        LspUpdate(present(failure_reply(request, 32601usize, message.as_slice())), none)
    }
}

const INITIALIZE: read Text from static = "{\"capabilities\":{\"textDocumentSync\":{\"openClose\":true,\"change\":2},\"hoverProvider\":true,\"definitionProvider\":true,\"referencesProvider\":true,\"documentSymbolProvider\":true,\"completionProvider\":{\"resolveProvider\":false,\"triggerCharacters\":[\".\"]},\"signatureHelpProvider\":{\"triggerCharacters\":[\"(\",\",\"]},\"renameProvider\":{\"prepareProvider\":true},\"documentFormattingProvider\":true,\"positionEncoding\":\"utf-16\"},\"serverInfo\":{\"name\":\"mettle\",\"version\":"

@test
fn processes_json_edits_in_protocol_order(): Unit {
    let uri = "file:///test.mt".as_bytes()
    let version = "test".as_bytes()
    var server = lsp_session()
    let _ = server.receive("{\"method\":\"initialize\",\"id\":1}".as_bytes(), version)
    let _ = server.receive("{\"method\":\"textDocument/didOpen\",\"params\":{\"textDocument\":{\"uri\":\"file:///test.mt\",\"text\":\"a\\ud83d\\ude00\\r\\nb\"}}}".as_bytes(), version)
    let _ = server.receive("{\"method\":\"textDocument/didChange\",\"params\":{\"textDocument\":{\"uri\":\"file:///test.mt\"},\"contentChanges\":[{\"range\":{\"start\":{\"line\":0,\"character\":1},\"end\":{\"line\":0,\"character\":3}},\"text\":\"x\"}]}}".as_bytes(), version)
    assert(server.document(uri).or_panic().contents() == "ax\r\nb".as_bytes(), "JSON surrogate or ranged edit was mishandled")
    let _ = server.receive("{\"method\":\"shutdown\",\"id\":\"stop\"}".as_bytes(), version)
    let _ = server.receive("{\"method\":\"exit\"}".as_bytes(), version)
    assert(server.finished() && server.exit_status() == 0, "valid shutdown did not terminate successfully")
}

@test
fn navigates_to_the_visible_local_declaration(): Unit {
    let version = "test".as_bytes()
    var session = lsp_session()
    let _ = session.receive("{\"method\":\"initialize\",\"id\":1}".as_bytes(), version)
    let _ = session.receive("{\"method\":\"textDocument/didOpen\",\"params\":{\"textDocument\":{\"uri\":\"file:///a.mt\",\"text\":\"fn f(x: i32) {\\n let y = x\\n y\\n}\\n\"}}}".as_bytes(), version)
    let update = session.receive("{\"method\":\"textDocument/definition\",\"id\":2,\"params\":{\"textDocument\":{\"uri\":\"file:///a.mt\"},\"position\":{\"line\":2,\"character\":1}}}".as_bytes(), version)
    let present(reply) = update.reply.as_view() else { panic("definition did not respond") }
    let expected = "{\"jsonrpc\":\"2.0\",\"id\":2,\"result\":[{\"uri\":\"file:///a.mt\",\"range\":{\"start\":{\"line\":1,\"character\":5},\"end\":{\"line\":1,\"character\":6}}}]}"
    assert(reply.as_slice() == expected.as_bytes(), "definition did not use the lexical binding's name span")
}

@test
fn completes_prefixes_and_counts_only_call_arguments(): Unit {
    let document = line_index(owned("fn pair(x: (i32, i32), y: i32) {}\nfn f() { pair((1, 2), 3) }\n".as_bytes()))
    let completion = completion_reply("1".as_bytes(), document, Position(1usize, 12usize))
    let expected = "{\"jsonrpc\":\"2.0\",\"id\":1,\"result\":[{\"label\":\"pair\",\"kind\":3,\"detail\":\"fn pair(x: (i32, i32), y: i32)\"}]}"
    assert(completion.as_slice() == expected.as_bytes(), "completion did not filter the current prefix")
    let signature = signature_reply("2".as_bytes(), document, Position(1usize, 22usize))
    let active = "{\"jsonrpc\":\"2.0\",\"id\":2,\"result\":{\"signatures\":[{\"label\":\"fn pair(x: (i32, i32), y: i32)\",\"parameters\":[{\"label\":\"x: (i32, i32)\"},{\"label\":\" y: i32\"}]}],\"activeSignature\":0,\"activeParameter\":1}}"
    assert(signature.as_slice() == active.as_bytes(), "a nested comma split a parameter or argument")
}

@test
fn local_rename_preserves_shadowing_and_refuses_capture(): Unit {
    let document = line_index(owned("fn f(): i32 {\n let x = 1\n { let y = 2; y }; label x: loop { break label x }\n x\n}\n".as_bytes()))
    let at = Position(3usize, 1usize)
    let uri = "file:///test.mt".as_bytes()
    let safe = rename_reply("1".as_bytes(), uri, document, at, false, "y".as_bytes())
    let expected = "{\"jsonrpc\":\"2.0\",\"id\":1,\"result\":{\"changes\":{\"file:///test.mt\":[{\"range\":{\"start\":{\"line\":1,\"character\":5},\"end\":{\"line\":1,\"character\":6}},\"newText\":\"y\"},{\"range\":{\"start\":{\"line\":3,\"character\":1},\"end\":{\"line\":3,\"character\":2}},\"newText\":\"y\"}]}}}"
    assert(safe.as_slice() == expected.as_bytes(), "rename edited a shadowing use or a loop label")
    let captured = line_index(owned("fn f(): i32 {\n let x = 1\n { let y = 2; x }\n x\n}\n".as_bytes()))
    let refused = rename_reply("2".as_bytes(), uri, captured, at, false, "y".as_bytes())
    let error = "{\"jsonrpc\":\"2.0\",\"id\":2,\"error\":{\"code\":-32803,\"message\":\"'y' would change a binding\"}}"
    assert(refused.as_slice() == error.as_bytes(), "rename would capture a reference")
}
