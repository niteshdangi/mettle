import alloc.hash_map.{ Map, Set }
import alloc.vec.{ List, with_capacity }
import core.text.Text
import super.super.doctest.decimal
import super.super.html.json_string
import super.super.json.{ Json, JsonKind, parse_json }
import super.super.protocol.{ LSP_MESSAGE_BYTES, lsp_formatting }
import super.super.symbols.{ LocalRenameError, Occurrence, SymbolKind, SymbolRole, call_signatures, document_symbols, lexical_index }
import super.super.text.{ LineIndex, Position, TextRange, line_index }
import super.{ completion_reply, lsp_session, owned, position, range, rename_reply, result, signature_reply }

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
