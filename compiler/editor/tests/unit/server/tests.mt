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

@test
fn enforces_initialize_shutdown_lifecycle_and_request_id_validation(): Unit {
    let version = "test".as_bytes()
    var server = lsp_session()

    // initialize without an id must fail and must not initialize the server
    let no_id = server.receive("{\"method\":\"initialize\"}".as_bytes(), version)
    let present(no_id_reply) = no_id.reply.as_view() else { panic("missing error reply for initialize without id") }
    assert(no_id_reply.as_slice() == "{\"jsonrpc\":\"2.0\",\"id\":null,\"error\":{\"code\":-32600,\"message\":\"initialize requires a request id\"}}".as_bytes(),
        "initialize without request id did not return -32600")

    // initialize with invalid id types (boolean, null, array, object) must fail without mutating state
    for bad in [
        "{\"method\":\"initialize\",\"id\":true}",
        "{\"method\":\"initialize\",\"id\":null}",
        "{\"method\":\"initialize\",\"id\":[]}",
        "{\"method\":\"initialize\",\"id\":{}}"
    ] {
        let res = server.receive(bad.as_bytes(), version)
        let present(reply) = res.reply.as_view() else { panic("missing error reply for invalid request id") }
        assert(reply.as_slice() == "{\"jsonrpc\":\"2.0\",\"id\":null,\"error\":{\"code\":-32600,\"message\":\"invalid request id\"}}".as_bytes(),
            "invalid request id was not rejected with -32600")
    }

    // Server must still be uninitialized after the rejected initialize attempts
    let pre_shutdown = server.receive("{\"method\":\"shutdown\",\"id\":1}".as_bytes(), version)
    let present(pre_reply) = pre_shutdown.reply.as_view() else { panic("missing uninitialized error reply") }
    assert(pre_reply.as_slice() == "{\"jsonrpc\":\"2.0\",\"id\":1,\"error\":{\"code\":-32002,\"message\":\"the server is not initialized\"}}".as_bytes(),
        "failed initialize mutated server into initialized state")

    // Valid initialize succeeds once
    let init_ok = server.receive("{\"method\":\"initialize\",\"id\":2}".as_bytes(), version)
    let present(init_reply) = init_ok.reply.as_view() else { panic("valid initialize did not respond") }
    let success(init_json) = capture parse_json(init_reply.as_slice()) else { panic("invalid initialize JSON") }
    assert(init_json.member(present(init_json.root), "result".as_bytes()).is_present(), "valid initialize did not return result")

    // Second initialize must fail with -32600
    let second_init = server.receive("{\"method\":\"initialize\",\"id\":3}".as_bytes(), version)
    let present(second_reply) = second_init.reply.as_view() else { panic("double initialize did not respond") }
    assert(second_reply.as_slice() == "{\"jsonrpc\":\"2.0\",\"id\":3,\"error\":{\"code\":-32600,\"message\":\"the server is already initialized\"}}".as_bytes(),
        "double initialize was not rejected")

    // Shutdown without an id must fail and must not shut down the server
    let bad_shutdown = server.receive("{\"method\":\"shutdown\"}".as_bytes(), version)
    let present(bad_sd_reply) = bad_shutdown.reply.as_view() else { panic("shutdown without id did not respond") }
    assert(bad_sd_reply.as_slice() == "{\"jsonrpc\":\"2.0\",\"id\":null,\"error\":{\"code\":-32600,\"message\":\"shutdown requires a request id\"}}".as_bytes(),
        "shutdown without request id was not rejected")

    // Valid shutdown succeeds
    let sd_ok = server.receive("{\"method\":\"shutdown\",\"id\":4}".as_bytes(), version)
    let present(sd_reply) = sd_ok.reply.as_view() else { panic("valid shutdown did not respond") }
    assert(sd_reply.as_slice() == "{\"jsonrpc\":\"2.0\",\"id\":4,\"result\":null}".as_bytes(),
        "valid shutdown did not return null result")

    // initialize after shutdown must fail with -32600 instead of re-initializing
    let post_init = server.receive("{\"method\":\"initialize\",\"id\":5}".as_bytes(), version)
    let present(post_reply) = post_init.reply.as_view() else { panic("initialize after shutdown did not respond") }
    assert(post_reply.as_slice() == "{\"jsonrpc\":\"2.0\",\"id\":5,\"error\":{\"code\":-32600,\"message\":\"the server is shut down\"}}".as_bytes(),
        "initialize bypassed shutdown check")

    let _ = server.receive("{\"method\":\"exit\"}".as_bytes(), version)
    assert(server.finished() && server.exit_status() == 0, "server did not exit cleanly after shutdown")
}

