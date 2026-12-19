import alloc.string.{ String, from_text }
import alloc.vec.List
import core.text.Text
import nylon_backend_llvm.target_triple
import nylon_packages.{ PackageGraph, ResolvedPackage }
import nylon_syntax.Kind
import std.{ fs, io, process, sys }
import std.ffi.os_str_from_text
import std.macros.format
import std.path.{ Path, PathBuf }

module tests;

pub parent type HostDependency { pub parent name: String; pub parent module_name: String }

pub parent type HostTool {
    pub parent package: usize
    pub parent name: String
    pub parent package_name: String
    pub parent version: String
    pub parent identity: String
    pub parent directory: PathBuf
    pub parent source: PathBuf
    pub parent binary: PathBuf
    pub parent work: PathBuf
    pub parent out: PathBuf
    pub parent features: List<String>
    pub parent dependencies: List<HostDependency>
    pub parent host: bool
    pub parent target: String
}

pub parent type HostPlan { pub parent scripts: List<HostTool>; pub parent macros: List<HostTool> }

pub parent type HostModule { pub parent name: String; pub parent source: PathBuf }
pub parent type HostResult {
    pub parent modules: List<HostModule>
    pub parent features: List<String>
    pub parent libraries: List<String>
}

extend HostTool {
    pub parent fn feature_list(): String {
        var joined = from_text("")
        for feature in self.features.as_slice() {
            if !joined.is_empty() { joined.push(',') }
            joined.push_str(feature.as_text())
        }
        joined
    }
}

fn host_tool_for(read package: ResolvedPackage, owner: usize, take name: String, take source: PathBuf,
    is_macro: bool, take dependencies: List<HostDependency>, read target: Text = target_triple()): HostTool {
    let directory = package.directory.to_path_buf()
    let host_target = target_triple()
    let selected = if package.is_host || is_macro { from_text(host_target) } else { from_text(target) }
    let base = directory.join("build").join("nylon")
    let work = if is_macro || !package.is_host && selected.as_text().as_bytes() == host_target.as_bytes() { base }
        else if package.is_host { base.join("host") }
        else { base.join("targets").join(selected.as_text()) }
    let binary = if is_macro { work.join("macros").join(name.as_text()) } else { work.join("build-script") }
    let out = work.join("out")
    var features = List<String>()
    for feature in package.features.as_slice() { features.push(from_text(feature.as_text())) }
    HostTool(owner, take name, from_text(package.name.as_text()), from_text(package.version.as_text()),
        from_text(package.identity.as_text()), take directory, take source, take binary, take work, take out,
        take features, take dependencies, package.is_host, take selected)
}

fn host_dependency(read name: Text, host: bool, read package: ResolvedPackage): HostDependency? {
    if !host || !package.is_host || !package.is_library { return none }
    var dependency_alias = from_text("")
    for byte in name.as_bytes() {
        dependency_alias.push(if byte == b'-' { '_' } else { core.char.from_u32(byte as u32).or_panic() })
    }
    present(HostDependency(take dependency_alias, package.module_root()))
}

fn host_tool(read graph: PackageGraph, owner: usize, take name: String, take source: PathBuf,
    is_macro: bool, read target: Text): HostTool {
    let package = read graph.packages[owner]
    var dependencies = List<HostDependency>()
    for edge in package.dependencies.as_slice() {
        let dependency = read graph.packages[edge.package]
        let mounted = host_dependency(edge.name.as_text(), edge.is_host, dependency)
        if mounted.is_present() {
            dependencies.push(mounted.or_panic())
        }
    }
    host_tool_for(package, owner, take name, take source, is_macro, take dependencies, target)
}

// Constructs host-side paths and the host-only dependency surface, in graph order.
// It does not create directories, compile programs or invoke external tools.
pub parent fn plan_host_tools(read graph: PackageGraph, read target: Text = target_triple()): HostPlan {
    var scripts = List<HostTool>()
    for script in graph.build_scripts.as_slice() {
        scripts.push(host_tool(graph, script.package, from_text("build-script"), script.source.to_path_buf(), false, target))
    }
    var macros = List<HostTool>()
    for item in graph.macros.as_slice() {
        macros.push(host_tool(graph, item.package, from_text(item.name.as_text()), item.source.to_path_buf(), true, target))
    }
    HostPlan(take scripts, take macros)
}

