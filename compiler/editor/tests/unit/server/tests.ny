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
    let uri = "file:///test.ny".as_bytes()
    let version = "test".as_bytes()
    var server = lsp_session()
    let _ = server.receive("{\"method\":\"initialize\",\"id\":1}".as_bytes(), version)
    let _ = server.receive("{\"method\":\"textDocument/didOpen\",\"params\":{\"textDocument\":{\"uri\":\"file:///test.ny\",\"text\":\"a\\ud83d\\ude00\\r\\nb\"}}}".as_bytes(), version)
    let _ = server.receive("{\"method\":\"textDocument/didChange\",\"params\":{\"textDocument\":{\"uri\":\"file:///test.ny\"},\"contentChanges\":[{\"range\":{\"start\":{\"line\":0,\"character\":1},\"end\":{\"line\":0,\"character\":3}},\"text\":\"x\"}]}}".as_bytes(), version)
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
    let _ = session.receive("{\"method\":\"textDocument/didOpen\",\"params\":{\"textDocument\":{\"uri\":\"file:///a.ny\",\"text\":\"fn f(x: i32) {\\n let y = x\\n y\\n}\\n\"}}}".as_bytes(), version)
    let update = session.receive("{\"method\":\"textDocument/definition\",\"id\":2,\"params\":{\"textDocument\":{\"uri\":\"file:///a.ny\"},\"position\":{\"line\":2,\"character\":1}}}".as_bytes(), version)
    let present(reply) = update.reply.as_view() else { panic("definition did not respond") }
    let expected = "{\"jsonrpc\":\"2.0\",\"id\":2,\"result\":[{\"uri\":\"file:///a.ny\",\"range\":{\"start\":{\"line\":1,\"character\":5},\"end\":{\"line\":1,\"character\":6}}}]}"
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
    let uri = "file:///test.ny".as_bytes()
    let safe = rename_reply("1".as_bytes(), uri, document, at, false, "y".as_bytes())
    let expected = "{\"jsonrpc\":\"2.0\",\"id\":1,\"result\":{\"changes\":{\"file:///test.ny\":[{\"range\":{\"start\":{\"line\":1,\"character\":5},\"end\":{\"line\":1,\"character\":6}},\"newText\":\"y\"},{\"range\":{\"start\":{\"line\":3,\"character\":1},\"end\":{\"line\":3,\"character\":2}},\"newText\":\"y\"}]}}}"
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
    let _ = session.receive("{\"method\":\"textDocument/didOpen\",\"params\":{\"textDocument\":{\"uri\":\"file:///a.ny\",\"text\":\"pub fn greet(value: i32): i32 { value }\\n\"}}}".as_bytes(), version)
    let _ = session.receive("{\"method\":\"textDocument/didOpen\",\"params\":{\"textDocument\":{\"uri\":\"file:///b.ny\",\"text\":\"import a.greet\\nfn other(value: i32): i32 { value }\\nfn run(): i32 { greet(value: other(value: 1)) }\\n\"}}}".as_bytes(), version)
    let _ = session.receive("{\"method\":\"textDocument/didOpen\",\"params\":{\"textDocument\":{\"uri\":\"file:///c.ny\",\"text\":\"import a.greet as g\\nfn call(): i32 { g(value: 2) }\\n\"}}}".as_bytes(), version)
    let _ = session.receive("{\"method\":\"textDocument/didOpen\",\"params\":{\"textDocument\":{\"uri\":\"file:///d.ny\",\"text\":\"pub fn greet(value: i32): i32 { value }\\nfn local(): i32 { greet(value: 3) }\\n\"}}}".as_bytes(), version)

    let update = session.receive("{\"method\":\"textDocument/rename\",\"id\":2,\"params\":{\"textDocument\":{\"uri\":\"file:///a.ny\"},\"position\":{\"line\":0,\"character\":13},\"newName\":\"target\"}}".as_bytes(), version)
    let present(reply) = update.reply.as_view() else { panic("parameter rename did not respond") }
    let success(json) = capture parse_json(reply.as_slice()) else { panic("invalid parameter rename JSON") }
    let changes = json.member(json.member(present(json.root), "result".as_bytes()), "changes".as_bytes())

    let present(a_idx) = json.member(changes, "file:///a.ny".as_bytes()) else { panic("missing edits for file:///a.ny") }
    let a_node = json.nodes[a_idx]
    assert((read reply.as_slice()[a_node.start..a_node.end]) == "[{\"range\":{\"start\":{\"line\":0,\"character\":13},\"end\":{\"line\":0,\"character\":18}},\"newText\":\"target\"},{\"range\":{\"start\":{\"line\":0,\"character\":32},\"end\":{\"line\":0,\"character\":37}},\"newText\":\"target\"}]".as_bytes(),
        "wrong parameter edits in declaring file")

    let present(b_idx) = json.member(changes, "file:///b.ny".as_bytes()) else { panic("missing edits for file:///b.ny") }
    let b_node = json.nodes[b_idx]
    assert((read reply.as_slice()[b_node.start..b_node.end]) == "[{\"range\":{\"start\":{\"line\":2,\"character\":22},\"end\":{\"line\":2,\"character\":27}},\"newText\":\"target\"}]".as_bytes(),
        "wrong named-argument edits in direct import caller or nested unrelated call was modified")

    let present(c_idx) = json.member(changes, "file:///c.ny".as_bytes()) else { panic("missing edits for file:///c.ny") }
    let c_node = json.nodes[c_idx]
    assert((read reply.as_slice()[c_node.start..c_node.end]) == "[{\"range\":{\"start\":{\"line\":1,\"character\":19},\"end\":{\"line\":1,\"character\":24}},\"newText\":\"target\"}]".as_bytes(),
        "missing or wrong named-argument edit in aliased import caller")

    assert(!json.member(changes, "file:///d.ny".as_bytes()).is_present(),
        "unrelated same-name function in another file was modified")
}

