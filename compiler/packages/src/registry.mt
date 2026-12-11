import alloc.hash_map.Map
import alloc.string.{ String, from_text, from_utf8_lossy, new }
import alloc.vec.List
import core.text.Text
import std.{ fs, io, process }
import std.io.Reader
import std.macros.format
import std.path.{ Path, PathBuf }
import super.checksum.hash_tree
import super.data.{ Data, Kind, Range }
import super.git
import super.inputs.{ PackageError, PackagePhase, error_at, io_result, read_data }
import super.sha256.Sha256
import super.store.cache_root
import super.version

pub type RemoteRelease {
    pub directory: PathBuf
    pub source: String
    pub version: version.Version
    pub yanked: bool
}

type RegistryLock {
    file: fs.File
    drop { let _ = capture self.file.unlock() }
}

type IndexEntry {
    version_text: String
    version: version.Version
    checksum: String
    yanked: bool
    archive_url: String
    tree_checksum: String?
}

pub fn is_remote(read location: Text): bool {
    location.starts_with("https://") || location.starts_with("http://") || location.starts_with("git+")
}

fn trim_trailing_slash(read url: Text): String {
    var end = url.len()
    let bytes = url.as_bytes()
    while end > 0usize && bytes[end - 1usize] == b'/' {
        end -= 1usize
    }
    from_text(url.split_at(end).0)
}

fn valid_http_url(read url: Text): bool {
    if !url.starts_with("https://") && !url.starts_with("http://") { return false }
    if url.find_byte(0u8).is_present() { return false }
    for byte in url.as_bytes() {
        if byte <= 32u8 || byte == 127u8 { return false }
    }
    let after = if url.starts_with("https://") { url.split_at(8usize).1 } else { url.split_at(7usize).1 }
    !after.is_empty() && after.as_bytes()[0usize] != b'/'
}

fn origin_of(read base_url: Text): String {
    let start = if base_url.starts_with("https://") { 8usize } else { 7usize }
    let bytes = base_url.as_bytes()
    var i = start
    while i < bytes.len() {
        if bytes[i] == b'/' { return from_text(base_url.split_at(i).0) }
        i += 1usize
    }
    from_text(base_url)
}

fn safe_relative_url(read relative: Text): bool {
    if relative.is_empty() || relative.find_byte(0u8).is_present() { return false }
    for byte in relative.as_bytes() {
        if byte <= 32u8 || byte == 127u8 || byte == b'\\' { return false }
    }
    // Segments are cut by index: the native compiler does not yet lower `Text.split`.
    var start = 0usize
    while start <= relative.len() {
        let rest = relative.split_at(start).1
        let length = rest.find_byte(b'/').or(rest.len())
        if rest.split_at(length).0 == ".." { return false }
        start += length + 1usize
    }
    true
}

fn resolve_archive_url(read base_url: Text, read name: Text, read version_text: Text, read spec: Text,
        read origin: Path, span: Range): String throws PackageError {
    if spec.is_empty() {
        return format(f"{base_url}/{name}/{version_text}/{name}-{version_text}.tar.gz")
    }
    if spec.starts_with("https://") || spec.starts_with("http://") {
        if !valid_http_url(spec) {
            throw error_at(origin, span, format(f"invalid archive URL '{spec}' in registry index"), PackagePhase.Package)
        }
        return from_text(spec)
    }
    if spec.starts_with("/") {
        let host_str = origin_of(base_url)
        let host = host_str.as_text()
        let resolved = format(f"{host}{spec}")
        if !valid_http_url(resolved.as_text()) {
            throw error_at(origin, span, format(f"invalid archive URL '{spec}' in registry index"), PackagePhase.Package)
        }
        return resolved
    }
    let trimmed = if let present(rest) = spec.strip_prefix("./") { rest } else { spec.split_at(spec.len()).0 }
    if !safe_relative_url(trimmed) {
        throw error_at(origin, span, format(f"invalid relative archive path '{spec}' in registry index"), PackagePhase.Package)
    }
    let resolved = format(f"{base_url}/{trimmed}")
    if !valid_http_url(resolved.as_text()) {
        throw error_at(origin, span, format(f"invalid archive URL '{spec}' in registry index"), PackagePhase.Package)
    }
    resolved
}

