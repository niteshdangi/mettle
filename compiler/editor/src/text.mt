import alloc.vec.{ List, with_capacity }
import core.cmp.min

pub copy type Position { pub line: usize; pub character: usize }
pub copy type TextRange { pub start: Position; pub end: Position }
pub type LineIndex { bytes: List<u8>; starts: List<usize> }

pub fn line_index(take bytes: List<u8>): LineIndex {
    var starts = List<usize>()
    starts.push(0usize)
    for i in 0usize..bytes.len() {
        if bytes[i] == b'\n' { starts.push(i + 1) }
    }
    LineIndex(take bytes, take starts)
}

fn sequence_length(lead: u8): usize {
    if lead < 0xc0u8 { 1usize }
    else if lead < 0xe0u8 { 2usize }
    else if lead < 0xf0u8 { 3usize }
    else { 4usize }
}

fn utf16_units(lead: u8): usize { if lead < 0xf0u8 { 1usize } else { 2usize } }

extend LineIndex {
    pub fn contents(): read [u8] from self { self.bytes.as_slice() }

    fn line_end(line: usize): usize {
        var end = if line + 1 < self.starts.len() { self.starts[line + 1] - 1 } else { self.bytes.len() }
        if end > self.starts[line] && self.bytes[end - 1] == b'\r' { end -= 1 }
        end
    }

    fn line_at(offset: usize): usize {
        var low = 0usize
        var high = self.starts.len()
        while low + 1 < high {
            let middle = low + (high - low) / 2
            if self.starts[middle] <= offset { low = middle } else { high = middle }
        }
        low
    }

    pub fn offset(position: Position): usize {
        if position.line >= self.starts.len() { return self.bytes.len() }
        var at = self.starts[position.line]
        let end = self.line_end(position.line)
        var units = 0usize
        while at < end && units < position.character {
            let lead = self.bytes[at]
            units += utf16_units(lead)
            at += min(end - at, sequence_length(lead))
        }
        at
    }

    pub fn position(offset: usize): Position {
        let end = min(offset, self.bytes.len())
        let line = self.line_at(end)
        var at = self.starts[line]
        var units = 0usize
        while at < end {
            let lead = self.bytes[at]
            units += utf16_units(lead)
            at += min(end - at, sequence_length(lead))
        }
        Position(line, units)
    }

    pub fn line_column(offset: usize): (usize, usize) {
        let end = min(offset, self.bytes.len())
        let line = self.line_at(end)
        var column = 1usize
        for at in self.starts[line]..end {
            if (self.bytes[at] & 0xc0u8) != 0x80u8 { column += 1 }
        }
        (line + 1, column)
    }

    pub mut fn replace(range: TextRange?, read replacement: [u8]): Unit {
        var next = with_capacity<u8>(replacement.len())
        if let present(area) = range {
            let start = self.offset(area.start)
            let finish = self.offset(area.end)
            let (begin, end) = if start < finish { (start, finish) } else { (finish, start) }
            next.extend_from_slice(read self.bytes.as_slice()[0usize..begin])
            next.extend_from_slice(replacement)
            next.extend_from_slice(read self.bytes.as_slice()[end..self.bytes.len()])
        } else {
            next.extend_from_slice(replacement)
        }
        let updated = line_index(take next)
        self.bytes = updated.bytes
        self.starts = updated.starts
    }
}

pub parent fn hex_value(byte: u8): u8? {
    if byte >= b'0' && byte <= b'9' { present(byte - b'0') }
    else if byte >= b'a' && byte <= b'f' { present(byte - b'a' + 10u8) }
    else if byte >= b'A' && byte <= b'F' { present(byte - b'A' + 10u8) }
    else { none }
}

pub fn path_from_uri(read uri: [u8]): List<u8> {
    var path = with_capacity<u8>(uri.len())
    if !uri.starts_with("file://".as_bytes()) {
        path.extend_from_slice(uri)
        return path
    }
    var at = 7usize
    while at < uri.len() && uri[at] != b'/' { at += 1 }
    while at < uri.len() {
        let byte = uri[at]
        if byte == b'%' && uri.len() - at >= 3,
            let present(high) = hex_value(uri[at + 1]), let present(low) = hex_value(uri[at + 2]) {
            path.push(high * 16u8 + low)
            at += 3
        } else {
            path.push(byte)
            at += 1
        }
    }
    path
}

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
