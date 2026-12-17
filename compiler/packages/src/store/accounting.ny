import alloc.hash_map.Set
import alloc.string.{ String, from_text }
import alloc.vec.{ List, with_capacity }
import core.cmp.Ordering
import core.text.{ Text, from_utf8 }
import std.{ env, fs, io }
import std.macros.format
import std.path.{ Path, PathBuf, path_buf_from_bytes }
import std.time.SystemTime
import super.{ BlobError, EntryRecord, StoreLimits, blob_digest, blob_directory, entry_checksum, io_result,
    open_directory, publish_file, publish_record, read_bounded_file, read_record_in, valid_sha256_hex, ENTRY_RECORD_BYTES }

pub type State { bytes: u64; oldest: u64 }
type Project { source: PathBuf; keys: List<String> }
type Candidate { key: String; used: SystemTime }

fn seconds(time: SystemTime): u64 {
    let value = time.unix_secs()
    if value < 0 { 0u64 } else { value as u64 }
}

fn expired(now: u64, used: u64, days: u64): bool {
    days != 0 && now > used && (now - used) as u128 > days as u128 * 86400u128
}

fn entry_expired(now: u64, used: u64, days: u64): bool {
    days != 0 && now > used && ((now - used) / 3600u64) as u128 > days as u128 * 24u128
}

fn number(read bytes: [u8]): u64 {
    var value = 0u64
    for byte in bytes { value = (value << 8u64) | byte as u64 }
    value
}

fn frame_write(read directory: Path, read name: Text, read body: [u8]): Unit throws BlobError {
    let checksum = entry_checksum(name, body)
    var bytes = with_capacity<u8>(body.len() + 64)
    bytes.extend_from_slice(body)
    bytes.extend_from_slice(checksum.as_bytes())
    try publish_file(directory, name, bytes.as_slice())
}

fn frame_read(read directory: Path, read name: Text, limit: usize): List<u8>? throws BlobError {
    let path = directory.join(name)
    let present(bytes) = try read_bounded_file(path.as_path(), limit) else { return none }
    var framed = take bytes
    if framed.len() < 64 { throw BlobError.Corrupt }
    let body = framed.len() - 64
    let expected = entry_checksum(name, framed.as_slice()[..body])
    if expected.as_bytes() != framed.as_slice()[body..] { throw BlobError.Corrupt }
    framed.truncate(body)
    present(framed)
}

fn remove_file(read path: Path): bool throws BlobError {
    match take capture fs.remove_file(path) {
        success(_) => true,
        failure(error) => {
            if error.kind().is(io.ErrorKind.NotFound) { return false }
            throw BlobError.Io(take error)
        }
    }
}

fn remove_directory(read path: Path): Unit throws BlobError {
    match take capture fs.remove_dir_all(path) {
        success(_) => (),
        failure(error) => {
            if !error.kind().is(io.ErrorKind.NotFound) { throw BlobError.Io(take error) }
        }
    }
}

fn indexed_directory(read root: Path): PathBuf { root.join("accounting/entries") }

fn references(read root: Path, read digest: Text): PathBuf {
    root.join("accounting/references").join(digest.split_at(2usize).0).join(digest)
}

fn keys_in(read directory: Path): List<String> throws BlobError {
    var keys = List<String>()
    let present(opened) = try io_result(capture open_directory(directory)) else { return keys }
    var entries = take opened
    while let present(entry) = try io_result(capture entries.next_entry()) {
        let filename = entry.file_name()
        if let present(key) = filename.to_str() {
            if valid_sha256_hex(key) {
                let info = try io_result(capture entry.file_type())
                if info.is_file() { keys.push(from_text(key)) }
            }
        }
    }
    keys
}

fn indexed_keys(read directory: Path): List<String> throws BlobError {
    var keys = List<String>()
    let present(opened) = try io_result(capture open_directory(directory)) else { return keys }
    var shards = take opened
    while let present(entry) = try io_result(capture shards.next_entry()) {
        let info = try io_result(capture entry.file_type())
        if info.is_dir() {
            let path = entry.path()
            let name = entry.file_name()
            let candidates = try keys_in(path.as_path())
            for key in candidates.as_slice() {
                if name.as_bytes() == key.as_bytes()[..2usize] { keys.push(from_text(key.as_text())) }
            }
        }
    }
    keys
}

