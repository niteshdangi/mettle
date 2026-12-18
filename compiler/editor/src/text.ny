import alloc.vec.{ List, with_capacity }
import core.cmp.min

pub copy type Position { pub line: usize; pub character: usize }
pub copy type TextRange { pub start: Position; pub end: Position }
pub type LineIndex { bytes: List<u8>; starts: List<usize> }

pub parent fn build_starts(read bytes: [u8]): List<usize> {
    var starts = List<usize>()
    starts.push(0usize)
    var i = 0usize
    while i < bytes.len() {
        if bytes[i] == b'\r' {
            if i + 1 < bytes.len() && bytes[i + 1] == b'\n' {
                i += 2
            } else {
                i += 1
            }
            let pos = i
            starts.push(pos)
        } else if bytes[i] == b'\n' {
            i += 1
            let pos = i
            starts.push(pos)
        } else {
            i += 1
        }
    }
    starts
}

pub fn line_index(take bytes: List<u8>): LineIndex {
    let starts = build_starts(bytes.as_slice())
    LineIndex(take bytes, take starts)
}

fn sequence_length(lead: u8): usize {
    if lead < 0xc0u8 { 1usize }
    else if lead < 0xe0u8 { 2usize }
    else if lead < 0xf0u8 { 3usize }
    else { 4usize }
}

fn utf16_units(lead: u8): usize { if lead < 0xf0u8 { 1usize } else { 2usize } }

pub parent fn line_number(read starts: [usize], offset: usize): usize {
    var low = 0usize
    var high = starts.len()
    while low + 1 < high {
        let middle = low + (high - low) / 2
        if starts[middle] <= offset { low = middle } else { high = middle }
    }
    low
}

extend LineIndex {
    pub fn contents(): read [u8] from self { self.bytes.as_slice() }

    fn line_end(line: usize): usize {
        if line + 1 >= self.starts.len() { return self.bytes.len() }
        var end = self.starts[line + 1]
        if end > self.starts[line] && self.bytes[end - 1] == b'\n' { end -= 1 }
        if end > self.starts[line] && self.bytes[end - 1] == b'\r' { end -= 1 }
        end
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
        let clamped = min(offset, self.bytes.len())
        let line = line_number(self.starts.as_slice(), clamped)
        let end = min(clamped, self.line_end(line))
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
        let clamped = min(offset, self.bytes.len())
        let line = line_number(self.starts.as_slice(), clamped)
        let end = min(clamped, self.line_end(line))
        var column = 1usize
        for at in self.starts[line]..end {
            if (self.bytes[at] & 0xc0u8) != 0x80u8 { column += 1 }
        }
        (line + 1, column)
    }

    pub mut fn replace(range: TextRange?, read replacement: [u8]): Unit {
        if let present(area) = range {
            let start = self.offset(area.start)
            let finish = self.offset(area.end)
            let (begin, end) = if start < finish { (start, finish) } else { (finish, start) }
            let old_len = self.bytes.len()
            var next = with_capacity<u8>(begin + replacement.len() + (old_len - end))
            next.extend_from_slice(read self.bytes.as_slice()[0usize..begin])
            next.extend_from_slice(replacement)
            next.extend_from_slice(read self.bytes.as_slice()[end..old_len])
            let next_starts = build_starts(next.as_slice())
            self.bytes = take next
            self.starts = take next_starts
            return
        }
        var next = with_capacity<u8>(replacement.len())
        next.extend_from_slice(replacement)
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
