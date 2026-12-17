import alloc.vec.List
import super.text.hex_value

pub parent copy enum JsonKind { Null, Boolean, String, Number, Array, Object }
pub parent copy type JsonNode {
    pub kind: JsonKind
    pub start: usize
    pub end: usize
    pub first_child: usize?
    pub next: usize?
    pub key: usize?
}
pub parent type Json { pub nodes: List<JsonNode>; pub strings: List<List<u8>>; pub root: usize }
pub parent copy enum JsonError { Invalid }

type Parser<region r> { input: read [u8] from r; at: usize; nodes: List<JsonNode>; strings: List<List<u8>> }

fn is_digit(byte: u8): bool { byte >= b'0' && byte <= b'9' }

fn utf8(mut out: List<u8>, value: u32): Unit {
    if value < 0x80u32 { out.push(value as u8); return }
    if value < 0x800u32 { out.push(0xc0u8 | ((value >> 6) as u8)) }
    else {
        if value < 0x10000u32 { out.push(0xe0u8 | ((value >> 12) as u8)) }
        else {
            out.push(0xf0u8 | ((value >> 18) as u8))
            out.push(0x80u8 | (((value >> 12) & 63u32) as u8))
        }
        out.push(0x80u8 | (((value >> 6) & 63u32) as u8))
    }
    out.push(0x80u8 | ((value & 63u32) as u8))
}

extend Parser {
    fn peek(): u8 { if self.at < self.input.len() { self.input[self.at] } else { 0u8 } }

    mut fn skip(): Unit {
        while " \t\r\n".as_bytes().contains(self.peek()) { self.at += 1 }
    }

    mut fn consume(byte: u8): bool {
        self.skip()
        if self.peek() != byte { return false }
        self.at += 1
        true
    }

    mut fn literal(read word: [u8]): bool {
        let remaining = read self.input[self.at..self.input.len()]
        if !remaining.starts_with(word) { return false }
        self.at += word.len()
        true
    }

    mut fn hex4(): u32 throws JsonError {
        if self.input.len() - self.at < 4 { throw JsonError.Invalid }
        var result = 0u32
        for i in self.at..self.at + 4 {
            let present(digit) = hex_value(self.input[i]) else { throw JsonError.Invalid }
            result = (result << 4) + digit as u32
        }
        self.at += 4
        result
    }

    mut fn string(): usize throws JsonError {
        if !self.consume(b'"') { throw JsonError.Invalid }
        var out = List<u8>()
        while self.at < self.input.len() {
            let byte = self.peek()
            self.at += 1
            if byte == b'"' {
                let i = self.strings.len()
                self.strings.push(take out)
                return i
            }
            if byte < 32u8 { throw JsonError.Invalid }
            if byte != b'\\' { out.push(byte); continue }
            if self.at == self.input.len() { throw JsonError.Invalid }
            let escape = self.peek()
            self.at += 1
            match escape {
                b'"' | b'\\' | b'/' => out.push(escape),
                b'b' => out.push(8u8),
                b'f' => out.push(12u8),
                b'n' => out.push(b'\n'),
                b'r' => out.push(b'\r'),
                b't' => out.push(b'\t'),
                b'u' => {
                    var value = try self.hex4()
                    if value >= 0xd800u32 && value < 0xdc00u32 {
                        let saved = self.at
                        let low = if self.literal("\\u".as_bytes()) {
                            match capture self.hex4() { success(unit) => present(unit), failure(_) => none }
                        } else { none }
                        if let present(unit) = low, unit >= 0xdc00u32 && unit < 0xe000u32 {
                            value = 0x10000u32 + ((value - 0xd800u32) << 10) + unit - 0xdc00u32
                        } else {
                            self.at = saved
                            value = 0xfffdu32
                        }
                    } else if value >= 0xdc00u32 && value < 0xe000u32 { value = 0xfffdu32 }
                    utf8(mut out, value)
                },
                _ => throw JsonError.Invalid
            }
        }
        throw JsonError.Invalid
    }

    mut fn digits(): bool {
        let begin = self.at
        while is_digit(self.peek()) { self.at += 1 }
        self.at != begin
    }

    mut fn number(): Unit throws JsonError {
        if self.peek() == b'-' { self.at += 1 }
        if self.peek() == b'0' { self.at += 1 }
        else if !self.digits() { throw JsonError.Invalid }
        if self.peek() == b'.' {
            self.at += 1
            if !self.digits() { throw JsonError.Invalid }
        }
        if self.peek() == b'e' || self.peek() == b'E' {
            self.at += 1
            if self.peek() == b'+' || self.peek() == b'-' { self.at += 1 }
            if !self.digits() { throw JsonError.Invalid }
        }
    }

    mut fn value(depth: usize, key: usize?): usize throws JsonError {
        if depth > 256 { throw JsonError.Invalid }
        self.skip()
        let start = self.at
        let lead = self.peek()
        var first: usize? = none
        var kind = JsonKind.Null
        if lead == b'{' || lead == b'[' {
            let object = lead == b'{'
            kind = if object { JsonKind.Object } else { JsonKind.Array }
            let close = if object { b'}' } else { b']' }
            self.at += 1
            if !self.consume(close) {
                var previous: usize? = none
                loop {
                    var field: usize? = none
                    if object {
                        field = present(try self.string())
                        if !self.consume(b':') { throw JsonError.Invalid }
                    }
                    let child = try self.value(depth + 1, field)
                    if let present(last) = previous { self.nodes[last].next = present(child) }
                    else { first = present(child) }
                    previous = present(child)
                    if !self.consume(b',') { break }
                }
                if !self.consume(close) { throw JsonError.Invalid }
            }
        } else if lead == b'"' {
            kind = JsonKind.String
            first = present(try self.string())
        } else if self.literal("true".as_bytes()) || self.literal("false".as_bytes()) {
            kind = JsonKind.Boolean
        } else if !self.literal("null".as_bytes()) {
            kind = JsonKind.Number
            try self.number()
        }
        let id = self.nodes.len()
        self.nodes.push(JsonNode(kind, start, self.at, first, none, key))
        id
    }
}

pub parent fn parse_json<region r>(read bytes: [u8] from r): Json throws JsonError {
    var parser = Parser(read bytes, 0usize, List<JsonNode>(), List<List<u8>>())
    let root = try parser.value(0usize, none)
    parser.skip()
    if parser.at != bytes.len() { throw JsonError.Invalid }
    Json(take parser.nodes, take parser.strings, root)
}

extend Json {
    pub parent fn member(object: usize?, read name: [u8]): usize? {
        let present(owner) = object else { return none }
        let node = self.nodes[owner]
        if (node.kind as u32) != (JsonKind.Object as u32) { return none }
        var next = node.first_child
        while let present(i) = next {
            let child = self.nodes[i]
            if let present(key) = child.key, self.strings[key].as_slice() == name { return present(i) }
            next = child.next
        }
        none
    }

    pub parent fn string(id: usize?): (read [u8] from self)? {
        let present(i) = id else { return none }
        let node = self.nodes[i]
        if (node.kind as u32) != (JsonKind.String as u32) { return none }
        present(self.strings[node.first_child.or_panic()].as_slice())
    }
}