fn normalize_sha256(read text: Text): String? {
    let raw = if let present(stripped) = text.strip_prefix("sha256:") { stripped } else { text.split_at(text.len()).0 }
    if raw.len() != 64usize { return none }
    var out = new()
    for byte in raw.as_bytes() {
        if byte >= b'0' && byte <= b'9' {
            out.push(core.char.from_u32(byte as u32).or_panic())
        } else if byte >= b'a' && byte <= b'f' {
            out.push(core.char.from_u32(byte as u32).or_panic())
        } else if byte >= b'A' && byte <= b'F' {
            out.push(core.char.from_u32((byte + 32u8) as u32).or_panic())
        } else {
            return none
        }
    }
    present(take out)
}

fn exists(read target: Path, read origin: Path, span: Range): bool throws PackageError {
    match take capture fs.symlink_metadata(target) {
        success(_) => true,
        failure(issue) => match issue.kind() {
            io.ErrorKind.NotFound => false,
            _ => { throw error_at(origin, span, issue.message(), PackagePhase.Package) }
        }
    }
}

fn clear_file(read target: Path): Unit {
    let _ = capture fs.remove_file(target)
}

fn clear_dir(read target: Path): Unit {
    let _ = capture fs.remove_dir_all(target)
}

fn satisfies_requirements(read requirements: List<String>, read candidate: version.Version): bool {
    if requirements.is_empty() { return true }
    for requirement in requirements.as_slice() {
        if version.matches(requirement.as_text(), candidate) == present(true) { return true }
    }
    false
}

fn is_pinned(read preferred: Map<String, List<version.Version>>, read name: Text, read candidate: version.Version): bool {
    if let present(versions) = preferred.get(name) {
        for locked in versions.as_slice() {
            if version.compare(candidate, locked) == 0 { return true }
        }
    }
    false
}

fn file_sha256(read file_path: Path, read origin: Path, span: Range): String throws PackageError {
    var file = try io_result(take capture fs.open(file_path), origin, span, PackagePhase.Package)
    var hash = Sha256()
    var buffer = [0u8; 65536]
    loop {
        let count = try io_result(take capture file.read_some(mut buffer), origin, span, PackagePhase.Package)
        if count == 0usize { break }
        hash.update(buffer[..count])
    }
    hash.finish()
}

fn curl_download(read url: Text, read destination: Path, read max_time: Text,
        read origin: Path, span: Range): bool throws PackageError {
    if !valid_http_url(url) {
        throw error_at(origin, span, format(f"invalid remote registry URL '{url}'"), PackagePhase.Package)
    }
    var cmd = process.command_text("curl")
    for option in ["--fail", "--silent", "--show-error", "--location", "--proto", "=https,http", "--connect-timeout", "10", "--max-time"] {
        cmd.arg_text(option)
    }
    cmd.arg_text(max_time)
    cmd.arg_text("--output")
    cmd.arg(destination.as_os_str())
    cmd.arg_text("--")
    cmd.arg_text(url)
    let _ = cmd.stdin(process.Stdio.Null)
    let output = try io_result(take capture cmd.output(), origin, span, PackagePhase.Package)
    if output.status.succeeded() { return true }
    let err_bytes = take output.stderr
    let stderr = from_utf8_lossy(err_bytes.as_slice())
    let text = stderr.as_text().trim_end()
    if output.status.code() == present(22) && text.find("404").is_present() {
        return false
    }
    let status = output.status
    let detail = if text.is_empty() { format(f"curl failed ({status})") } else { from_text(text) }
    let reason = detail.as_text()
    throw error_at(origin, span, format(f"failed to fetch '{url}': {reason}"), PackagePhase.Package)
}

fn safe_archive_entry(read line: Text): bool {
    if line.is_empty() { return true }
    if line.find_byte(0u8).is_present() { return false }
    if line.starts_with("/") || line.starts_with("\\") { return false }
    if line.len() >= 2usize && line.as_bytes()[1usize] == b':' { return false }
    let bytes = line.as_bytes()
    var start = 0usize
    var i = 0usize
    while i <= bytes.len() {
        if i == bytes.len() || bytes[i] == b'/' || bytes[i] == b'\\' {
            let segment = line.split_at(i).0.split_at(start).1
            if segment == ".." { return false }
            start = i + 1usize
        }
        i += 1usize
    }
    true
}

