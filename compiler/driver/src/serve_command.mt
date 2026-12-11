import alloc.vec.List
import core.text.Text
import std.{ env, io, path, process }
import std.ffi.{ os_str, os_str_from_text }
import std.io.{ BufRead, Writer }
import std.macros.format

type ServeRequest {
    id_raw: List<u8>
    arguments: List<List<u8>>
}

copy enum JsonError { Invalid }

type JsonLineParser<region r> {
    input: read [u8] from r
    at: usize
}

fn hex_nibble(byte: u8): u32? {
    if byte >= b'0' && byte <= b'9' { return present((byte - b'0') as u32) }
    if byte >= b'a' && byte <= b'f' { return present((byte - b'a' + 10u8) as u32) }
    if byte >= b'A' && byte <= b'F' { return present((byte - b'A' + 10u8) as u32) }
    none
}

fn push_utf8(mut out: List<u8>, value: u32): Unit {
    if value < 0x80u32 { out.push(value as u8); return }
    if value < 0x800u32 { out.push(0xc0u8 | ((value >> 6u32) as u8)) }
    else {
        if value < 0x10000u32 { out.push(0xe0u8 | ((value >> 12u32) as u8)) }
        else {
            out.push(0xf0u8 | ((value >> 18u32) as u8))
            out.push(0x80u8 | (((value >> 12u32) & 63u32) as u8))
        }
        out.push(0x80u8 | (((value >> 6u32) & 63u32) as u8))
    }
    out.push(0x80u8 | ((value & 63u32) as u8))
}

extend JsonLineParser {
    fn peek(): u8 {
        if self.at < self.input.len() { self.input[self.at] } else { 0u8 }
    }

    mut fn skip(): Unit {
        while self.at < self.input.len() {
            let b = self.input[self.at]
            if b == b' ' || b == b'\t' || b == b'\r' || b == b'\n' { self.at += 1usize }
            else { break }
        }
    }

    mut fn consume(byte: u8): bool {
        self.skip()
        if self.peek() != byte { return false }
        self.at += 1usize
        true
    }

    mut fn literal(read word: [u8]): bool {
        let remaining = read self.input[self.at..self.input.len()]
        if !remaining.starts_with(word) { return false }
        self.at += word.len()
        true
    }

    mut fn hex4(): u32 throws JsonError {
        if self.input.len() - self.at < 4usize { throw JsonError.Invalid }
        var result = 0u32
        for i in self.at..self.at + 4usize {
            let present(digit) = hex_nibble(self.input[i]) else { throw JsonError.Invalid }
            result = (result << 4u32) + digit
        }
        self.at += 4usize
        result
    }

    mut fn string(): List<u8> throws JsonError {
        if !self.consume(b'"') { throw JsonError.Invalid }
        var out = List<u8>()
        while self.at < self.input.len() {
            let byte = self.peek()
            self.at += 1usize
            if byte == b'"' { return out }
            if byte < 32u8 { throw JsonError.Invalid }
            if byte != b'\\' { out.push(byte); continue }
            if self.at == self.input.len() { throw JsonError.Invalid }
            let escape = self.peek()
            self.at += 1usize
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
                            value = 0x10000u32 + ((value - 0xd800u32) << 10u32) + unit - 0xdc00u32
                        } else {
                            self.at = saved
                            value = 0xfffdu32
                        }
                    } else if value >= 0xdc00u32 && value < 0xe000u32 {
                        value = 0xfffdu32
                    }
                    push_utf8(mut out, value)
                },
                _ => throw JsonError.Invalid
            }
        }
        throw JsonError.Invalid
    }

    mut fn skip_number(): Unit throws JsonError {
        if self.peek() == b'-' { self.at += 1usize }
        if self.peek() == b'0' { self.at += 1usize }
        else {
            let begin = self.at
            while self.peek() >= b'0' && self.peek() <= b'9' { self.at += 1usize }
            if self.at == begin { throw JsonError.Invalid }
        }
        if self.peek() == b'.' {
            self.at += 1usize
            let begin = self.at
            while self.peek() >= b'0' && self.peek() <= b'9' { self.at += 1usize }
            if self.at == begin { throw JsonError.Invalid }
        }
        if self.peek() == b'e' || self.peek() == b'E' {
            self.at += 1usize
            if self.peek() == b'+' || self.peek() == b'-' { self.at += 1usize }
            let begin = self.at
            while self.peek() >= b'0' && self.peek() <= b'9' { self.at += 1usize }
            if self.at == begin { throw JsonError.Invalid }
        }
    }

    mut fn skip_value(depth: usize): Unit throws JsonError {
        if depth > 64usize { throw JsonError.Invalid }
        self.skip()
        let lead = self.peek()
        if lead == b'{' || lead == b'[' {
            let object = lead == b'{'
            let close = if object { b'}' } else { b']' }
            self.at += 1usize
            if !self.consume(close) {
                loop {
                    if object {
                        let _ = try self.string()
                        if !self.consume(b':') { throw JsonError.Invalid }
                    }
                    try self.skip_value(depth + 1usize)
                    if !self.consume(b',') { break }
                }
                if !self.consume(close) { throw JsonError.Invalid }
            }
        } else if lead == b'"' {
            let _ = try self.string()
        } else if self.literal("true".as_bytes()) || self.literal("false".as_bytes()) || self.literal("null".as_bytes()) {
        } else {
            try self.skip_number()
        }
    }

    mut fn string_array(): List<List<u8>> throws JsonError {
        if !self.consume(b'[') { throw JsonError.Invalid }
        var items = List<List<u8>>()
        if !self.consume(b']') {
            loop {
                items.push(try self.string())
                if !self.consume(b',') { break }
            }
            if !self.consume(b']') { throw JsonError.Invalid }
        }
        items
    }
}