@test
fn renames_method_parameter_named_arguments_across_workspace_files_by_receiver_type(): Unit {
    let version = "test".as_bytes()
    var session = lsp_session()
    let _ = session.receive("{\"method\":\"initialize\",\"id\":1}".as_bytes(), version)
    let _ = session.receive("{\"method\":\"textDocument/didOpen\",\"params\":{\"textDocument\":{\"uri\":\"file:///counter.ny\",\"text\":\"pub type Counter {}\\nextend Counter { pub fn add(amount: i32): i32 { amount } }\\n\"}}}".as_bytes(), version)
    let _ = session.receive("{\"method\":\"textDocument/didOpen\",\"params\":{\"textDocument\":{\"uri\":\"file:///wallet.ny\",\"text\":\"pub type Wallet {}\\nextend Wallet { pub fn add(amount: i32): i32 { amount } }\\n\"}}}".as_bytes(), version)
    let _ = session.receive("{\"method\":\"textDocument/didOpen\",\"params\":{\"textDocument\":{\"uri\":\"file:///use_methods.ny\",\"text\":\"import counter.Counter\\nimport wallet.Wallet\\nfn run(c: Counter, w: Wallet): i32 { c.add(amount: 1) + w.add(amount: 2) }\\n\"}}}".as_bytes(), version)

    let update = session.receive("{\"method\":\"textDocument/rename\",\"id\":2,\"params\":{\"textDocument\":{\"uri\":\"file:///counter.ny\"},\"position\":{\"line\":1,\"character\":28},\"newName\":\"delta\"}}".as_bytes(), version)
    let present(reply) = update.reply.as_view() else { panic("method parameter rename did not respond") }
    let success(json) = capture parse_json(reply.as_slice()) else { panic("invalid method parameter rename JSON") }
    let changes = json.member(json.member(present(json.root), "result".as_bytes()), "changes".as_bytes())

    let present(c_idx) = json.member(changes, "file:///counter.ny".as_bytes()) else { panic("missing edits for file:///counter.ny") }
    let c_node = json.nodes[c_idx]
    assert((read reply.as_slice()[c_node.start..c_node.end]) == "[{\"range\":{\"start\":{\"line\":1,\"character\":28},\"end\":{\"line\":1,\"character\":34}},\"newText\":\"delta\"},{\"range\":{\"start\":{\"line\":1,\"character\":48},\"end\":{\"line\":1,\"character\":54}},\"newText\":\"delta\"}]".as_bytes(),
        "wrong method parameter edits in declaring file")

    let present(u_idx) = json.member(changes, "file:///use_methods.ny".as_bytes()) else { panic("missing edits for file:///use_methods.ny") }
    let u_node = json.nodes[u_idx]
    assert((read reply.as_slice()[u_node.start..u_node.end]) == "[{\"range\":{\"start\":{\"line\":2,\"character\":43},\"end\":{\"line\":2,\"character\":49}},\"newText\":\"delta\"}]".as_bytes(),
        "method call on target receiver was missed or unrelated receiver was modified")

    assert(!json.member(changes, "file:///wallet.ny".as_bytes()).is_present(),
        "unrelated Wallet.add method was modified")
}

