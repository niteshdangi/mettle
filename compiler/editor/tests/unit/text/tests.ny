import alloc.vec.{ List, with_capacity }
import core.cmp.min
import super.{ Position, TextRange, line_index, path_from_uri }

@test
fn applies_ranged_edits_in_utf16_units(): Unit {
    var bytes = List<u8>()
    bytes.extend_from_slice("a😀é\r\nlast".as_bytes())
    var lines = line_index(take bytes)
    assert(lines.offset(Position(0usize, 3usize)) == 5usize, "surrogate pair counted incorrectly")
    assert(lines.offset(Position(0usize, 99usize)) == 7usize, "position extends past CRLF")
    assert(lines.position(5usize).character == 3usize, "wrong UTF-16 column")
    lines.replace(present(TextRange(Position(0usize, 3usize), Position(0usize, 1usize))), "x\n".as_bytes())
    assert(lines.contents() == "ax\né\r\nlast".as_bytes(), "ranged edit used byte columns")
    lines.replace(present(TextRange(Position(1usize, 0usize), Position(2usize, 0usize))), "".as_bytes())
    assert(lines.contents() == "ax\nlast".as_bytes(), "line offsets were not refreshed")
}

@test
fn decodes_file_paths_without_an_authority(): Unit {
    assert(path_from_uri("file://server/a%20b%2emt%GG".as_bytes()).as_slice() == "/a b.ny%GG".as_bytes(),
        "lost a path byte or retained the authority")
    assert(path_from_uri("untitled:hello%20world".as_bytes()).as_slice() == "untitled:hello%20world".as_bytes(),
        "decoded a non-file URI")
}

@test
fn handles_cr_only_and_crlf_boundaries_in_utf16_coordinates(): Unit {
    var cr_bytes = List<u8>()
    cr_bytes.extend_from_slice("a😀\rb\r\nc\rd".as_bytes())
    var lines = line_index(take cr_bytes)
    // Line 0: "a😀" (bytes 0..5, UTF-16 len 3), CR at 5
    // Line 1: "b"   (bytes 6..7, UTF-16 len 1), CRLF at 7..9
    // Line 2: "c"   (bytes 9..10), CR at 10
    // Line 3: "d"   (bytes 11..12)
    assert(lines.offset(Position(0usize, 0usize)) == 0usize, "line 0 start wrong")
    assert(lines.offset(Position(0usize, 3usize)) == 5usize, "line 0 end before lone CR wrong")
    assert(lines.offset(Position(0usize, 99usize)) == 5usize, "line 0 overflow crossed lone CR")
    assert(lines.offset(Position(1usize, 0usize)) == 6usize, "line 1 start after lone CR wrong")
    assert(lines.offset(Position(1usize, 1usize)) == 7usize, "line 1 end before CRLF wrong")
    assert(lines.offset(Position(1usize, 99usize)) == 7usize, "line 1 overflow crossed CRLF")
    assert(lines.offset(Position(2usize, 0usize)) == 9usize, "line 2 start after CRLF wrong")
    assert(lines.offset(Position(3usize, 0usize)) == 11usize, "line 3 start after second CR wrong")

    // Mid-CRLF offset (byte 8 = '\n' inside '\r\n') must clamp to line 1 end without counting '\r'
    let mid_crlf = lines.position(8usize)
    assert(mid_crlf.line == 1usize && mid_crlf.character == 1usize, "position inside CRLF counted CR as a character")
    assert(lines.offset(mid_crlf) == 7usize, "clamped CRLF position did not round-trip before CRLF")
    let (lc_line, lc_col) = lines.line_column(8usize)
    assert(lc_line == 2usize && lc_col == 2usize, "line_column inside CRLF counted CR as a column")

    // Round-trip valid line/character positions across CR and CRLF lines
    let p0 = lines.position(5usize)
    assert(p0.line == 0usize && p0.character == 3usize && lines.offset(p0) == 5usize, "CR line end did not round-trip")
    let p1 = lines.position(6usize)
    assert(p1.line == 1usize && p1.character == 0usize && lines.offset(p1) == 6usize, "post-CR line start did not round-trip")
    let p2 = lines.position(9usize)
    assert(p2.line == 2usize && p2.character == 0usize && lines.offset(p2) == 9usize, "post-CRLF line start did not round-trip")

    // Merging lone CR with inserted LF forms a single CRLF break instead of two lines
    var merge_bytes = List<u8>()
    merge_bytes.extend_from_slice("a\rb".as_bytes())
    var merged = line_index(take merge_bytes)
    merged.replace(present(TextRange(Position(1usize, 0usize), Position(1usize, 0usize))), "\n".as_bytes())
    assert(merged.contents() == "a\r\nb".as_bytes(), "inserted LF after CR produced wrong bytes")
    assert(merged.offset(Position(1usize, 0usize)) == 3usize, "merged CRLF split into extra line")
    assert(merged.position(3usize).line == 1usize && merged.position(3usize).character == 0usize, "post-merge position wrong")
}