fn verify_archive_entries(read archive: Path, read name: Text, read version_text: Text,
        read origin: Path, span: Range): Unit throws PackageError {
    var cmd = process.command_text("tar")
    cmd.arg_text("-tzf")
    cmd.arg(archive.as_os_str())
    let _ = cmd.stdin(process.Stdio.Null)
    let output = try io_result(take capture cmd.output(), origin, span, PackagePhase.Package)
    if !output.status.succeeded() {
        let err_bytes = take output.stderr
        let stderr = from_utf8_lossy(err_bytes.as_slice())
        let detail = stderr.as_text().trim_end()
        throw error_at(origin, span, format(f"invalid package archive for '{name}' {version_text}: {detail}"), PackagePhase.Package)
    }
    let out_bytes = take output.stdout
    let listing = from_utf8_lossy(out_bytes.as_slice())
    // Lines are cut by index: the native compiler does not yet lower `Text.lines`.
    let text = listing.as_text()
    var start = 0usize
    while start < text.len() {
        let rest = text.split_at(start).1
        let length = rest.find_byte(b'\n').or(rest.len())
        let raw_line = rest.split_at(length).0
        start += length + 1usize
        let line = if !raw_line.is_empty() && raw_line.as_bytes()[raw_line.len() - 1usize] == b'\r' {
            raw_line.split_at(raw_line.len() - 1usize).0
        } else { raw_line }
        if !safe_archive_entry(line) {
            throw error_at(origin, span, format(f"package archive for '{name}' {version_text} contains unsafe path '{line}'"), PackagePhase.Package)
        }
    }
}

fn extract_archive(read archive: Path, read stage_dir: Path, read name: Text, read version_text: Text,
        read origin: Path, span: Range): PathBuf throws PackageError {
    try verify_archive_entries(archive, name, version_text, origin, span)
    clear_dir(stage_dir)
    try io_result(take capture fs.create_dir_all(stage_dir), origin, span, PackagePhase.Package)
    var cmd = process.command_text("tar")
    cmd.arg_text("-xzf")
    cmd.arg(archive.as_os_str())
    cmd.arg_text("-C")
    cmd.arg(stage_dir.as_os_str())
    let _ = cmd.stdin(process.Stdio.Null)
    let output = match take capture cmd.output() {
        success(out) => take out,
        failure(issue) => {
            clear_dir(stage_dir)
            throw error_at(origin, span, issue.message(), PackagePhase.Package)
        }
    }
    if !output.status.succeeded() {
        clear_dir(stage_dir)
        let err_bytes = take output.stderr
        let stderr = from_utf8_lossy(err_bytes.as_slice())
        let detail = stderr.as_text().trim_end()
        throw error_at(origin, span, format(f"failed to extract package '{name}' {version_text}: {detail}"), PackagePhase.Package)
    }
    let direct = stage_dir.join("package.mettle")
    if try exists(direct.as_path(), origin, span) {
        return stage_dir.to_path_buf()
    }
    let nested_name = format(f"{name}-{version_text}")
    let nested = stage_dir.join(nested_name.as_text())
    if try exists(nested.join("package.mettle").as_path(), origin, span) {
        return nested
    }
    clear_dir(stage_dir)
    throw error_at(origin, span, format(f"remote archive for '{name}' {version_text} does not contain package.mettle"), PackagePhase.Package)
}

