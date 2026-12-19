import alloc.hash_map.{ Map }
import alloc.vec.{ List, with_capacity }
import super.super.doctest.decimal
import super.super.html.json_string
import super.super.json.{ Json, JsonKind }
import super.super.protocol.{ lsp_formatting }
import super.super.symbols.{ SymbolIndex, document_symbols }
import super.super.text.{ LineIndex, Position, TextRange }
import super.{ LspDiagnostic, LspSession, SymbolFrame }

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

pub parent fn owned(read bytes: [u8]): List<u8> {
    var result = with_capacity<u8>(bytes.len())
    result.extend_from_slice(bytes)
    result
}

pub parent fn position(mut out: List<u8>, value: Position): Unit {
    out.extend_from_slice("{\"line\":".as_bytes())
    decimal(mut out, value.line)
    out.extend_from_slice(",\"character\":".as_bytes())
    decimal(mut out, value.character)
    out.push(b'}')
}

pub parent fn range(mut out: List<u8>, value: TextRange): Unit {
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
        if let present(at) = issue.related {
            out.extend_from_slice(b",\"relatedInformation\":[{\"location\":{\"uri\":")
            json_string(mut out, uri)
            out.extend_from_slice(b",\"range\":")
            range(mut out, TextRange(lines.position(at.0), lines.position(at.1)))
            out.extend_from_slice(b"},\"message\":\"Related source location\"}]")
        }
        out.push(b'}')
    }
    out.extend_from_slice("]}}".as_bytes())
    out
}

pub parent fn result(read id: [u8], read body: [u8]): List<u8> {
    var out = owned("{\"jsonrpc\":\"2.0\",\"id\":".as_bytes())
    out.extend_from_slice(id)
    out.extend_from_slice(",\"result\":".as_bytes())
    out.extend_from_slice(body)
    out.push(b'}')
    out
}

pub parent fn failure_reply(read id: [u8], code: usize, read message: [u8]): List<u8> {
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

pub parent fn position_of(read input: [u8], read json: Json, member: usize?): Position {
    Position(integer(input, json, json.member(member, "line".as_bytes())),
        integer(input, json, json.member(member, "character".as_bytes())))
}

pub parent fn edit_range(read input: [u8], read json: Json, member: usize?): TextRange? {
    if !member.is_present() { return none }
    present(TextRange(position_of(input, json, json.member(member, "start".as_bytes())),
        position_of(input, json, json.member(member, "end".as_bytes()))))
}

pub parent fn formatting_reply(read id: [u8], read document: LineIndex): List<u8> {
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

pub parent fn symbols_reply(read id: [u8], read document: LineIndex): List<u8> {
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