pub parent type Observations {
    pub parent files: List<String>
    pub parent variables: List<String>
    pub parent reproducible: bool
}

pub parent type GeneratedModule { pub parent name: String; pub parent file: String }

pub parent type ScriptDeclarations {
    pub parent observations: Observations
    pub parent modules: List<GeneratedModule>
    pub parent features: List<String>
    pub parent libraries: List<String>
}

pub parent type MacroResponse {
    pub parent observations: Observations
    pub parent text: String
    pub parent errors: List<String>
}

fn observations(): Observations { Observations(List<String>(), List<String>(), false) }

fn lower(byte: u8): bool { byte >= b'a' && byte <= b'z' }
fn upper(byte: u8): bool { byte >= b'A' && byte <= b'Z' }
fn digit(byte: u8): bool { byte >= b'0' && byte <= b'9' }

fn identifier(read name: Text): bool {
    if name.is_empty() || !lower(name.as_bytes()[0]) { return false }
    for byte in name.as_bytes() {
        if !lower(byte) && !digit(byte) && byte != b'_' { return false }
    }
    true
}

fn feature_name(read name: Text): bool {
    if name.is_empty() || !lower(name.as_bytes()[0]) { return false }
    for byte in name.as_bytes() {
        if !lower(byte) && !digit(byte) && byte != b'_' && byte != b'-' { return false }
    }
    true
}

fn library_name(read name: Text): bool {
    if name.is_empty() || name.as_bytes()[0] == b'-' { return false }
    for byte in name.as_bytes() {
        if !lower(byte) && !upper(byte) && !digit(byte) && byte != b'_' &&
            byte != b'+' && byte != b'.' && byte != b'-' { return false }
    }
    true
}

fn variable_name(read name: Text): bool {
    if name.is_empty() || digit(name.as_bytes()[0]) { return false }
    for byte in name.as_bytes() {
        if !lower(byte) && !upper(byte) && !digit(byte) && byte != b'_' { return false }
    }
    true
}

fn input_name(read name: Text): bool { !name.is_empty() && name.find_byte(0u8).is_none() }

// Only normalized, relative Linux paths are accepted. An escaping parent cannot
// be hidden behind an earlier normal component; lexical normalization is not
// a filesystem access or a symlink check.
fn module_file(read file: Text): String? {
    if !input_name(file) || file.as_bytes()[0] == b'/' { return none }
    var parts = List<String>()
    for part in file.split('/') {
        if part.is_empty() || part == "." { continue }
        if part == ".." {
            if parts.is_empty() { return none }
            let _ = parts.pop()
        } else { parts.push(from_text(part)) }
    }
    var normal = from_text("")
    for part in parts.as_slice() {
        if !normal.is_empty() { normal.push('/') }
        normal.push_str(part.as_text())
    }
    if normal.is_empty() { normal.push('.') }
    present(take normal)
}

fn malformed(read line: Text): String {
    var message = from_text("unknown or malformed declaration '")
    message.push_str(line)
    message.push('\'')
    message
}

fn invalid_module(read line: Text): String {
    var message = from_text("invalid declaration '")
    message.push_str(line)
    message.push_str("' (module=NAME=FILE needs a lowercase name and a file inside the out directory)")
    message
}

fn observation(read key: Text, read value: Text, assigned: bool, mut result: Observations): bool {
    if key.as_bytes() == b"reproducible" && !assigned {
        result.reproducible = true
    } else if key.as_bytes() == b"rerun-if-changed" && assigned && input_name(value) {
        result.files.push(from_text(value))
    } else if key.as_bytes() == b"rerun-if-env-changed" && assigned && variable_name(value) {
        result.variables.push(from_text(value))
    } else { return false }
    true
}

// Parses script stdout without I/O. The caller must still validate generated
// modules against the output directory and check collisions with other mounts.
pub parent fn parse_script(read output: Text): Outcome<ScriptDeclarations, String> {
    var result = ScriptDeclarations(observations(), List<GeneratedModule>(), List<String>(), List<String>())
    for raw in output.lines() {
        let line = raw.strip_suffix("\r").or(raw)
        let present(body) = line.strip_prefix("nylon:") else { continue }
        let (key, value, assigned) = if let present((key, value)) = body.split_once("=") { (key, value, true) }
            else { (body, "", false) }
        if observation(key, value, assigned, mut result.observations) { continue }
        if key == "feature" && assigned && feature_name(value) {
            result.features.push(from_text(value))
        } else if key == "link-lib" && assigned && library_name(value) {
            result.libraries.push(from_text(value))
        } else if key == "module" {
            let present((name, file)) = value.split_once("=") else { return failure(invalid_module(line)) }
            if !identifier(name) { return failure(invalid_module(line)) }
            let present(normal) = module_file(file) else { return failure(invalid_module(line)) }
            result.modules.push(GeneratedModule(from_text(name), take normal))
        } else { return failure(malformed(line)) }
    }
    success(take result)
}