@test
fn rejects_ambiguous_parameter_callees_with_call_and_declaration_locations(): Unit {
    let version = "test".as_bytes()
    var session = lsp_session()
    let _ = session.receive("{\"method\":\"initialize\",\"id\":1}".as_bytes(), version)
    let _ = session.receive("{\"method\":\"textDocument/didOpen\",\"params\":{\"textDocument\":{\"uri\":\"file:///a.ny\",\"text\":\"pub fn greet(value: i32): i32 { value }\\n\"}}}".as_bytes(), version)
    let _ = session.receive("{\"method\":\"textDocument/didOpen\",\"params\":{\"textDocument\":{\"uri\":\"file:///b.ny\",\"text\":\"pub fn greet(value: i32): i32 { value }\\n\"}}}".as_bytes(), version)
    let _ = session.receive("{\"method\":\"textDocument/didOpen\",\"params\":{\"textDocument\":{\"uri\":\"file:///caller.ny\",\"text\":\"import a.greet as g\\nimport b.greet as g\\nfn run() { g(value: 1) }\\n\"}}}".as_bytes(), version)
    let expected = "ambiguous callee 'g' at file:///caller.ny:3:12 (2 declarations): file:///a.ny:1:8 (greet), file:///b.ny:1:8 (greet); rename of parameter 'value' requires checked binding information"

    let update = session.receive("{\"method\":\"textDocument/rename\",\"id\":2,\"params\":{\"textDocument\":{\"uri\":\"file:///a.ny\"},\"position\":{\"line\":0,\"character\":13},\"newName\":\"target\"}}".as_bytes(), version)
    let present(reply) = update.reply.as_view() else { panic("ambiguous parameter rename did not respond") }
    assert(reply.as_slice() == "{\"jsonrpc\":\"2.0\",\"id\":2,\"error\":{\"code\":-32803,\"message\":\"ambiguous callee 'g' at file:///caller.ny:3:12 (2 declarations): file:///a.ny:1:8 (greet), file:///b.ny:1:8 (greet); rename of parameter 'value' requires checked binding information\"}}".as_bytes(),
        "ambiguous rename did not report the call and both declarations")
    let success(json) = capture parse_json(reply.as_slice()) else { panic("invalid ambiguous rename JSON") }
    assert(json.member(present(json.root), "result".as_bytes()).is_none(), "ambiguous rename returned edits")
    let present(message) = json.member(json.member(present(json.root), "error".as_bytes()), "message".as_bytes()) else { panic("missing ambiguity message") }
    assert(json.string(present(message)).or_panic() == expected.as_bytes(), "wrong ambiguity diagnostic")

    let prepare = session.receive("{\"method\":\"textDocument/prepareRename\",\"id\":3,\"params\":{\"textDocument\":{\"uri\":\"file:///a.ny\"},\"position\":{\"line\":0,\"character\":13}}}".as_bytes(), version)
    let present(prepared) = prepare.reply.as_view() else { panic("ambiguous parameter prepare rename did not respond") }
    assert(prepared.as_slice() == "{\"jsonrpc\":\"2.0\",\"id\":3,\"error\":{\"code\":-32803,\"message\":\"ambiguous callee 'g' at file:///caller.ny:3:12 (2 declarations): file:///a.ny:1:8 (greet), file:///b.ny:1:8 (greet); rename of parameter 'value' requires checked binding information\"}}".as_bytes(),
        "prepare rename did not preserve the ambiguity rejection")
}

