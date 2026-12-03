import alloc.vec.{ List, with_capacity }
import super.doctest.decimal
import super.formatter.format_command_source
import super.text.{ LineIndex, Position, TextRange }

pub const LSP_HEADER_BYTES: usize = 8 << 10
pub const LSP_MESSAGE_BYTES: usize = 64 << 20

pub copy type LspFrame { pub begin: usize; pub end: usize }
pub copy enum LspFrameError { InvalidLength, HeadersTooLarge, MessageTooLarge }

fn starts_content_length(read line: [u8]): bool {
    let name = "content-length:".as_bytes()
    if line.len() < name.len() { return false }
    for i in 0usize..name.len() {
        let byte = line[i]
        let lower = if byte >= b'A' && byte <= b'Z' { byte + (b'a' - b'A') } else { byte }
        if lower != name[i] { return false }
    }
    true
}

fn content_length(read line: [u8]): usize throws LspFrameError {
    var at = 15usize
    while at < line.len() && " \t\r\n\u{b}\u{c}".as_bytes().contains(line[at]) { at += 1 }
    if at < line.len() && line[at] == b'+' { at += 1 }
    let start = at
    var count = 0usize
    while at < line.len() && line[at] >= b'0' && line[at] <= b'9' {
        let digit = (line[at] - b'0') as usize
        if count > (LSP_MESSAGE_BYTES - digit) / 10 { throw LspFrameError.MessageTooLarge }
        count = count * 10 + digit
        at += 1
    }
    if at == start { throw LspFrameError.InvalidLength }
    count
}

pub fn lsp_frame_extent(read input: [u8]): LspFrame? throws LspFrameError {
    var begin = 0usize
    var length: usize? = none
    for at in 0usize..input.len() {
        if at >= LSP_HEADER_BYTES { throw LspFrameError.HeadersTooLarge }
        if input[at] != b'\n' { continue }
        let end = if at > begin && input[at - 1] == b'\r' { at - 1 } else { at }
        if end == begin {
            if let present(body) = length {
                let offset = at + 1
                return present(LspFrame(offset, offset + body))
            }
        } else {
            let line = read input[begin..end]
            if starts_content_length(line) { length = present(try content_length(line)) }
        }
        begin = at + 1
    }
    none
}

pub fn read_lsp_frame(read input: [u8]): LspFrame? throws LspFrameError {
    let present(frame) = try lsp_frame_extent(input) else { return none }
    if frame.end > input.len() { return none }
    present(frame)
}

pub fn frame_lsp_message(read body: [u8]): List<u8> {
    var out = with_capacity<u8>(body.len())
    out.extend_from_slice("Content-Length: ".as_bytes())
    decimal(mut out, body.len())
    out.extend_from_slice("\r\n\r\n".as_bytes())
    out.extend_from_slice(body)
    out
}

pub fn uri_from_path(read path: [u8]): List<u8> {
    let hex = "0123456789ABCDEF".as_bytes()
    var uri = with_capacity<u8>(7 + path.len())
    uri.extend_from_slice("file://".as_bytes())
    for byte in path {
        if " #?%".as_bytes().contains(byte) {
            uri.push(b'%')
            let high = hex[(byte >> 4) as usize]
            let low = hex[(byte & 15u8) as usize]
            uri.push(high)
            uri.push(low)
        } else { uri.push(byte) }
    }
    uri
}

pub type TextEdit { pub range: TextRange; pub text: List<u8> }

pub fn lsp_formatting(read document: LineIndex): List<TextEdit>? {
    let input = document.contents()
    let success(formatted) = capture format_command_source(input, 0u32) else { return none }
    var edits = List<TextEdit>()
    if formatted.as_slice() != input {
        let range = TextRange(Position(0usize, 0usize), document.position(input.len()))
        edits.push(TextEdit(range, take formatted))
    }
    present(take edits)
}

@test
fn frames_complete_json_by_byte_length(): Unit {
    let body = "{\"text\":\"😀\"}"
    let wire = frame_lsp_message(body.as_bytes())
    let success(present(frame)) = capture read_lsp_frame(wire.as_slice()) else {
        assert(false, "complete frame rejected")
        return
    }
    let message = read wire.as_slice()[frame.begin..frame.end]
    assert(message == body.as_bytes(), "UTF-8 response length was counted in characters")
    let partial = read wire.as_slice()[0usize..wire.len() - 1]
    let success(present(extent)) = capture lsp_frame_extent(partial) else {
        assert(false, "complete header did not expose the body extent")
        return
    }
    assert(extent.begin == frame.begin && extent.end == frame.end, "packet boundaries changed with body availability")
    match capture read_lsp_frame(partial) {
        success(none) => {},
        _ => assert(false, "partial body was accepted")
    }
    match capture read_lsp_frame("cOnTeNt-LeNgTh: 99999999999999999999\n\n".as_bytes()) {
        failure(LspFrameError.MessageTooLarge) => {},
        _ => assert(false, "oversize length bypassed framing admission")
    }
}