fn unescape(mut output: String, read value: Text): Unit {
    var escaped = false
    for ch in value.chars() {
        if escaped {
            if ch == 'n' { output.push('\n') }
            else if ch == 'r' { output.push('\r') }
            else { output.push(ch) }
            escaped = false
        } else if ch == '\\' { escaped = true }
        else { output.push(ch) }
    }
    if escaped { output.push('\\') }
}

fn escape(mut output: String, read value: Text): Unit {
    for ch in value.chars() {
        if ch == '\\' { output.push_str("\\\\") }
        else if ch == '\n' { output.push_str("\\n") }
        else if ch == '\r' { output.push_str("\\r") }
        else { output.push(ch) }
    }
}

// Parses macro stdout without I/O. Directive errors are distinct from explicit
// macro errors: callers should report the latter at the invocation.
pub parent fn parse_macro_response(read output: Text): Outcome<MacroResponse, String> {
    var result = MacroResponse(observations(), from_text(""), List<String>())
    for raw in output.lines() {
        let line = raw.strip_suffix("\r").or(raw)
        let present(body) = line.strip_prefix("nylon:") else { continue }
        let (key, value, assigned) = if let present((key, value)) = body.split_once("=") { (key, value, true) }
            else { (body, "", false) }
        if observation(key, value, assigned, mut result.observations) { continue }
        if key == "text" && assigned { unescape(mut result.text, value) }
        else if key == "error" && assigned {
            var message = from_text("")
            unescape(mut message, value)
            result.errors.push(take message)
        } else {
            var message = from_text("unknown or malformed response line '")
            message.push_str(line)
            message.push('\'')
            return failure(take message)
        }
    }
    success(take result)
}

pub parent type MacroToken { pub parent kind: String; pub parent text: String; pub parent spaced: bool }

pub parent fn macro_kind(kind: Kind): read Text from static {
    match kind {
        Kind.Word => "word", Kind.Integer => "integer", Kind.Symbol => "symbol", Kind.Newline => "newline",
        Kind.Character => "character", Kind.Byte => "byte", Kind.Floating => "floating",
        Kind.QuotedWord => "quoted-word", Kind.Text => "text", Kind.PrefixedText => "prefixed-text",
        Kind.FormatOpen => "format-open", Kind.FormatPiece => "format-piece",
        Kind.FormatHoleOpen => "format-hole-open", Kind.FormatHoleClose => "format-hole-close",
        Kind.FormatClose => "format-close", _ => "other"
    }
}

// Encodes API 1.0 requests; token order and spacing are part of the invocation.
pub parent fn encode_macro_request(read name: Text, read tokens: [MacroToken]): String {
    var request = from_text("nylon-macro 1.0\nname ")
    request.push_str(name)
    request.push('\n')
    for token in tokens {
        request.push_str("tok ")
        request.push_str(token.kind.as_text())
        if token.spaced { request.push_str(" 1 ") } else { request.push_str(" 0 ") }
        escape(mut request, token.text.as_text())
        request.push('\n')
    }
    request
}

pub parent fn tool_error(read tool: HostTool, is_macro: bool, read message: Text): Unit {
    let name = tool.name.as_text()
    let package = tool.package_name.as_text()
    let version = tool.version.as_text()
    if is_macro { io.eprint(f"nylon: error[build]: procedural macro '{name}' of '{package}' {version}: {message} [N2355]\n") }
    else { io.eprint(f"nylon: error[build]: build script of '{package}' {version}: {message} [N0754]\n") }
}

