import alloc.hash_map.Map
import alloc.vec.{ List, with_capacity }
import mettle_syntax.{ Kind, NodeKind, Token, parse, tokenize }
import super.{ document_symbols }

@test
fn retains_nested_symbols_in_incomplete_source(): Unit {
    let text = "module nested {\n  type Thing { value: i32 }\n  fn incomplete(x: i32) {\n"
    let symbols = document_symbols(text.as_bytes())
    assert(symbols.len() == 5 && symbols[0usize].end == text.as_bytes().len(), "open declarations lost their ranges")
    assert(symbols[1usize].parent == present(0usize) && symbols[2usize].parent == present(1usize) &&
        symbols[2usize].name.as_slice() == "value".as_bytes(), "nested product field was not indexed")
    assert(symbols[3usize].name.as_slice() == "incomplete".as_bytes() && symbols[4usize].kind.scoped(),
        "function and parameter were not indexed separately")
}