fn add_reference(read root: Path, read key: Text, read digest: Text): bool throws BlobError {
    let directory = references(root, digest)
    let path = directory.join(key)
    let empty = [0u8; 0]
    let present(existing) = try io_result(capture open_directory(directory.as_path())) else {
        try io_result(capture fs.create_dir_all(directory))
        try io_result(capture fs.write(path, empty))
        return true
    }
    var entries = take existing
    let first = (try io_result(capture entries.next_entry())).is_none()
    try io_result(capture fs.write(path, empty))
    first
}

fn remove_reference(read root: Path, read key: Text, read record: EntryRecord): bool throws BlobError {
    let digest = record.digest.as_text()
    let directory = references(root, digest)
    let path = directory.join(key)
    if !(try remove_file(path.as_path())) { throw BlobError.Corrupt }
    let present(iterator) = try io_result(capture open_directory(directory.as_path())) else { throw BlobError.Corrupt }
    var entries = take iterator
    if (try io_result(capture entries.next_entry())).is_present() { return false }
    let blob = blob_directory(root, digest).join(digest)
    let _ = try remove_file(blob.as_path())
    try io_result(capture fs.remove_dir(directory))
    true
}

fn index_record(read root: Path, read key: Text, read record: EntryRecord, used: u64, mut state: State): Unit throws BlobError {
    let index = indexed_directory(root)
    let digest = record.digest.as_text()
    if try add_reference(root, key, digest) { state.bytes += record.size }
    try publish_record(index.as_path(), key, digest, record.size, record.executable)
    state.bytes += ENTRY_RECORD_BYTES as u64
    if used < state.oldest { state.oldest = used }
}

fn rebuild(read root: Path): State throws BlobError {
    let index = indexed_directory(root)
    let refs = root.join("accounting/references")
    try remove_directory(index.as_path())
    try remove_directory(refs.as_path())
    var state = State(0, u64.MAX)
    let entries = root.join("entries")
    let keys = try indexed_keys(entries.as_path())
    for key in keys.as_slice() {
        let name = key.as_text()
        let record = match take capture read_record_in(entries.as_path(), name) {
            success(present(record)) => take record,
            success(none) => { continue },
            failure(BlobError.Corrupt) => { continue },
            failure(error) => { throw take error }
        }
        let path = entries.join(name.split_at(2usize).0).join(name)
        let metadata = try io_result(capture fs.metadata(path))
        try index_record(root, name, record, seconds(metadata.modified()), mut state)
    }
    state
}

pub fn begin(read root: Path): State throws BlobError {
    let directory = root.join("accounting")
    let state = match take capture frame_read(directory.as_path(), "state", 80) {
        success(present(bytes)) => {
            let data = bytes.as_slice()
            if data.len() == 16 { State(number(data[..8usize]), number(data[8usize..])) } else { try rebuild(root) }
        },
        success(none) => try rebuild(root),
        failure(BlobError.Corrupt) => try rebuild(root),
        failure(BlobError.TooLarge) => try rebuild(root),
        failure(error) => { throw take error }
    }
    let path = directory.join("state")
    let _ = try remove_file(path.as_path())
    state
}

pub fn finish(read root: Path, read state: State): Unit throws BlobError {
    let directory = root.join("accounting")
    var data = with_capacity<u8>(16)
    data.extend_from_slice(state.bytes.to_be_bytes())
    data.extend_from_slice(state.oldest.to_be_bytes())
    try frame_write(directory.as_path(), "state", data.as_slice())
}

pub fn record(read root: Path, read key: Text, read entry: EntryRecord, mut state: State): Unit throws BlobError {
    let index = indexed_directory(root)
    let digest = entry.digest.as_text()
    let used = seconds(SystemTime.now())
    if let present(old) = try read_record_in(index.as_path(), key) {
        if old.digest.as_text() == digest {
            if old.executable != entry.executable { try publish_record(index.as_path(), key, digest, entry.size, entry.executable) }
            if used < state.oldest { state.oldest = used }
            return
        }
        if try remove_reference(root, key, old) { state.bytes -= old.size }
        state.bytes -= ENTRY_RECORD_BYTES as u64
    }
    try index_record(root, key, entry, used, mut state)
}