@test
fn qualified_parameter_callees_disambiguate_same_name_functions(): Unit {
    let version = "test".as_bytes()
    var session = lsp_session()
    let _ = session.receive("{\"method\":\"initialize\",\"id\":1}".as_bytes(), version)
    let _ = session.receive("{\"method\":\"textDocument/didOpen\",\"params\":{\"textDocument\":{\"uri\":\"file:///a.ny\",\"text\":\"pub fn greet(value: i32): i32 { value }\\n\"}}}".as_bytes(), version)
    let _ = session.receive("{\"method\":\"textDocument/didOpen\",\"params\":{\"textDocument\":{\"uri\":\"file:///b.ny\",\"text\":\"pub fn greet(value: i32): i32 { value }\\n\"}}}".as_bytes(), version)
    let _ = session.receive("{\"method\":\"textDocument/didOpen\",\"params\":{\"textDocument\":{\"uri\":\"file:///caller.ny\",\"text\":\"import a\\nimport b\\nfn run() { a.greet(value: 1); b.greet(value: 2) }\\n\"}}}".as_bytes(), version)
    let update = session.receive("{\"method\":\"textDocument/rename\",\"id\":2,\"params\":{\"textDocument\":{\"uri\":\"file:///a.ny\"},\"position\":{\"line\":0,\"character\":13},\"newName\":\"target\"}}".as_bytes(), version)
    let present(reply) = update.reply.as_view() else { panic("qualified parameter rename did not respond") }
    let success(json) = capture parse_json(reply.as_slice()) else { panic("invalid qualified rename JSON") }
    let changes = json.member(json.member(present(json.root), "result".as_bytes()), "changes".as_bytes())
    assert(json.member(changes, "file:///a.ny".as_bytes()).is_present(), "qualified rename missed the target declaration")
    assert(!json.member(changes, "file:///b.ny".as_bytes()).is_present(), "qualified rename changed a different module's declaration")
    let present(caller) = json.member(changes, "file:///caller.ny".as_bytes()) else { panic("qualified rename missed the call") }
    let node = json.nodes[caller]
    assert((read reply.as_slice()[node.start..node.end]) == "[{\"range\":{\"start\":{\"line\":2,\"character\":19},\"end\":{\"line\":2,\"character\":24}},\"newText\":\"target\"}]".as_bytes(),
        "qualified rename missed its call or changed an unrelated call")
}

