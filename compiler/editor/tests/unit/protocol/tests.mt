import alloc.vec.{ List, with_capacity }
import super.super.doctest.decimal
import super.super.formatter.format_command_source
import super.super.text.{ LineIndex, Position, TextRange }
import super.{ LspFrameError, frame_lsp_message, lsp_frame_extent, read_lsp_frame }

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

@test
fn rejects_malformed_duplicate_and_overflowing_content_length(): Unit {
    match capture lsp_frame_extent("Content-Length: 10abc\r\n\r\n0123456789".as_bytes()) {
        failure(LspFrameError.InvalidLength) => {},
        _ => assert(false, "trailing non-whitespace junk after Content-Length was accepted")
    }
    match capture lsp_frame_extent("Content-Length: 10 20\r\n\r\n0123456789".as_bytes()) {
        failure(LspFrameError.InvalidLength) => {},
        _ => assert(false, "trailing tokens after Content-Length were accepted")
    }
    match capture lsp_frame_extent("Content-Length: +2\r\n\r\n{}".as_bytes()) {
        failure(LspFrameError.InvalidLength) => {},
        _ => assert(false, "signed Content-Length was accepted")
    }
    match capture lsp_frame_extent("Content-Length: 99999999999999999999abc\r\n\r\n".as_bytes()) {
        failure(LspFrameError.InvalidLength) => {},
        _ => assert(false, "oversize Content-Length with trailing junk was not rejected as InvalidLength")
    }
    match capture lsp_frame_extent("Content-Length: 2\r\nContent-Length: 4\r\n\r\n{}".as_bytes()) {
        failure(LspFrameError.InvalidLength) => {},
        _ => assert(false, "conflicting duplicate Content-Length headers were accepted")
    }
    match capture lsp_frame_extent("Content-Length: 2\r\ncontent-length: 2\r\n\r\n{}".as_bytes()) {
        failure(LspFrameError.InvalidLength) => {},
        _ => assert(false, "repeated duplicate Content-Length headers were accepted")
    }
    match capture lsp_frame_extent("Content-Length: 184467440737095516160000000000\r\n\r\n".as_bytes()) {
        failure(LspFrameError.MessageTooLarge) => {},
        _ => assert(false, "integer-overflowing Content-Length was not reported as MessageTooLarge")
    }
    let success(present(frame)) = capture read_lsp_frame("Content-Length: 2 \t \r\n\r\n{}".as_bytes()) else {
        assert(false, "valid Content-Length with trailing horizontal whitespace was rejected")
        return
    }
    assert(frame.end - frame.begin == 2usize, "wrong body length with trailing horizontal whitespace")
}