fn evict(read root: Path, read key: Text, read reason: Text, mut state: State, mut notes: List<String>): Unit throws BlobError {
    let (removed, digest) = try delete_entry(root, key, mut state)
    if !removed { return }
    let short_key = key.split_at(12usize).0
    notes.push(format(f"evicted {short_key}: {reason}"))
    if let present(digest) = digest {
        let blob = digest.as_text().split_at(12usize).0
        notes.push(format(f"removed blob {blob}: no entry references it"))
    }
}

pub fn delete_entry(read root: Path, read key: Text, mut state: State): (bool, String?) throws BlobError {
    let index = indexed_directory(root)
    let prefix = key.split_at(2usize).0
    let removed = try remove_file(root.join("entries").join(prefix).join(key).as_path())
    let present(record) = try read_record_in(index.as_path(), key) else { return (removed, none) }
    let _ = try remove_file(index.join(prefix).join(key).as_path())
    state.bytes -= ENTRY_RECORD_BYTES as u64
    if try remove_reference(root, key, record) {
        state.bytes -= record.size
        return (true, present(take record.digest))
    }
    (true, none)
}

fn save_project(read directory: Path, read name: Text, read source: Path, read keys: [String]): Unit throws BlobError {
    let path = source.as_bytes()
    var seen = Set<String>()
    var bytes = List<u8>()
    bytes.extend_from_slice((path.len() as u64).to_be_bytes())
    bytes.extend_from_slice(path)
    for key in keys {
        if seen.insert(from_text(key.as_text())) { bytes.extend_from_slice(key.as_bytes()) }
    }
    try frame_write(directory, name, bytes.as_slice())
}

fn load_project(read directory: Path, read name: Text): Project? throws BlobError {
    let present(bytes) = try frame_read(directory, name, isize.MAX as usize) else { return none }
    let data = bytes.as_slice()
    if data.len() < 8 { throw BlobError.Corrupt }
    let path_bytes = number(data[..8usize])
    if path_bytes > (data.len() - 8) as u64 { throw BlobError.Corrupt }
    let offset = 8usize + path_bytes as usize
    let source = path_buf_from_bytes(data[8usize..offset])
    let rest = read data[offset..]
    if rest.len() % 64usize != 0 { throw BlobError.Corrupt }
    var keys = with_capacity<String>(rest.len() / 64usize)
    for index in 0usize..(rest.len() / 64usize) {
        let key = match from_utf8(rest[index * 64usize..(index + 1) * 64usize]) {
            success(text) => text,
            failure(_) => throw BlobError.Corrupt
        }
        if !valid_sha256_hex(key) { throw BlobError.Corrupt }
        keys.push(from_text(key))
    }
    present(Project(take source, take keys))
}

fn add_claims(mut claims: Set<String>, read keys: [String]): Unit {
    for key in keys { let _ = claims.insert(from_text(key.as_text())) }
}

fn project_time(read path: Path): SystemTime? throws BlobError {
    match take capture fs.metadata(path) {
        success(info) => present(info.modified()),
        failure(error) => {
            if error.kind().is(io.ErrorKind.NotFound) || error.kind().is(io.ErrorKind.NotADirectory) { return none }
            throw BlobError.Io(take error)
        }
    }
}