fn parse_index(read data: Data, read base_url: Text, read name: Text, read origin: Path, span: Range): List<IndexEntry> throws PackageError {
    var entries = List<IndexEntry>()
    if !data.nodes[0].kind.is(Kind.Object) {
        throw error_at(origin, span, format(f"registry index for '{name}' must be an object"), PackagePhase.Package)
    }
    let present(list_idx) = data.field(0, "versions") else {
        throw error_at(origin, span, format(f"registry index for '{name}' needs 'versions'"), PackagePhase.Package)
    }
    if !data.nodes[list_idx].kind.is(Kind.Array) {
        throw error_at(origin, span, format(f"registry index 'versions' for '{name}' must be an array"), PackagePhase.Package)
    }
    var item = list_idx + 1
    while item < data.nodes[list_idx].next {
        let node = read data.nodes[item]
        if !node.kind.is(Kind.Object) {
            throw error_at(origin, span, format(f"registry index entry for '{name}' must be an object"), PackagePhase.Package)
        }
        let present(ver_idx) = data.field(item, "version") else {
            throw error_at(origin, span, format(f"registry index entry for '{name}' needs 'version'"), PackagePhase.Package)
        }
        if !data.nodes[ver_idx].kind.is(Kind.String) {
            throw error_at(origin, span, format(f"registry index version for '{name}' must be a string"), PackagePhase.Package)
        }
        let ver_text = data.nodes[ver_idx].text.as_text()
        let present(parsed) = version.parse(ver_text) else {
            throw error_at(origin, span, format(f"invalid version '{ver_text}' in registry index for '{name}'"), PackagePhase.Package)
        }
        let present(chk_idx) = data.field(item, "checksum") else {
            throw error_at(origin, span, format(f"registry index entry '{name}' {ver_text} is missing 'checksum'"), PackagePhase.Package)
        }
        if !data.nodes[chk_idx].kind.is(Kind.String) {
            throw error_at(origin, span, format(f"registry index checksum for '{name}' {ver_text} must be a string"), PackagePhase.Package)
        }
        let chk_raw = data.nodes[chk_idx].text.as_text()
        let present(checksum) = normalize_sha256(chk_raw) else {
            throw error_at(origin, span, format(f"invalid SHA-256 checksum '{chk_raw}' for '{name}' {ver_text}"), PackagePhase.Package)
        }
        var yanked = false
        if let present(yank_idx) = data.field(item, "yanked") {
            if !data.nodes[yank_idx].kind.is(Kind.Boolean) {
                throw error_at(origin, span, format(f"registry index 'yanked' for '{name}' {ver_text} must be a boolean"), PackagePhase.Package)
            }
            yanked = data.nodes[yank_idx].text.as_text() == "true"
        }
        let url_field = data.field(item, "url")
        let archive_field = data.field(item, "archive")
        if url_field.is_present() && archive_field.is_present() {
            throw error_at(origin, span, format(f"registry index entry '{name}' {ver_text} cannot specify both 'url' and 'archive'"), PackagePhase.Package)
        }
        let archive_spec = if let present(idx) = url_field {
            if !data.nodes[idx].kind.is(Kind.String) {
                throw error_at(origin, span, format(f"registry index 'url' for '{name}' {ver_text} must be a string"), PackagePhase.Package)
            }
            from_text(data.nodes[idx].text.as_text())
        } else if let present(idx) = archive_field {
            if !data.nodes[idx].kind.is(Kind.String) {
                throw error_at(origin, span, format(f"registry index 'archive' for '{name}' {ver_text} must be a string"), PackagePhase.Package)
            }
            from_text(data.nodes[idx].text.as_text())
        } else { new() }
        let archive_url = try resolve_archive_url(base_url, name, ver_text, archive_spec.as_text(), origin, span)
        var tree_checksum: String? = none
        if let present(tree_idx) = data.field(item, "tree_checksum") {
            if !data.nodes[tree_idx].kind.is(Kind.String) {
                throw error_at(origin, span, format(f"registry index 'tree_checksum' for '{name}' {ver_text} must be a string"), PackagePhase.Package)
            }
            let tree_text = data.nodes[tree_idx].text.as_text()
            tree_checksum = present(from_text(tree_text))
        }
        entries.push(IndexEntry(from_text(ver_text), take parsed, take checksum, yanked, take archive_url, take tree_checksum))
        item = node.next
    }
    entries
}

fn cached_package_valid(read pkg_dir: Path, read marker_path: Path, read expected_sha256: Text,
        read origin: Path, span: Range): bool throws PackageError {
    if !(try exists(pkg_dir.join("package.mettle").as_path(), origin, span)) { return false }
    if !(try exists(marker_path, origin, span)) { return false }
    let recorded = match take capture fs.read_to_string(marker_path) {
        success(text) => take text,
        failure(_) => { return false }
    }
    recorded.as_text().trim() == expected_sha256
}