@test
fn renames_parameter_named_arguments_across_workspace_files_by_target(): Unit {
    let version = "test".as_bytes()
    var session = lsp_session()
    let _ = session.receive("{\"method\":\"initialize\",\"id\":1}".as_bytes(), version)
    let _ = session.receive("{\"method\":\"textDocument/didOpen\",\"params\":{\"textDocument\":{\"uri\":\"file:///a.mt\",\"text\":\"pub fn greet(value: i32): i32 { value }\\n\"}}}".as_bytes(), version)
    let _ = session.receive("{\"method\":\"textDocument/didOpen\",\"params\":{\"textDocument\":{\"uri\":\"file:///b.mt\",\"text\":\"import a.greet\\nfn other(value: i32): i32 { value }\\nfn run(): i32 { greet(value: other(value: 1)) }\\n\"}}}".as_bytes(), version)
    let _ = session.receive("{\"method\":\"textDocument/didOpen\",\"params\":{\"textDocument\":{\"uri\":\"file:///c.mt\",\"text\":\"import a.greet as g\\nfn call(): i32 { g(value: 2) }\\n\"}}}".as_bytes(), version)
    let _ = session.receive("{\"method\":\"textDocument/didOpen\",\"params\":{\"textDocument\":{\"uri\":\"file:///d.mt\",\"text\":\"pub fn greet(value: i32): i32 { value }\\nfn local(): i32 { greet(value: 3) }\\n\"}}}".as_bytes(), version)

    let update = session.receive("{\"method\":\"textDocument/rename\",\"id\":2,\"params\":{\"textDocument\":{\"uri\":\"file:///a.mt\"},\"position\":{\"line\":0,\"character\":13},\"newName\":\"target\"}}".as_bytes(), version)
    let present(reply) = update.reply.as_view() else { panic("parameter rename did not respond") }
    let success(json) = capture parse_json(reply.as_slice()) else { panic("invalid parameter rename JSON") }
    let changes = json.member(json.member(present(json.root), "result".as_bytes()), "changes".as_bytes())

    let present(a_idx) = json.member(changes, "file:///a.mt".as_bytes()) else { panic("missing edits for file:///a.mt") }
    let a_node = json.nodes[a_idx]
    assert((read reply.as_slice()[a_node.start..a_node.end]) == "[{\"range\":{\"start\":{\"line\":0,\"character\":13},\"end\":{\"line\":0,\"character\":18}},\"newText\":\"target\"},{\"range\":{\"start\":{\"line\":0,\"character\":32},\"end\":{\"line\":0,\"character\":37}},\"newText\":\"target\"}]".as_bytes(),
        "wrong parameter edits in declaring file")

    let present(b_idx) = json.member(changes, "file:///b.mt".as_bytes()) else { panic("missing edits for file:///b.mt") }
    let b_node = json.nodes[b_idx]
    assert((read reply.as_slice()[b_node.start..b_node.end]) == "[{\"range\":{\"start\":{\"line\":2,\"character\":22},\"end\":{\"line\":2,\"character\":27}},\"newText\":\"target\"}]".as_bytes(),
        "wrong named-argument edits in direct import caller or nested unrelated call was modified")

    let present(c_idx) = json.member(changes, "file:///c.mt".as_bytes()) else { panic("missing edits for file:///c.mt") }
    let c_node = json.nodes[c_idx]
    assert((read reply.as_slice()[c_node.start..c_node.end]) == "[{\"range\":{\"start\":{\"line\":1,\"character\":19},\"end\":{\"line\":1,\"character\":24}},\"newText\":\"target\"}]".as_bytes(),
        "missing or wrong named-argument edit in aliased import caller")

    assert(!json.member(changes, "file:///d.mt".as_bytes()).is_present(),
        "unrelated same-name function in another file was modified")
}