@test
fn reports_nested_sibling_callee_ambiguity_without_changing_unrelated_calls(): Unit {
    let uri = "file:///nested.ny".as_bytes()
    let document = line_index(owned("fn outer() {\n fn helper(value: i32): i32 { value }\n fn helper(value: i32): i32 { value }\n helper(value: 1)\n}\n".as_bytes()))
    let refused = rename_reply("1".as_bytes(), uri, document, Position(1usize, 13usize), false, "target".as_bytes())
    let expected = "{\"jsonrpc\":\"2.0\",\"id\":1,\"error\":{\"code\":-32803,\"message\":\"ambiguous callee 'helper' at file:///nested.ny:4:2 (2 declarations): file:///nested.ny:2:5 (helper), file:///nested.ny:3:5 (helper); rename of parameter 'value' requires checked binding information\"}}"
    assert(refused.as_slice() == expected.as_bytes(), "nested ambiguous callee did not identify both sibling declarations")

    let unique = line_index(owned("fn outer() {\n fn helper(value: i32): i32 { value }\n helper(value: 1)\n}\nfn other(value: i32): i32 { value }\n".as_bytes()))
    let safe = rename_reply("2".as_bytes(), uri, unique, Position(1usize, 13usize), false, "target".as_bytes())
    let success(json) = capture parse_json(safe.as_slice()) else { panic("invalid unique nested parameter rename JSON") }
    let changes = json.member(json.member(present(json.root), "result".as_bytes()), "changes".as_bytes())
    let present(file) = json.member(changes, "file:///nested.ny".as_bytes()) else { panic("unique nested rename missed its file") }
    let node = json.nodes[file]
    assert((read safe.as_slice()[node.start..node.end]) == "[{\"range\":{\"start\":{\"line\":1,\"character\":11},\"end\":{\"line\":1,\"character\":16}},\"newText\":\"target\"},{\"range\":{\"start\":{\"line\":1,\"character\":30},\"end\":{\"line\":1,\"character\":35}},\"newText\":\"target\"},{\"range\":{\"start\":{\"line\":2,\"character\":8},\"end\":{\"line\":2,\"character\":13}},\"newText\":\"target\"}]".as_bytes(),
        "unique nested rename missed a call or edited an unrelated function")
}

@test
fn reports_ambiguous_method_callees_for_the_same_receiver(): Unit {
    let version = "test".as_bytes()
    var session = lsp_session()
    let _ = session.receive("{\"method\":\"initialize\",\"id\":1}".as_bytes(), version)
    let _ = session.receive("{\"method\":\"textDocument/didOpen\",\"params\":{\"textDocument\":{\"uri\":\"file:///counter.ny\",\"text\":\"pub type Counter {}\\nextend Counter {\\n fn add(amount: i32): i32 { amount }\\n fn add(amount: i32): i32 { amount }\\n}\\n\"}}}".as_bytes(), version)
    let _ = session.receive("{\"method\":\"textDocument/didOpen\",\"params\":{\"textDocument\":{\"uri\":\"file:///caller.ny\",\"text\":\"import counter.Counter\\nfn run(c: Counter) { c.add(amount: 1) }\\n\"}}}".as_bytes(), version)
    let update = session.receive("{\"method\":\"textDocument/rename\",\"id\":2,\"params\":{\"textDocument\":{\"uri\":\"file:///counter.ny\"},\"position\":{\"line\":2,\"character\":9},\"newName\":\"delta\"}}".as_bytes(), version)
    let present(reply) = update.reply.as_view() else { panic("ambiguous method parameter rename did not respond") }
    assert(reply.as_slice() == "{\"jsonrpc\":\"2.0\",\"id\":2,\"error\":{\"code\":-32803,\"message\":\"ambiguous callee 'add' at file:///caller.ny:2:24 (2 declarations): file:///counter.ny:3:5 (add), file:///counter.ny:4:5 (add); rename of parameter 'amount' requires checked binding information\"}}".as_bytes(),
        "ambiguous method call did not report both declarations for its receiver")
}

