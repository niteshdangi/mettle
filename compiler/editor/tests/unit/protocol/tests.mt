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