@test
fn renames_method_parameter_named_arguments_across_workspace_files_by_receiver_type(): Unit {
    let version = "test".as_bytes()
    var session = lsp_session()
    let _ = session.receive("{\"method\":\"initialize\",\"id\":1}".as_bytes(), version)
    let _ = session.receive("{\"method\":\"textDocument/didOpen\",\"params\":{\"textDocument\":{\"uri\":\"file:///counter.mt\",\"text\":\"pub type Counter {}\\nextend Counter { pub fn add(amount: i32): i32 { amount } }\\n\"}}}".as_bytes(), version)
    let _ = session.receive("{\"method\":\"textDocument/didOpen\",\"params\":{\"textDocument\":{\"uri\":\"file:///wallet.mt\",\"text\":\"pub type Wallet {}\\nextend Wallet { pub fn add(amount: i32): i32 { amount } }\\n\"}}}".as_bytes(), version)
    let _ = session.receive("{\"method\":\"textDocument/didOpen\",\"params\":{\"textDocument\":{\"uri\":\"file:///use_methods.mt\",\"text\":\"import counter.Counter\\nimport wallet.Wallet\\nfn run(c: Counter, w: Wallet): i32 { c.add(amount: 1) + w.add(amount: 2) }\\n\"}}}".as_bytes(), version)

    let update = session.receive("{\"method\":\"textDocument/rename\",\"id\":2,\"params\":{\"textDocument\":{\"uri\":\"file:///counter.mt\"},\"position\":{\"line\":1,\"character\":28},\"newName\":\"delta\"}}".as_bytes(), version)
    let present(reply) = update.reply.as_view() else { panic("method parameter rename did not respond") }
    let success(json) = capture parse_json(reply.as_slice()) else { panic("invalid method parameter rename JSON") }
    let changes = json.member(json.member(present(json.root), "result".as_bytes()), "changes".as_bytes())

    let present(c_idx) = json.member(changes, "file:///counter.mt".as_bytes()) else { panic("missing edits for file:///counter.mt") }
    let c_node = json.nodes[c_idx]
    assert((read reply.as_slice()[c_node.start..c_node.end]) == "[{\"range\":{\"start\":{\"line\":1,\"character\":28},\"end\":{\"line\":1,\"character\":34}},\"newText\":\"delta\"},{\"range\":{\"start\":{\"line\":1,\"character\":48},\"end\":{\"line\":1,\"character\":54}},\"newText\":\"delta\"}]".as_bytes(),
        "wrong method parameter edits in declaring file")

    let present(u_idx) = json.member(changes, "file:///use_methods.mt".as_bytes()) else { panic("missing edits for file:///use_methods.mt") }
    let u_node = json.nodes[u_idx]
    assert((read reply.as_slice()[u_node.start..u_node.end]) == "[{\"range\":{\"start\":{\"line\":2,\"character\":43},\"end\":{\"line\":2,\"character\":49}},\"newText\":\"delta\"}]".as_bytes(),
        "method call on target receiver was missed or unrelated receiver was modified")

    assert(!json.member(changes, "file:///wallet.mt".as_bytes()).is_present(),
        "unrelated Wallet.add method was modified")
}