@test
fn bounds_ambiguous_callee_diagnostics_without_hiding_the_total(): Unit {
    let uri = "file:///many.ny".as_bytes()
    let document = line_index(owned("fn outer() {\n fn helper(value: i32): i32 { value }\n fn helper(value: i32): i32 { value }\n fn helper(value: i32): i32 { value }\n fn helper(value: i32): i32 { value }\n fn helper(value: i32): i32 { value }\n fn helper(value: i32): i32 { value }\n fn helper(value: i32): i32 { value }\n fn helper(value: i32): i32 { value }\n fn helper(value: i32): i32 { value }\n helper(value: 1)\n}\n".as_bytes()))
    let refused = rename_reply("1".as_bytes(), uri, document, Position(1usize, 13usize), false, "target".as_bytes())
    let expected = "{\"jsonrpc\":\"2.0\",\"id\":1,\"error\":{\"code\":-32803,\"message\":\"ambiguous callee 'helper' at file:///many.ny:11:2 (9 declarations): file:///many.ny:2:5 (helper), file:///many.ny:3:5 (helper), file:///many.ny:4:5 (helper), file:///many.ny:5:5 (helper), file:///many.ny:6:5 (helper), file:///many.ny:7:5 (helper), file:///many.ny:8:5 (helper), file:///many.ny:9:5 (helper), and 1 more; rename of parameter 'value' requires checked binding information\"}}"
    assert(refused.as_slice() == expected.as_bytes(), "ambiguous rename did not bound candidate locations or preserve their total")
}

@test
fn nested_callees_shadow_outer_functions_without_making_them_ambiguous(): Unit {
    let uri = "file:///shadow.ny".as_bytes()
    let global = line_index(owned("fn helper(value: i32): i32 { value }\nfn outer() {\n fn helper(value: i32): i32 { value }\n helper(value: 1)\n}\n".as_bytes()))
    let global_reply = rename_reply("1".as_bytes(), uri, global, Position(0usize, 12usize), false, "target".as_bytes())
    let success(global_json) = capture parse_json(global_reply.as_slice()) else { panic("invalid shadowed global rename JSON") }
    let global_changes = global_json.member(global_json.member(present(global_json.root), "result".as_bytes()), "changes".as_bytes())
    let present(global_file) = global_json.member(global_changes, "file:///shadow.ny".as_bytes()) else { panic("shadowed global rename missed its file") }
    let global_node = global_json.nodes[global_file]
    assert((read global_reply.as_slice()[global_node.start..global_node.end]) == "[{\"range\":{\"start\":{\"line\":0,\"character\":10},\"end\":{\"line\":0,\"character\":15}},\"newText\":\"target\"},{\"range\":{\"start\":{\"line\":0,\"character\":29},\"end\":{\"line\":0,\"character\":34}},\"newText\":\"target\"}]".as_bytes(),
        "global rename edited a nested function shadowing it")

    let nested = line_index(owned("fn outer() {\n fn helper(value: i32): i32 { value }\n fn inner() {\n  fn helper(value: i32): i32 { value }\n  helper(value: 1)\n }\n helper(value: 2)\n}\n".as_bytes()))
    let nested_reply = rename_reply("2".as_bytes(), uri, nested, Position(1usize, 13usize), false, "target".as_bytes())
    let success(nested_json) = capture parse_json(nested_reply.as_slice()) else { panic("invalid shadowed nested rename JSON") }
    let nested_changes = nested_json.member(nested_json.member(present(nested_json.root), "result".as_bytes()), "changes".as_bytes())
    let present(nested_file) = nested_json.member(nested_changes, "file:///shadow.ny".as_bytes()) else { panic("shadowed nested rename missed its file") }
    let nested_node = nested_json.nodes[nested_file]
    assert((read nested_reply.as_slice()[nested_node.start..nested_node.end]) == "[{\"range\":{\"start\":{\"line\":1,\"character\":11},\"end\":{\"line\":1,\"character\":16}},\"newText\":\"target\"},{\"range\":{\"start\":{\"line\":1,\"character\":30},\"end\":{\"line\":1,\"character\":35}},\"newText\":\"target\"},{\"range\":{\"start\":{\"line\":6,\"character\":8},\"end\":{\"line\":6,\"character\":13}},\"newText\":\"target\"}]".as_bytes(),
        "outer nested rename edited a deeper function shadowing it")
}
