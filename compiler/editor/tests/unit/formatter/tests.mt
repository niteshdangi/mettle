import alloc.vec.{ List, with_capacity }
import core.text.Text
import mettle_foundation.Diagnostics
import mettle_syntax.{ Kind, Token, NodeKind, Parsed, parse }
import super.{ FormatError, format, format_command_source, format_source, layout, same_bytes }

@test
fn canonical_layout_wraps_lists_and_normalizes_blank_lines(): Unit {
    let input = "\r\nfn f(){\r\n\r\ncall(first_argument_has_a_long_name,second_argument_has_a_long_name,third_argument_has_a_long_name,fourth_argument_has_a_long_name)\r\n\r\n}\r\n\r\n"
    let expected = "fn f() {\n    call(first_argument_has_a_long_name, second_argument_has_a_long_name,\n        third_argument_has_a_long_name, fourth_argument_has_a_long_name)\n}\n"
    let success(formatted) = capture format_command_source(input.as_bytes(), 0u32) else {
        assert(false, "valid canonical layout refused")
        return
    }
    assert(same_bytes(formatted.as_slice(), expected.as_bytes()), "canonical wrapping or blank-line normalization differs")
    let success(repeated) = capture format_command_source(formatted.as_slice(), 0u32) else {
        assert(false, "canonical output refused")
        return
    }
    assert(formatted == repeated, "canonical wrapping was not a fixed point")
}

@test
fn preserves_line_breaks_and_statement_tails(): Unit {
    let input = "\r\nfn compare(a  : i32,b : i32):bool{\r\na>\r\nb\r\n}\r\n\r\n\r\nfn discard(){\n1;\n}"
    let expected = "\r\nfn compare(a: i32, b: i32): bool {\r\n    a>\r\n        b\r\n}\r\n\r\n\r\nfn discard() {\n    1;\n}"
    let success(formatted) = capture format_source(input.as_bytes(), 0u32) else {
        assert(false, "valid input refused")
        return
    }
    assert(same_bytes(formatted.as_slice(), expected.as_bytes()), "layout changed a separator or used the wrong indentation")
    let success(repeated) = capture format_source(formatted.as_slice(), 0u32) else {
        assert(false, "formatter refused its own output")
        return
    }
    assert(formatted == repeated, "second format changed the output")
}

@test
fn distinguishes_match_arms_from_generic_continuations(): Unit {
    let input = "type Item{\nvalue: Heap<Inner<i32>>\nenabled: bool\n}\nfn f(){\nmatch 1{\n0=>0,\n1=>1,\n}\n}"
    let expected = "type Item {\n    value: Heap<Inner<i32>>\n    enabled: bool\n}\nfn f() {\n    match 1 {\n        0 => 0,\n        1 => 1,\n    }\n}"
    let success(formatted) = capture format_source(input.as_bytes(), 0u32) else {
        assert(false, "valid match or generic refused")
        return
    }
    assert(same_bytes(formatted.as_slice(), expected.as_bytes()), "match arms or generic closers changed continuation indentation")
}

@test
fn leaves_macro_trees_interpolations_and_comments_intact(): Unit {
    let input = "macro echo{\n($x:expr) => { $x  };\n}\nfn f(){\nlet a=echo!( 1 ) // note  \nshow(f\"{ a  + 1 }\")\n}"
    let expected = "macro echo {\n($x:expr) => { $x  };\n}\nfn f() {\n    let a = echo!( 1 ) // note  \n    show(f\"{ a  + 1 }\")\n}"
    let success(formatted) = capture format_source(input.as_bytes(), 0u32) else {
        assert(false, "valid opaque syntax refused")
        return
    }
    assert(same_bytes(formatted.as_slice(), expected.as_bytes()), "opaque syntax or comment bytes changed")
}

@test
fn refuses_invalid_source_and_token_merging(): Unit {
    match capture format_source("fn broken() {".as_bytes(), 17u32) {
        failure(FormatError.InvalidSource(diagnostics)) => {
            assert(diagnostics.error_count != 0usize && diagnostics.issues[0usize].span.source == 17u32,
                "original parse diagnostics lost")
        },
        _ => assert(false, "malformed input did not produce a parse diagnostic")
    }
    match capture format_source("\r \n".as_bytes(), 0u32) {
        failure(FormatError.ChangedTokens) => {},
        _ => assert(false, "two distinct line endings would merge into CRLF")
    }
}
