import alloc.vec.{ List, with_capacity }
import core.text.Text
import mettle_foundation.{ Diagnostics, Span }
import mettle_syntax.{ Kind, NodeKind, Parsed, SyntaxNode, parse }
import super.super.text.{ LineIndex, line_index }
import super.{ extract_docs }

@test
fn preserves_original_documentation_scopes_and_headers(): Unit {
    let source = "//! file\r\n/// before\n@inline(always)\n/// after\npub fn f(x: i32): i32 { x }\npub module nested {\n//! module\n/// field docs\npub type Data { value: i32 }\n}\nfn private_item() {}\n@test\npub fn hidden_test() {}\n"
    let success(page) = capture extract_docs(source.as_bytes(), 5u32, false) else {
        assert(false, "valid documentation source failed")
        return
    }
    assert(page.docs.len() == 1 && page.docs[0usize].text.as_slice() == "file".as_bytes(), "file docs changed")
    assert(page.items.len() == 2, "private or test item included")
    let function = read page.items[0usize]
    assert(function.signature.as_slice() == "pub fn f(x: i32): i32".as_bytes(), "function body leaked into signature")
    assert(function.docs.len() == 2 && function.docs[1usize].number == 4 && function.docs[1usize].span.source == 5u32,
        "comments between attributes lost provenance")
    let nested = read page.items[1usize]
    assert(nested.docs[0usize].text.as_slice() == "module".as_bytes() && nested.body_end.is_present(),
        "inline module lost inner documentation or insertion offset")
    assert(nested.members[0usize].members[0usize].name.as_slice() == "value".as_bytes(), "private product field omitted")
}