fn parse_serve_request(read bytes: [u8]): ServeRequest throws JsonError {
    var parser = JsonLineParser(read bytes, 0usize)
    if !parser.consume(b'{') { throw JsonError.Invalid }
    var id_raw: List<u8>? = none
    var arguments: List<List<u8>>? = none
    if !parser.consume(b'}') {
        loop {
            let key = try parser.string()
            if !parser.consume(b':') { throw JsonError.Invalid }
            if key.as_slice() == "id".as_bytes() {
                parser.skip()
                let start = parser.at
                try parser.skip_value(0usize)
                id_raw = present(bytes[start..parser.at].to_vec())
            } else if key.as_slice() == "arguments".as_bytes() {
                arguments = present(try parser.string_array())
            } else {
                try parser.skip_value(0usize)
            }
            if !parser.consume(b',') { break }
        }
        if !parser.consume(b'}') { throw JsonError.Invalid }
    }
    parser.skip()
    if parser.at != bytes.len() { throw JsonError.Invalid }
    let resolved_id = match take id_raw {
        present(raw) => take raw,
        none => "null".as_bytes().to_vec()
    }
    let present(args) = take arguments else {
        return ServeRequest(take resolved_id, List<List<u8>>())
    }
    ServeRequest(take resolved_id, take args)
}

// Escapes into a buffer: the native compiler mistypes `write_json_text` called
// through this function's `Writer` parameter.
fn json_escaped(read bytes: [u8]): List<u8> {
    let hex = b"0123456789abcdef"
    var out = List<u8>()
    for byte in bytes {
        if byte == b'"' || byte == b'\\' { out.push(b'\\'); out.push(byte) }
        else if byte == b'\n' { out.push(b'\\'); out.push(b'n') }
        else if byte == b'\r' { out.push(b'\\'); out.push(b'r') }
        else if byte == b'\t' { out.push(b'\\'); out.push(b't') }
        else if byte < 32u8 {
            out.extend_from_slice([b'\\', b'u', b'0', b'0', hex[(byte >> 4u8) as usize], hex[(byte & 15u8) as usize]])
        } else { out.push(byte) }
    }
    out
}