fn materialize_package(read store: Path, read name: Text, read entry: IndexEntry, offline: bool,
        read origin: Path, span: Range): PathBuf? throws PackageError {
    let ver_text = entry.version_text.as_text()
    let expected = entry.checksum.as_text()
    let pkg_parent = store.join("packages").join(name)
    let pkg_dir = pkg_parent.join(ver_text)
    let marker_name = format(f"{ver_text}.sha256")
    let marker_path = pkg_parent.join(marker_name.as_text())
    if try cached_package_valid(pkg_dir.as_path(), marker_path.as_path(), expected, origin, span) {
        return present(try io_result(take capture fs.canonicalize(pkg_dir), origin, span, PackagePhase.Package))
    }

    let archive_name = format(f"{name}-{ver_text}.tar.gz")
    let archive_path = store.join("archives").join(archive_name.as_text())
    var archive_cached = false
    if try exists(archive_path.as_path(), origin, span) {
        let actual = try file_sha256(archive_path.as_path(), origin, span)
        if actual.as_text() == expected {
            archive_cached = true
        } else if !offline {
            clear_file(archive_path.as_path())
        }
    }

    if !archive_cached {
        if offline { return none }
        let pid = process.id()
        let stage_name = format(f"{name}-{ver_text}.tar.gz.partial.{pid}")
        let archive_stage = store.join("archives").join(stage_name.as_text())
        clear_file(archive_stage.as_path())
        let url = entry.archive_url.as_text()
        let ok = match take capture curl_download(url, archive_stage.as_path(), "60", origin, span) {
            success(found) => found,
            failure(issue) => {
                clear_file(archive_stage.as_path())
                throw take issue
            }
        }
        if !ok {
            clear_file(archive_stage.as_path())
            throw error_at(origin, span, format(f"remote package archive '{url}' was not found (HTTP 404)"), PackagePhase.Package)
        }
        let actual = match take capture file_sha256(archive_stage.as_path(), origin, span) {
            success(digest) => take digest,
            failure(issue) => {
                clear_file(archive_stage.as_path())
                throw take issue
            }
        }
        if actual.as_text() != expected {
            clear_file(archive_stage.as_path())
            let got = actual.as_text()
            throw error_at(origin, span, format(f"SHA-256 checksum mismatch for '{name}' {ver_text} from '{url}': expected {expected}, got {got}"), PackagePhase.Package)
        }
        try io_result(take capture fs.rename(archive_stage, archive_path), origin, span, PackagePhase.Package)
    }

    try io_result(take capture fs.create_dir_all(pkg_parent), origin, span, PackagePhase.Package)
    let pid = process.id()
    let pkg_stage_name = format(f"{ver_text}.partial.{pid}")
    let pkg_stage = pkg_parent.join(pkg_stage_name.as_text())
    let extracted = try extract_archive(archive_path.as_path(), pkg_stage.as_path(), name, ver_text, origin, span)
    let tree_digest = match take capture hash_tree(extracted.as_path()) {
        success(digest) => take digest,
        failure(issue) => {
            clear_dir(pkg_stage.as_path())
            throw take issue
        }
    }
    if let present(expected_tree) = entry.tree_checksum {
        if tree_digest.as_text() != expected_tree.as_text() {
            clear_dir(pkg_stage.as_path())
            let expected_str = expected_tree.as_text()
            let got_str = tree_digest.as_text()
            throw error_at(origin, span, format(f"tree checksum mismatch for '{name}' {ver_text}: expected {expected_str}, got {got_str}"), PackagePhase.Package)
        }
    }
    if try exists(pkg_dir.as_path(), origin, span) {
        clear_dir(pkg_dir.as_path())
    }
    if let failure(issue) = capture fs.rename(extracted, pkg_dir) {
        clear_dir(pkg_stage.as_path())
        throw error_at(origin, span, issue.message(), PackagePhase.Package)
    }
    if extracted.as_path() != pkg_stage.as_path() {
        clear_dir(pkg_stage.as_path())
    }
    try io_result(take capture fs.write(marker_path, expected.as_bytes()), origin, span, PackagePhase.Package)
    present(try io_result(take capture fs.canonicalize(pkg_dir), origin, span, PackagePhase.Package))
}

fn fetch_git_registry(read raw_url: Text, read name: Text, read configured: PathBuf?, offline: bool,
        read origin: Path, span: Range): List<RemoteRelease> throws PackageError {
    var releases = List<RemoteRelease>()
    let git_url = raw_url.strip_prefix("git+").or_panic()
    let checkout = try git.checkout(configured, offline, git_url, "HEAD", "", origin, span)
    let package = checkout.directory.join(name)
    var entries = match take capture fs.read_dir(package) {
        success(items) => take items,
        failure(issue) => match issue.kind() {
            io.ErrorKind.NotFound => { return releases },
            _ => { throw error_at(origin, span, issue.message(), PackagePhase.Package) }
        }
    }
    var directories = List<PathBuf>()
    loop {
        let present(item) = try io_result(take capture entries.next_entry(), origin, span, PackagePhase.Package) else { break }
        let path = item.path()
        let basename = item.file_name()
        let present(text) = basename.as_os_str().to_str() else { continue }
        if version.parse(text).is_none() { continue }
        if (try io_result(take capture fs.metadata(path), origin, span, PackagePhase.Package)).is_dir() { directories.push(take path) }
    }
    let source = format(f"registry+{raw_url}")
    for path in directories.as_slice() {
        let basename = path.file_name().or_panic()
        let parsed = version.parse(basename.to_str().or_panic()).or_panic()
        let directory = try io_result(take capture fs.canonicalize(path), origin, span, PackagePhase.Package)
        let marker = directory.join("YANKED")
        let yanked = try exists(marker.as_path(), origin, span)
        releases.push(RemoteRelease(take directory, from_text(source.as_text()), take parsed, yanked))
    }
    releases
}

