import alloc.hash_map.Map
import alloc.string.{ String, from_text }
import alloc.vec.List
import core.text.Text
import std.{ env, io, path, process }
import std.ffi.{ os_str, os_str_from_text }
import std.io.{ BufRead, Writer }
import std.macros.format
import mettle_packages.{ ResolveOptions, resolve_with }
import mettle_pipeline.{ CompileError, LoweringError, QueryCache, check_modules_with_detail, check_modules_with_queries }
import super.{ default_library_dir, format_compile_error, is_supported_target, package_input }
import super.sources.{ load_graph, load_single_graph }

type ServeRequest {
    id_raw: List<u8>
    arguments: List<List<u8>>
    stop: bool
}

type ResidentState {
    queries: QueryCache
}

extend ResidentState {
    static fn new(): ResidentState {
        ResidentState(QueryCache.new())
    }
}

fn fnv1a_bytes(seed: u64, read bytes: [u8]): u64 {
    var hash = seed
    for b in bytes {
        hash = (hash ^ (b as u64)).wrapping_mul(1099511628211u64)
    }
    hash
}

fn fnv1a_u64(seed: u64, value: u64): u64 {
    var hash = seed
    var shift = 0u32
    while shift < 64u32 {
        hash = (hash ^ ((value >> shift) & 255u64)).wrapping_mul(1099511628211u64)
        shift += 8u32
    }
    hash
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
    var stop = false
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
            } else if key.as_slice() == "stop".as_bytes() {
                parser.skip()
                if parser.literal("true".as_bytes()) { stop = true }
                else if parser.literal("false".as_bytes()) { stop = false }
                else { throw JsonError.Invalid }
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
    if stop {
        return ServeRequest(take resolved_id, List<List<u8>>(), true)
    }
    let present(args) = take arguments else {
        throw JsonError.Invalid
    }
    ServeRequest(take resolved_id, take args, false)
}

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
    read stdout_bytes: [u8], read stderr_bytes: [u8],
    query_hits: usize = 0usize, function_hits: usize = 0usize, instance_hits: usize = 0usize): Unit throws io.Error {
    try out.write("{\"id\":")
    try out.write_all(id_raw)
    try out.write(f",\"status\":{status},\"stdout\":\"")
    let escaped_stdout = json_escaped(stdout_bytes)
    try out.write_all(escaped_stdout.as_slice())
    try out.write("\",\"stderr\":\"")
    let escaped_stderr = json_escaped(stderr_bytes)
    try out.write_all(escaped_stderr.as_slice())
    try out.write(f"\",\"queryHits\":{query_hits},\"functionQueryHits\":{function_hits},\"instanceQueryHits\":{instance_hits}}}\n")
}

fn valid_serve_command(read command: [u8]): bool {
    read command == "check".as_bytes() || read command == "build".as_bytes() ||
        read command == "fmt".as_bytes() || read command == "lint".as_bytes()
}