fn write_serve_response(mut out: Writer, read id_raw: [u8], status: i32,
    read stdout_bytes: [u8], read stderr_bytes: [u8]): Unit throws io.Error {
    try out.write("{\"id\":")
    try out.write_all(id_raw)
    try out.write(f",\"status\":{status},\"stdout\":\"")
    let escaped_stdout = json_escaped(stdout_bytes)
    try out.write_all(escaped_stdout.as_slice())
    try out.write("\",\"stderr\":\"")
    let escaped_stderr = json_escaped(stderr_bytes)
    try out.write_all(escaped_stderr.as_slice())
    try out.write("\",\"queryHits\":0,\"functionQueryHits\":0,\"instanceQueryHits\":0}\n")
}

fn valid_serve_command(read command: [u8]): bool {
    read command == "check".as_bytes() || read command == "build".as_bytes() ||
        read command == "fmt".as_bytes() || read command == "lint".as_bytes()
}

fn execute_serve_request(read request: ServeRequest, read executable: path.Path): (i32, List<u8>, List<u8>) {
    if request.arguments.is_empty() {
        return (2, List<u8>(), "mettle: error[request]: expected a nonempty arguments array\n".as_bytes().to_vec())
    }
    for arg in request.arguments.as_slice() {
        for b in arg.as_slice() {
            if b == 0u8 {
                return (2, List<u8>(), "mettle: error[request]: arguments must be strings without NUL\n".as_bytes().to_vec())
            }
        }
    }
    if !valid_serve_command(request.arguments[0usize].as_slice()) {
        return (2, List<u8>(), "mettle: error[request]: resident requests support check, build, fmt and lint\n".as_bytes().to_vec())
    }
    var command = process.command(executable.as_os_str())
    for arg in request.arguments.as_slice() {
        command.arg(os_str(arg.as_slice()))
    }
    match take capture command.output() {
        success(out) => {
            let code = if let present(sig) = out.status.signal() { 128 + sig }
                else { out.status.code().or(1) }
            (code, take out.stdout, take out.stderr)
        },
        failure(error) => {
            let reason = error.message()
            let msg = format(f"mettle: error[internal]: {reason}\n")
            (1, List<u8>(), msg.as_bytes().to_vec())
        }
    }
}

pub parent fn run_serve(read args: env.ArgsOs): i32 throws io.Error {
    if args.len() == 3usize && args[2usize].as_os_str().same(os_str_from_text("--stop")) {
        return 0
    }
    if args.len() != 2usize {
        io.eprint("usage: mettle-selfhost serve [--stop]\n")
        return 2
    }
    let executable = try env.current_exe()
    var input = io.buf_reader(io.stdin().lock())
    var output = io.buf_writer(io.stdout().lock())
    var line = List<u8>()
    // Read with `read_until`: the native compiler does not yet lower `read_bytes_line_into`.
    loop {
        line.clear()
        if try input.read_until(10u8, mut line) == 0usize { break }
        let raw = line.as_slice()
        var end = raw.len()
        while end > 0usize && (raw[end - 1usize] == b'\n' || raw[end - 1usize] == b'\r') {
            end -= 1usize
        }
        let trimmed = read raw[0usize..end]
        match take capture parse_serve_request(trimmed) {
            success(request) => {
                if request.arguments.is_empty() {
                    try write_serve_response(mut output, request.id_raw.as_slice(), 2,
                        b"", "mettle: error[request]: expected a nonempty arguments array\n".as_bytes())
                } else {
                    let (status, out_bytes, err_bytes) = execute_serve_request(request, executable.as_path())
                    try write_serve_response(mut output, request.id_raw.as_slice(), status,
                        out_bytes.as_slice(), err_bytes.as_slice())
                }
            },
            failure(_) => {
                try write_serve_response(mut output, "null".as_bytes(), 2,
                    b"", "mettle: error[request]: expected one JSON object per line\n".as_bytes())
            }
        }
        try output.flush()
    }
    0
}
