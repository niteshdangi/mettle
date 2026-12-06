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
    assert(path_from_uri("file://server/a%20b%2emt%GG".as_bytes()).as_slice() == "/a b.mt%GG".as_bytes(),
        "lost a path byte or retained the authority")
    assert(path_from_uri("untitled:hello%20world".as_bytes()).as_slice() == "untitled:hello%20world".as_bytes(),
        "decoded a non-file URI")
}