fn try_resident_check(read args: [List<u8>], mut state: ResidentState): (i32, List<u8>, List<u8>, usize, usize, usize)? {
    if args.len() < 2usize || args[0usize].as_slice() != "check".as_bytes() { return none }
    var source_idx: usize? = none
    var library_idx: usize? = none
    var debug_opt: bool? = none
    var target_selected = false
    var entry_idx: usize? = none
    var no_cache = false
    var options = ResolveOptions()
    var index = 1usize
    while index < args.len() {
        let arg = args[index].as_slice()
        if arg == "--library-dir".as_bytes() {
            index += 1usize
            if index >= args.len() || library_idx.is_present() { return none }
            let val = args[index].as_slice()
            if !val.is_empty() && val[0usize] == b'-' { return none }
            library_idx = present(index)
        } else if arg == "--target".as_bytes() {
            index += 1usize
            if index >= args.len() || target_selected { return none }
            if !is_supported_target(os_str(args[index].as_slice())) { return none }
            target_selected = true
        } else if arg == "--profile".as_bytes() {
            index += 1usize
            if index >= args.len() || debug_opt.is_present() { return none }
            let prof = args[index].as_slice()
            if prof == "debug".as_bytes() { debug_opt = present(true) }
            else if prof == "release".as_bytes() { debug_opt = present(false) }
            else { return none }
        } else if arg == "--entry".as_bytes() {
            index += 1usize
            if index >= args.len() || entry_idx.is_present() { return none }
            let raw_entry = args[index].as_slice()
            if raw_entry.is_empty() || raw_entry[0usize] == b'-' { return none }
            entry_idx = present(index)
        } else if arg == "--features".as_bytes() {
            index += 1usize
            if index >= args.len() { return none }
            let raw = args[index].as_slice()
            if !raw.is_empty() && raw[0usize] == b'-' { return none }
            var start = 0usize
            while start <= raw.len() {
                var end = start
                while end < raw.len() && raw[end] != b',' { end += 1usize }
                if end > start {
                    match os_str(raw.split_at(end).0.split_at(start).1).to_str() {
                        present(text) => options.features.push(from_text(text)),
                        none => { return none }
                    }
                }
                if end == raw.len() { break }
                start = end + 1usize
            }
        } else if arg == "--locked".as_bytes() {
            options.locked = true
        } else if arg == "--offline".as_bytes() {
            options.offline = true
        } else if arg == "--frozen".as_bytes() {
            options.locked = true
            options.offline = true
        } else if arg == "--no-default-features".as_bytes() {
            options.default_features = false
        } else if arg == "--standalone".as_bytes() {
            // Standalone flag is accepted by CLI check as a no-op option.
        } else if arg == "--no-cache".as_bytes() {
            no_cache = true
        } else if !arg.is_empty() && arg[0usize] == b'-' {
            return none
        } else if source_idx.is_none() {
            source_idx = present(index)
        } else {
            return none
        }
        index += 1usize
    }
    let present(src_i) = source_idx else { return none }
    let source_path = path.path_buf_from_bytes(args[src_i].as_slice())
    let debug_assertions = debug_opt.or(true)
    let entry_text = if let present(ei) = entry_idx {
        match os_str(args[ei].as_slice()).to_str() {
            present(t) => t,
            none => { return none }
        }
    } else { "main" }
    let default_lib = default_library_dir()
    let lib_buf = if let present(li) = library_idx { path.path_buf_from_bytes(args[li].as_slice()) }
        else { default_lib.to_path_buf() }
    let loaded = if package_input(source_path.as_path()) {
        let directory = if source_path.as_path().is_dir() { source_path.to_path_buf() }
            else if let present(parent) = source_path.as_path().parent() {
                if parent.as_os_str().is_empty() { path.path_buf_from_text(".") } else { parent.to_path_buf() }
            } else { path.path_buf_from_text(".") }
        let graph = match take capture resolve_with(directory.as_path(), entry_text, options) {
            success(g) => take g,
            failure(_) => { return none }
        }
        match take capture load_graph(graph, lib_buf.as_path(), debug_assertions, false, true) {
            success(present(found)) => take found,
            _ => { return none }
        }
    } else {
        if entry_idx.is_present() || options.locked || options.offline || !options.default_features { return none }
        match take capture load_single_graph(source_path.as_path(), options.features, lib_buf.as_path(), debug_assertions, false, true) {
            success(present(found)) => take found,
            _ => { return none }
        }
    }
    var config_digest = 14695981039346656037u64
    config_digest = fnv1a_u64(config_digest, if debug_assertions { 1u64 } else { 0u64 })
    config_digest = fnv1a_u64(config_digest, if loaded.executable { 1u64 } else { 0u64 })
    config_digest = fnv1a_bytes(config_digest, entry_text.as_bytes())
    config_digest = fnv1a_u64(config_digest, loaded.root_assemblies.len() as u64)
    for asm_id in loaded.root_assemblies.as_slice() {
        config_digest = fnv1a_u64(config_digest, asm_id as u64)
    }
    config_digest = fnv1a_u64(config_digest, loaded.package_features.len() as u64)
    for pfi in 0usize..loaded.package_features.len() {
        let feats = read loaded.package_features[pfi]
        config_digest = fnv1a_u64(config_digest, feats.len() as u64)
        for feat in feats.as_slice() {
            config_digest = fnv1a_bytes(config_digest, feat.as_bytes())
            config_digest = fnv1a_u64(config_digest, 255u64)
        }
        config_digest = fnv1a_u64(config_digest, 254u64)
    }
    config_digest = fnv1a_u64(config_digest, loaded.paths.len() as u64)
    for pi in 0usize..loaded.paths.len() {
        config_digest = fnv1a_bytes(config_digest, loaded.paths[pi].source.as_os_str().as_bytes())
        config_digest = fnv1a_u64(config_digest, 253u64)
    }
    var detail = from_text("")
    if no_cache {
        return match capture check_modules_with_detail(loaded.sources, loaded.mounts,
            loaded.executable, mut detail, loaded.libraries) {
            success(_) => present((0, List<u8>(), List<u8>(), 0usize, 0usize, 0usize)),
            failure(error) => match take capture format_compile_error(loaded, error, detail.as_text()) {
                success(err_bytes) => present((1, List<u8>(), take err_bytes, 0usize, 0usize, 0usize)),
                failure(_) => none
            }
        }
    }
    match capture check_modules_with_queries(loaded.sources, loaded.mounts,
        loaded.executable, mut detail, loaded.libraries, config_digest, mut state.queries) {
        success(stats) => present((0, List<u8>(), List<u8>(), stats.library_import_hits, stats.function_hits, stats.instance_hits)),
        failure(error) => {
            let is_remap_miss = match error {
                CompileError.Lower(LoweringError.BorrowGap(sp)) => sp.source == 0u32 && sp.begin == 0u32 && sp.end == 0u32,
                _ => false
            }
            if is_remap_miss {
                // Reset poisoned query cache and rebuild in-process so subsequent checks benefit.
                state.queries = QueryCache.new()
                var retry_detail = from_text("")
                return match capture check_modules_with_queries(loaded.sources, loaded.mounts,
                    loaded.executable, mut retry_detail, loaded.libraries, config_digest, mut state.queries) {
                    success(stats) => present((0, List<u8>(), List<u8>(), stats.library_import_hits, stats.function_hits, stats.instance_hits)),
                    failure(retry_err) => match take capture format_compile_error(loaded, retry_err, retry_detail.as_text()) {
                        success(err_bytes) => present((1, List<u8>(), take err_bytes, 0usize, 0usize, 0usize)),
                        failure(_) => none
                    }
                }
            }
            match take capture format_compile_error(loaded, error, detail.as_text()) {
                success(err_bytes) => present((1, List<u8>(), take err_bytes, 0usize, 0usize, 0usize)),
                failure(_) => none
            }
        }
    }
}