fn command(read tool: HostTool, read profile: Text, is_macro: bool): process.Command {
    var command = process.command(tool.binary.as_os_str())
    command.current_dir(tool.directory.as_path())
    command.env(os_str_from_text("NYLON_PACKAGE_DIR"), tool.directory.as_os_str())
    command.env(os_str_from_text("NYLON_PACKAGE_NAME"), os_str_from_text(tool.package_name.as_text()))
    command.env(os_str_from_text("NYLON_PACKAGE_VERSION"), os_str_from_text(tool.version.as_text()))
    command.env(os_str_from_text("NYLON_TARGET"), os_str_from_text(tool.target.as_text()))
    command.env(os_str_from_text("NYLON_PROFILE"), os_str_from_text(profile))
    if is_macro { command.env(os_str_from_text("NYLON_MACRO_API"), os_str_from_text("1.0")) }
    else {
        command.env(os_str_from_text("NYLON_OUT_DIR"), tool.out.as_os_str())
        let features = tool.feature_list()
        command.env(os_str_from_text("NYLON_FEATURES"), os_str_from_text(features.as_text()))
    }
    take command
}

fn descriptor(file: fs.File): sys.OwnedFd throws io.Error {
    let fd = unsafe { sys.nylon_rt_dup(file.as_raw_fd()) }
    if fd < 0 { throw io.last_os_error() }
    unsafe { sys.OwnedFd.from_raw_fd(fd) }
}

fn process_failure(status: process.ExitStatus, is_macro: bool): String {
    let present(code) = status.code() else {
        return if is_macro { format(f"the program exited with {status}") } else { format(f"exited with {status}") }
    }
    if is_macro { format(f"the program exited with status {code}") } else { format(f"exited with status {code}") }
}

pub parent fn run_tool(read tool: HostTool, read profile: Text, is_macro: bool,
    read request: [u8]): Outcome<List<u8>, String> throws io.Error {
    let parent = tool.binary.parent().or_panic()
    let stem = if is_macro { tool.name.as_text() } else { "build-script" }
    let request_path = parent.join(format(f"{stem}.request").as_text())
    let stdout_name = if is_macro { format(f"{stem}.response") } else { from_text("build-script.stdout") }
    let stdout_path = parent.join(stdout_name.as_text())
    let stderr_path = parent.join(format(f"{stem}.stderr").as_text())
    let output = try fs.create(stdout_path)
    var child = command(tool, profile, is_macro)
    if is_macro {
        try fs.write(request_path, request)
        let input = try fs.open(request_path)
        let errors = try fs.create(stderr_path)
        let _ = child.stdin(process.Stdio.Descriptor(try descriptor(input)))
        let _ = child.stderr(process.Stdio.Descriptor(try descriptor(errors)))
    } else {
        let _ = child.stdin(process.Stdio.Inherit)
        let _ = child.stderr(process.Stdio.Inherit)
    }
    let _ = child.stdout(process.Stdio.Descriptor(try descriptor(output)))
    let status = match take capture child.status() {
        success(status) => status,
        failure(error) => {
            return failure(format(f"cannot run the program: {error.message()}"))
        }
    }
    let output_bytes = try fs.read_bytes(stdout_path)
    if is_macro && !status.succeeded() {
        let error_bytes = try fs.read_bytes(stderr_path)
        if !error_bytes.is_empty() {
            let text = String.from_utf8_lossy(error_bytes.as_slice())
            var message = process_failure(status, true)
            message.push_str(": ")
            message.push_str(text.as_text().trim_end())
            return failure(take message)
        }
    }
    if !status.succeeded() {
        return failure(process_failure(status, is_macro))
    }
    success(take output_bytes)
}

pub parent fn generated_file(read tool: HostTool, read name: Text, read file: Text): PathBuf? {
    let candidate = tool.out.join(file)
    let source = match take capture fs.canonicalize(candidate) {
        success(source) => source,
        failure(_) => {
            tool_error(tool, false, format(f"module '{name}' names a file the script did not generate: {file}").as_text())
            return none
        }
    }
    let out = match take capture fs.canonicalize(tool.out) {
        success(out) => out,
        failure(_) => {
            tool_error(tool, false, format(f"cannot resolve output directory for module '{name}'").as_text())
            return none
        }
    }
    if !source.starts_with(out.as_path()) || !source.is_file() {
        tool_error(tool, false, format(f"module '{name}' names a file the script did not generate: {file}").as_text())
        return none
    }
    present(take source)
}

pub parent fn has_name(read names: List<String>, read name: Text): bool {
    for item in names.as_slice() { if item.as_text() == name { return true } }
    false
}