pub fn fetch_remote(read raw_url: Text, read name: Text, read requirements: List<String>,
        read preferred: Map<String, List<version.Version>>, read configured: PathBuf?, offline: bool,
        read origin: Path, span: Range): List<RemoteRelease> throws PackageError {
    if raw_url.starts_with("git+") {
        return try fetch_git_registry(raw_url, name, configured, offline, origin, span)
    }
    let base_url_str = trim_trailing_slash(raw_url)
    let base_url = base_url_str.as_text()
    if !valid_http_url(base_url) {
        throw error_at(origin, span, format(f"invalid remote registry URL '{raw_url}'"), PackagePhase.Package)
    }
    let present(cache_base) = take cache_root(configured) else {
        throw error_at(origin, span, from_text("no cache directory configured for remote registry (use --cache-dir or METTLE_CACHE_DIR)"), PackagePhase.Package)
    }
    var hash = Sha256()
    hash.update(base_url.as_bytes())
    let key = hash.finish()
    let store = cache_base.join("sources/registry").join(key.as_text())
    let index_dir = store.join("index")
    let archives_dir = store.join("archives")
    let packages_dir = store.join("packages")
    try io_result(take capture fs.create_dir_all(index_dir), origin, span, PackagePhase.Package)
    try io_result(take capture fs.create_dir_all(archives_dir), origin, span, PackagePhase.Package)
    try io_result(take capture fs.create_dir_all(packages_dir), origin, span, PackagePhase.Package)
    let canonical_store = try io_result(take capture fs.canonicalize(store), origin, span, PackagePhase.Package)

    let lock_path = canonical_store.join("registry.lock")
    var open_opts = fs.open_options()
    open_opts.write(true)
    open_opts.create(true)
    let guard_file = try io_result(take capture open_opts.open(lock_path), origin, span, PackagePhase.Package)
    try io_result(take capture guard_file.lock(), origin, span, PackagePhase.Package)
    let _lock = RegistryLock(take guard_file)

    let index_file = format(f"{name}.mettle")
    let index_path = canonical_store.join("index").join(index_file.as_text())
    var releases = List<RemoteRelease>()

    let index_data = if offline {
        let present(cached) = try read_data(index_path.as_path(), PackagePhase.Package, true) else {
            return releases
        }
        take cached
    } else {
        let pid = process.id()
        let stage_name = format(f"{name}.mettle.partial.{pid}")
        let stage = canonical_store.join("index").join(stage_name.as_text())
        clear_file(stage.as_path())
        let index_url = format(f"{base_url}/index/{name}.mettle")
        let found = match take capture curl_download(index_url.as_text(), stage.as_path(), "30", origin, span) {
            success(ok) => ok,
            failure(issue) => {
                clear_file(stage.as_path())
                throw take issue
            }
        }
        if !found {
            clear_file(stage.as_path())
            return releases
        }
        let parsed = match take capture read_data(stage.as_path(), PackagePhase.Package, false) {
            success(present(tree)) => take tree,
            success(none) => {
                clear_file(stage.as_path())
                throw error_at(origin, span, from_text("downloaded registry index could not be read"), PackagePhase.Package)
            },
            failure(issue) => {
                clear_file(stage.as_path())
                throw take issue
            }
        }
        try io_result(take capture fs.rename(stage, index_path), origin, span, PackagePhase.Package)
        take parsed
    }

    let entries = try parse_index(index_data, base_url, name, origin, span)
    let source = format(f"registry+{base_url}")
    for entry in entries.as_slice() {
        let candidate = read entry.version
        if !satisfies_requirements(requirements, candidate) { continue }
        let is_locked = is_pinned(preferred, name, candidate)
        if entry.yanked && !is_locked { continue }
        let present(directory) = try materialize_package(canonical_store.as_path(), name, entry, offline, origin, span) else {
            continue
        }
        let yanked = entry.yanked || (try exists(directory.join("YANKED").as_path(), origin, span))
        releases.push(RemoteRelease(take directory, from_text(source.as_text()), version.parse(entry.version_text.as_text()).or_panic(), yanked))
    }
    releases
}