fn execute_serve_request(read request: ServeRequest, read executable: path.Path,
    mut state: ResidentState): (i32, List<u8>, List<u8>, usize, usize, usize) {
    if request.arguments.is_empty() {
        return (2, List<u8>(), "mettle: error[request]: expected a nonempty arguments array\n".as_bytes().to_vec(), 0usize, 0usize, 0usize)
    }
    for arg in request.arguments.as_slice() {
        for b in arg.as_slice() {
            if b == 0u8 {
                return (2, List<u8>(), "mettle: error[request]: arguments must be strings without NUL\n".as_bytes().to_vec(), 0usize, 0usize, 0usize)
            }
        }
    }
    if !valid_serve_command(request.arguments[0usize].as_slice()) {
        return (2, List<u8>(), "mettle: error[request]: resident requests support check, build, fmt and lint\n".as_bytes().to_vec(), 0usize, 0usize, 0usize)
    }
    match take try_resident_check(request.arguments.as_slice(), mut state) {
        present(in_proc) => { return take in_proc },
        none => {}
    }
    var command = process.command(executable.as_os_str())
    for arg in request.arguments.as_slice() {
        command.arg(os_str(arg.as_slice()))
    }
    match take capture command.output() {
        success(out) => {
            let code = if let present(sig) = out.status.signal() { 128 + sig }
                else { out.status.code().or(1) }
            (code, take out.stdout, take out.stderr, 0usize, 0usize, 0usize)
        },
        failure(error) => {
            let reason = error.message()
            let msg = format(f"mettle: error[internal]: {reason}\n")
            (1, List<u8>(), msg.as_bytes().to_vec(), 0usize, 0usize, 0usize)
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
    var state = ResidentState.new()
    var input = io.buf_reader(io.stdin().lock())
    var output = io.buf_writer(io.stdout().lock())
    var line = List<u8>()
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
                if request.stop {
                    try write_serve_response(mut output, request.id_raw.as_slice(), 0, b"", b"")
                    try output.flush()
                    break
                } else if request.arguments.is_empty() {
                    try write_serve_response(mut output, request.id_raw.as_slice(), 2,
                        b"", "mettle: error[request]: expected a nonempty arguments array\n".as_bytes())
                } else {
                    let (status, out_bytes, err_bytes, q_hits, f_hits, i_hits) =
                        execute_serve_request(request, executable.as_path(), mut state)
                    try write_serve_response(mut output, request.id_raw.as_slice(), status,
                        out_bytes.as_slice(), err_bytes.as_slice(), q_hits, f_hits, i_hits)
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