pub fn update_project(read root: Path, read identity: Text, read source: Path, read keys: [String], days: u64): Unit throws BlobError {
    let directory = root.join("roots")
    let hash = blob_digest(identity.as_bytes())
    let id = hash.as_text()
    let previous = try load_project(directory.as_path(), id)
    let pending = try load_project(directory.as_path(), "released")
    var released = List<String>()
    if let present(project) = previous {
        var current = Set<String>()
        add_claims(mut current, keys)
        for key in project.keys.as_slice() {
            if !current.contains(key.as_text()) { released.push(from_text(key.as_text())) }
        }
    }
    if let present(project) = pending {
        for key in project.keys.as_slice() { released.push(from_text(key.as_text())) }
    }
    let projects = try keys_in(directory.as_path())
    var dead = List<String>()
    let now = seconds(SystemTime.now())
    for candidate in projects.as_slice() {
        let name = candidate.as_text()
        if name == id { continue }
        let record = directory.join(name)
        let present(project) = try load_project(directory.as_path(), name) else { continue }
        let used = (try project_time(record.as_path())).or(SystemTime.now())
        if (try project_time(project.source.as_path())).is_none() || expired(now, seconds(used), days) {
            for key in project.keys.as_slice() { released.push(from_text(key.as_text())) }
            dead.push(from_text(name))
        }
    }
    if !released.is_empty() {
        try save_project(directory.as_path(), "released", std.path.path_from_text(""), released.as_slice())
    }
    let path = if source.is_absolute() { source.to_path_buf() }
        else { (try io_result(capture env.current_dir())).join(source) }
    try save_project(directory.as_path(), id, path.as_path(), keys)
    for name in dead.as_slice() { let _ = try remove_file(directory.join(name.as_text()).as_path()) }
}

fn release_projects(read root: Path, read leases: Set<String>,
        mut state: State, mut notes: List<String>): Unit throws BlobError {
    let directory = root.join("roots")
    let present(released) = try load_project(directory.as_path(), "released") else { return }
    var claims = Set<String>()
    let projects = try keys_in(directory.as_path())
    for name in projects.as_slice() {
        if let present(project) = try load_project(directory.as_path(), name.as_text()) {
            add_claims(mut claims, project.keys.as_slice())
        }
    }
    var retained = List<String>()
    for released in released.keys.as_slice() {
        let key = released.as_text()
        if claims.contains(key) { continue }
        if leases.contains(key) { retained.push(from_text(key)); continue }
        try evict(root, key, "no live project build uses it", mut state, mut notes)
    }
    if retained.is_empty() { let _ = try remove_file(directory.join("released").as_path()) }
    else { try save_project(directory.as_path(), "released", std.path.path_from_text(""), retained.as_slice()) }
}

pub fn prune(read root: Path, limits: StoreLimits, read keep: Text, read live_keys: [String], force: bool,
        mut state: State): List<String> throws BlobError {
    var leases = Set<String>()
    add_claims(mut leases, live_keys)
    var notes = List<String>()
    try release_projects(root, leases, mut state, mut notes)
    let now = seconds(SystemTime.now())
    let age = limits.max_age_days
    let budget = limits.bytes
    if !(force && age != 0) && !entry_expired(now, state.oldest, age) && (budget == 0 || state.bytes <= budget) { return notes }
    let directory = indexed_directory(root)
    let keys = try indexed_keys(directory.as_path())
    var candidates = with_capacity<Candidate>(keys.len())
    for key in keys.as_slice() {
        let name = key.as_text()
        let path = root.join("entries").join(name.split_at(2usize).0).join(name)
        if let present(used) = try project_time(path.as_path()) {
            candidates.push(Candidate(from_text(name), used))
        } else if !leases.contains(name) {
            try evict(root, name, "entry is missing", mut state, mut notes)
        }
    }
    candidates.as_mut_slice().sort_unstable_by(fn(read left: Candidate, read right: Candidate): Ordering {
        match left.used.cmp(right.used) {
            Ordering.Equal => left.key.as_text().cmp(right.key.as_text()),
            other => other
        }
    })
    state.oldest = u64.MAX
    for candidate in candidates.as_slice() {
        let name = candidate.key.as_text()
        let used = seconds(candidate.used)
        if entry_expired(now, used, age) && !leases.contains(name) {
            let reason = format(f"unused for more than {age} days")
            try evict(root, name, reason.as_text(), mut state, mut notes)
        } else if used < state.oldest { state.oldest = used }
    }
    if budget != 0 && state.bytes > budget {
        let reason = format(f"over the {budget}-byte budget, least recently used")
        for retained in [false, true] {
            for candidate in candidates.as_slice() {
                if state.bytes <= budget { break }
                let name = candidate.key.as_text()
                if (name == keep) == retained && !leases.contains(name) {
                    try evict(root, name, reason.as_text(), mut state, mut notes)
                }
            }
        }
    }
    notes
}
