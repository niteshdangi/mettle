module accounting;
module mapping;

import alloc.string.{ String, from_text }
import alloc.vec.{ List, new, with_capacity }
import core.text.{ Text, from_utf8 }
import std.{ env, fs, io, process }
import std.ffi.os_str_from_text
import std.io.{ ErrorKind, Reader, Writer }
import std.macros.format
import std.path.{ Path, PathBuf, path_buf_from_bytes }
import std.time.SystemTime
import super.sha256.Sha256
import self.mapping.{ Mapping, snapshot }

pub enum BlobError {
    InvalidDigest;
    InvalidKey;
    Corrupt;
    TooLarge;
    Io(io.Error);
    Cleanup(io.Error, io.Error)
}

pub type Entry { pub digest: String; pub bytes: List<u8>; pub executable: bool }
pub type MappedEntry { pub digest: String; pub executable: bool; mapping: Mapping }
pub enum ArtifactInput { File(PathBuf), Bytes(List<u8>) }
pub type CacheArtifact { pub key: String; pub input: ArtifactInput; pub executable: bool }
pub type CacheKey { hash: Sha256 }
pub type BuildLease { lock_file: fs.File }
pub type MaintenanceGuard { lease_directory: PathBuf; gate: fs.File }
pub copy type StoreUsage { pub entries: usize; pub blobs: usize; pub bytes: u64 }
pub copy type StoreLimits { pub bytes: u64; pub max_age_days: u64 }
pub enum ClearError { NotStore; Busy; Unexpected(PathBuf); Io(io.Error) }
copy enum Marker { Missing, Native, Foreign }

const MARKER_TEXT: read Text from static = "mettle-native-store 1\n"

extend CacheKey {
    pub init(read domain: Text) {
        var hash = Sha256()
        hash.update(domain.as_bytes())
        hash.update([0u8])
        self.hash = take hash
    }

    pub mut fn add(read field: [u8]): Unit {
        self.hash.update(field)
        self.hash.update([0u8])
    }

    pub take fn finish(): String {
        var hash = take self.hash
        hash.finish()
    }
}

extend MappedEntry {
    pub fn bytes(): read [u8] from self { self.mapping.bytes() }
}

pub fn cache_root(read configured: PathBuf?): PathBuf? {
    let path = if let present(path) = configured {
        if !path.is_empty() { present(path.to_path_buf()) } else { default_cache_root() }
    } else { default_cache_root() }
    let present(root) = path else { return none }
    if root.is_absolute() { return present(take root) }
    match take capture env.current_dir() {
        success(directory) => present(directory.join(root)),
        failure(_) => none
    }
}

fn default_cache_root(): PathBuf? {
    if let present(path) = env.var_os(os_str_from_text("METTLE_CACHE_DIR")) {
        if !path.as_bytes().is_empty() { return present(path_buf_from_bytes(path.as_bytes())) }
    }
    if let present(path) = env.var_os(os_str_from_text("XDG_CACHE_HOME")) {
        if !path.as_bytes().is_empty() { return present(path_buf_from_bytes(path.as_bytes()).join("mettle")) }
    }
    if let present(path) = env.var_os(os_str_from_text("HOME")) {
        if !path.as_bytes().is_empty() { return present(path_buf_from_bytes(path.as_bytes()).join(".cache/mettle")) }
    }
    none
}

pub fn io_result<T>(take result: Outcome<T, io.Error>): T throws BlobError {
    match take result {
        success(value) => value,
        failure(error) => throw BlobError.Io(error)
    }
}

fn open_lock_file(read path: Path, create: bool): fs.File throws io.Error {
    var options = fs.open_options()
    options.set_read(true)
    options.set_write(true)
    options.set_create(create)
    options.set_mode(384u32)
    let file = try options.open(path)
    if !(try file.metadata()).is_file() { throw io.from_kind(ErrorKind.InvalidData) }
    file
}

fn open_coordination(read root: Path): (PathBuf, fs.File) throws io.Error {
    try fs.create_dir_all(root)
    let canonical = try fs.canonicalize(root)
    let gate = try open_lock_file(canonical.join("native-store.lock"), true)
    (canonical, gate)
}

fn marker(read root: Path): Marker throws io.Error {
    let path = root.join("VERSION")
    let info = match take capture fs.symlink_metadata(path) {
        success(metadata) => metadata,
        failure(error) => {
            if error.kind().is(ErrorKind.NotFound) { return Marker.Missing }
            throw error
        }
    }
    if !info.is_file() || info.len() != MARKER_TEXT.len() as u64 { return Marker.Foreign }
    let bytes = try fs.read_bytes(path)
    if bytes.as_slice() == MARKER_TEXT.as_bytes() { Marker.Native } else { Marker.Foreign }
}

fn create_marker(read root: Path): Unit throws io.Error {
    let path = root.join("VERSION")
    let (temporary, file) = try staging_file(root, "version")
    match take capture publish(temporary, path, take file, MARKER_TEXT.as_bytes()) {
        success(_) => (),
        failure(error) => {
            let _ = capture fs.remove_file(temporary)
            throw take error
        }
    }
}

fn lock_for_write(read root: Path): (PathBuf, fs.File) throws io.Error {
    loop {
        let (canonical, gate) = try open_coordination(root)
        try gate.lock_shared()
        if (try gate.metadata()).permissions().readonly() { continue }
        match try marker(canonical.as_path()) {
            Marker.Native => { return (take canonical, take gate) },
            Marker.Foreign => throw io.from_kind(ErrorKind.InvalidData),
            Marker.Missing => ()
        }
        try gate.unlock()
        try gate.lock()
        if (try gate.metadata()).permissions().readonly() { continue }
        match try marker(canonical.as_path()) {
            Marker.Native => (),
            Marker.Foreign => throw io.from_kind(ErrorKind.InvalidData),
            Marker.Missing => try create_marker(canonical.as_path())
        }
        return (take canonical, take gate)
    }
}

pub fn acquire_build_lease(read root: Path, read key: Text): BuildLease throws io.Error {
    if !valid_sha256_hex(key) { throw io.from_kind(ErrorKind.InvalidInput) }
    let (canonical, _gate) = try lock_for_write(root)
    let _publish = try lock_publication(canonical.as_path())
    let directory = canonical.join("native-leases")
    try fs.create_dir_all(directory)
    let key_file = try open_lock_file(directory.join(key), true)
    try key_file.lock_shared()
    BuildLease(key_file)
}

pub fn try_begin_maintenance(read root: Path): MaintenanceGuard? throws io.Error {
    let (canonical, gate) = try open_coordination(root)
    match take capture gate.try_lock() {
        success(_) => if (try gate.metadata()).permissions().readonly() { none }
            else { present(MaintenanceGuard(canonical.join("native-leases"), gate)) },
        failure(fs.TryLockError.WouldBlock) => none,
        failure(fs.TryLockError.Error(error)) => throw error
    }
}

extend MaintenanceGuard {
    pub fn live_keys(): List<String> throws io.Error {
        try live_keys(self.lease_directory.as_path())
    }
}

fn live_keys(read directory: Path): List<String> throws io.Error {
    var live = new<String>()
    let present(iterator) = try open_directory(directory) else { return live }
    var entries = take iterator
    while let present(entry) = try entries.next_entry() {
        let name = entry.file_name()
        if let present(key) = name.to_str() {
            if valid_sha256_hex(key) {
                let path = entry.path()
                let file = try open_lock_file(path, false)
                match take capture file.try_lock() {
                    success(_) => { try fs.remove_file(path) },
                    failure(fs.TryLockError.WouldBlock) => { live.push(from_text(key)) },
                    failure(fs.TryLockError.Error(error)) => throw error
                }
            }
        }
    }
    live
}

pub fn blob_digest(read bytes: [u8]): String {
    var hash = Sha256()
    hash.update(bytes)
    hash.finish()
}

pub fn blob_directory(read root: Path, read digest: Text): PathBuf {
    root.join("blobs").join(digest.split_at(2usize).0)
}

pub fn valid_sha256_hex(read digest: Text): bool {
    let bytes = digest.as_bytes()
    if bytes.len() != 64usize { return false }
    for byte in bytes {
        if !(b'0' <= byte && byte <= b'9') && !(b'a' <= byte && byte <= b'f') { return false }
    }
    true
}

pub fn read_blob(read root: Path, read digest: Text, maximum_bytes: usize): List<u8>? throws BlobError {
    if !valid_sha256_hex(digest) { throw BlobError.InvalidDigest }
    let path = blob_directory(root, digest).join(digest)
    match take (try read_bounded_file(path, maximum_bytes)) {
        present(bytes) => {
            let actual = blob_digest(bytes.as_slice())
            if actual.as_text() != digest { throw BlobError.Corrupt }
            present(bytes)
        },
        none => none
    }
}

pub fn read_bounded_file(read path: Path, maximum_bytes: usize): List<u8>? throws BlobError {
    let present(file) = try open_regular(path) else { return none }
    present(try read_bounded(take file, maximum_bytes))
}

fn read_bounded(take file: fs.File, maximum_bytes: usize): List<u8> throws BlobError {
    let metadata = try io_result(capture file.metadata())
    if metadata.len() > maximum_bytes as u64 { throw BlobError.TooLarge }
    var bounded = file.`take`(maximum_bytes as u64)
    var bytes = new<u8>()
    let count = try io_result(capture bounded.read_to_end(mut bytes))
    if count == maximum_bytes {
        var extra = [0u8; 1]
        let count = try io_result(capture bounded.get_mut().read_some(mut extra))
        if count != 0usize { throw BlobError.TooLarge }
    }
    bytes
}

fn open_regular(read path: Path): fs.File? throws BlobError {
    match take capture fs.symlink_metadata(path) {
        success(metadata) => { if !metadata.is_file() { throw BlobError.Corrupt } },
        failure(error) => {
            if error.kind().is(ErrorKind.NotFound) { return none }
            throw BlobError.Io(error)
        }
    }
    let file = match take capture fs.open(path) {
        success(file) => file,
        failure(error) => {
            if error.kind().is(ErrorKind.NotFound) { return none }
            throw BlobError.Io(error)
        }
    }
    let metadata = try io_result(capture file.metadata())
    if !metadata.is_file() { throw BlobError.Corrupt }
    present(take file)
}

fn publish(read temporary: Path, read destination: Path, take file: fs.File, read bytes: [u8]): Unit throws io.Error {
    {
        var out = take file
        try out.write_all(bytes)
        try out.set_permissions(fs.permissions_from_mode(292u32))
        try out.sync_all()
    }
    try fs.rename(temporary, destination)
}

pub fn write_blob(read root: Path, read bytes: [u8]): String throws BlobError {
    let (canonical, _gate) = try io_result(capture lock_for_write(root))
    let _publish = try io_result(capture lock_publication(canonical.as_path()))
    try publish_blob(canonical.as_path(), bytes)
}

fn publish_blob(read root: Path, read bytes: [u8]): String throws BlobError {
    let digest = blob_digest(bytes)
    try publish_file(blob_directory(root, digest.as_text()), digest.as_text(), bytes)
    digest
}

pub fn publish_file(read directory: Path, read name: Text, read bytes: [u8]): Unit throws BlobError {
    let destination = directory.join(name)
    try io_result(capture fs.create_dir_all(directory))
    let (temporary, file) = try io_result(capture staging_file(directory, name))
    match take capture publish(temporary, destination, take file, bytes) {
        success(_) => (),
        failure(error) => { try discard_staging(temporary.as_path(), take error) }
    }
}

fn staging_file(read directory: Path, read name: Text): (PathBuf, fs.File) throws io.Error {
    let pid = process.id()
    var slot = 0usize
    var options = fs.open_options()
    options.set_write(true)
    options.set_create_new(true)
    options.set_mode(384u32)
    loop {
        let temporary = directory.join(format(f".{name}.{pid}.{slot}.tmp"))
        match take capture options.open(temporary) {
            success(file) => { return (take temporary, take file) },
            failure(error) => {
                if !error.kind().is(ErrorKind.AlreadyExists) { throw error }
                slot += 1usize
            }
        }
    }
}

fn discard_staging(read path: Path, take error: io.Error): Never throws BlobError {
    match take capture fs.remove_file(path) {
        success(_) => throw BlobError.Io(error),
        failure(cleanup) => throw BlobError.Cleanup(error, cleanup)
    }
}

// An entry is one text line, `file DIGEST SIZE x|- CHECKSUM`, with a fixed-width decimal size and a
// checksum over the key and everything before it.
const ENTRY_DIGEST_BEGIN: usize = 5
const ENTRY_DIGEST_END: usize = ENTRY_DIGEST_BEGIN + 64
const ENTRY_SIZE_BEGIN: usize = ENTRY_DIGEST_END + 1
const ENTRY_SIZE_END: usize = ENTRY_SIZE_BEGIN + 20
const ENTRY_FLAG: usize = ENTRY_SIZE_END + 1
const ENTRY_BODY_BYTES: usize = ENTRY_FLAG + 2
pub const ENTRY_RECORD_BYTES: usize = ENTRY_BODY_BYTES + 65
pub type EntryRecord { pub digest: String; pub size: u64; pub executable: bool }

fn entry_directory(read root: Path, read key: Text): PathBuf {
    root.join("entries").join(key.split_at(2usize).0)
}

pub fn entry_checksum(read key: Text, read body: [u8]): String {
    var hash = Sha256()
    hash.update(key.as_bytes())
    hash.update(body)
    hash.finish()
}

pub fn write_entry(read root: Path, read key: Text, read bytes: [u8]): String throws BlobError {
    if !valid_sha256_hex(key) { throw BlobError.InvalidKey }
    let (canonical, _gate) = try io_result(capture lock_for_write(root))
    let path = canonical.as_path()
    let _publish = try io_result(capture lock_publication(path))
    var index = try accounting.begin(path)
    let digest = try publish_blob(path, bytes)
    let record = EntryRecord(take digest, bytes.len() as u64, false)
    try publish_indexed_entry(path, key, record, mut index)
    try accounting.finish(path, index)
    record.digest
}

fn publish_indexed_entry(read root: Path, read key: Text, read entry: EntryRecord, mut index: accounting.State): Unit throws BlobError {
    let directory = root.join("entries")
    try publish_record(directory.as_path(), key, entry.digest.as_text(), entry.size, entry.executable)
    try accounting.record(root, key, entry, mut index)
}

pub fn publish_record(read entries: Path, read key: Text, read digest: Text, size: u64, executable: bool): Unit throws BlobError {
    if digest.len() != 64usize { throw BlobError.InvalidDigest }
    var record = [b' '; ENTRY_RECORD_BYTES]
    {
        var destination = mut record[..ENTRY_DIGEST_BEGIN]
        destination.copy_from_slice(b"file ")
    }
    {
        var destination = mut record[ENTRY_DIGEST_BEGIN..ENTRY_DIGEST_END]
        destination.copy_from_slice(digest.as_bytes())
    }
    var remaining = size
    var position = ENTRY_SIZE_END
    while position > ENTRY_SIZE_BEGIN {
        position -= 1usize
        record[position] = b'0' + (remaining % 10u64) as u8
        remaining = remaining / 10u64
    }
    record[ENTRY_FLAG] = if executable { b'x' } else { b'-' }
    let checksum = entry_checksum(key, record[..ENTRY_BODY_BYTES])
    {
        var destination = mut record[ENTRY_BODY_BYTES..ENTRY_RECORD_BYTES - 1usize]
        destination.copy_from_slice(checksum.as_bytes())
    }
    record[ENTRY_RECORD_BYTES - 1usize] = b'\n'
    try publish_file(entries.join(key.split_at(2usize).0).as_path(), key, record)
}

fn read_record(read root: Path, read key: Text): EntryRecord? throws BlobError {
    try read_record_in(root.join("entries").as_path(), key)
}

pub fn read_record_in(read entries: Path, read key: Text): EntryRecord? throws BlobError {
    if !valid_sha256_hex(key) { throw BlobError.InvalidKey }
    let path = entries.join(key.split_at(2usize).0).join(key)
    let record = match take capture read_bounded_file(path, ENTRY_RECORD_BYTES) {
        success(present(record)) => record,
        success(none) => { return none },
        failure(BlobError.TooLarge) => throw BlobError.Corrupt,
        failure(error) => throw error
    }
    let data = record.as_slice()
    if data.len() != ENTRY_RECORD_BYTES || read data[..ENTRY_DIGEST_BEGIN] != b"file " ||
        data[ENTRY_DIGEST_END] != b' ' || data[ENTRY_SIZE_END] != b' ' ||
        (data[ENTRY_FLAG] != b'x' && data[ENTRY_FLAG] != b'-') || data[ENTRY_FLAG + 1usize] != b' ' ||
        data[ENTRY_RECORD_BYTES - 1usize] != b'\n' {
        throw BlobError.Corrupt
    }
    let checksum = entry_checksum(key, data[..ENTRY_BODY_BYTES])
    if checksum.as_bytes() != data[ENTRY_BODY_BYTES..ENTRY_RECORD_BYTES - 1usize] { throw BlobError.Corrupt }
    let digest = match from_utf8(data[ENTRY_DIGEST_BEGIN..ENTRY_DIGEST_END]) {
        success(text) => text,
        failure(_) => throw BlobError.Corrupt
    }
    if !valid_sha256_hex(digest) { throw BlobError.Corrupt }
    var size = 0u64
    for byte in data[ENTRY_SIZE_BEGIN..ENTRY_SIZE_END] {
        if byte < b'0' || byte > b'9' { throw BlobError.Corrupt }
        size = size * 10u64 + (byte - b'0') as u64
    }
    present(EntryRecord(from_text(digest), size, data[ENTRY_FLAG] == b'x'))
}

pub fn invalidate_entry(read root: Path, read key: Text, read digest: Text): bool throws BlobError {
    if !valid_sha256_hex(key) { throw BlobError.InvalidKey }
    if !valid_sha256_hex(digest) { throw BlobError.InvalidDigest }
    try invalidate(root, key, digest)
}

fn invalidate(read root: Path, read key: Text, read digest: Text): bool throws BlobError {
    let gate = match take capture open_lock_file(root.join("native-store.lock"), false) {
        success(file) => take file,
        failure(error) => {
            if error.kind().is(ErrorKind.NotFound) { return false }
            throw BlobError.Io(take error)
        }
    }
    try io_result(capture gate.lock_shared())
    if (try io_result(capture gate.metadata())).permissions().readonly() { return false }
    match try io_result(capture marker(root)) {
        Marker.Native => (),
        _ => { return false }
    }
    let _publish = try io_result(capture lock_publication(root))
    match take capture read_record(root, key) {
        success(present(record)) => {
            if !digest.is_empty() {
                if record.digest.as_text() != digest { return false }
            } else if try valid_blob(root, record) { return false }
        },
        success(none) => { return false },
        failure(BlobError.Corrupt) => { if !digest.is_empty() { return false } },
        failure(error) => throw take error
    }
    var index = try accounting.begin(root)
    let (removed, _) = try accounting.delete_entry(root, key, mut index)
    try accounting.finish(root, index)
    removed
}

fn valid_blob(read root: Path, read record: EntryRecord): bool throws BlobError {
    let digest = record.digest.as_text()
    let path = blob_directory(root, digest).join(digest)
    var file = match take capture open_regular(path.as_path()) {
        success(present(file)) => take file,
        success(none) => { return false },
        failure(BlobError.Corrupt) => { return false },
        failure(error) => throw take error
    }
    if (try io_result(capture file.metadata())).len() != record.size { return false }
    var hash = Sha256()
    var remaining = record.size
    var buffer = [0u8; 65536]
    loop {
        let count = try io_result(capture file.read_some(mut buffer))
        if count == 0 { break }
        if count as u64 > remaining { return false }
        remaining -= count as u64
        hash.update(buffer[..count])
    }
    remaining == 0 && hash.finish().as_text() == digest
}

fn corrupt_lookup(read root: Path, read key: Text, writable: bool): Never throws BlobError {
    if writable { let _ = capture invalidate(root, key, "") }
    throw BlobError.Corrupt
}

fn lookup_record(read root: Path, read key: Text, writable: bool): EntryRecord? throws BlobError {
    match take capture read_record(root, key) {
        success(record) => take record,
        failure(BlobError.Corrupt) => try corrupt_lookup(root, key, writable),
        failure(error) => throw take error
    }
}

fn lookup_blob(read root: Path, read key: Text, read digest: Text, writable: bool): fs.File? throws BlobError {
    let path = blob_directory(root, digest).join(digest)
    match take capture open_regular(path.as_path()) {
        success(present(file)) => present(take file),
        success(none) => {
            if writable { let _ = capture invalidate(root, key, "") }
            none
        },
        failure(BlobError.Corrupt) => try corrupt_lookup(root, key, writable),
        failure(error) => throw take error
    }
}

pub fn read_entry(read root: Path, read key: Text, maximum_bytes: usize): Entry? throws BlobError {
    try read_local_entry(root, key, maximum_bytes, true)
}

fn read_local_entry(read root: Path, read key: Text, maximum_bytes: usize, touch: bool): Entry? throws BlobError {
    let present(record) = try lookup_record(root, key, touch) else { return none }
    let size = record.size
    if size > maximum_bytes as u64 { throw BlobError.TooLarge }
    let present(file) = try lookup_blob(root, key, record.digest.as_text(), touch) else { return none }
    let bytes = match take capture read_bounded(take file, size as usize) {
        success(bytes) => take bytes,
        failure(BlobError.TooLarge) => try corrupt_lookup(root, key, touch),
        failure(error) => throw take error
    }
    if bytes.len() as u64 != size || blob_digest(bytes.as_slice()).as_text() != record.digest.as_text() {
        try corrupt_lookup(root, key, touch)
    }
    if touch { touch_entry(root, key) }
    present(Entry(take record.digest, take bytes, record.executable))
}

fn touch_entry(read root: Path, read key: Text): Unit {
    match take capture fs.open(entry_directory(root, key).join(key)) {
        success(file) => { let _ = capture file.set_modified(SystemTime.now()) },
        failure(_) => ()
    }
}

pub fn read_cached_entry(read root: Path, read shipped: PathBuf?, read key: Text, maximum_bytes: usize): Entry? throws BlobError {
    match take (try read_entry(root, key, maximum_bytes)) {
        present(entry) => present(take entry),
        none => {
            if let present(directory) = shipped { return try read_local_entry(directory.as_path(), key, maximum_bytes, false) }
            none
        }
    }
}

fn map_local_entry(read root: Path, read key: Text, maximum_bytes: usize, touch: bool): MappedEntry? throws BlobError {
    let present(record) = try lookup_record(root, key, touch) else { return none }
    if record.size > maximum_bytes as u64 || record.size > isize.MAX as u64 { throw BlobError.TooLarge }
    let digest = record.digest.as_text()
    let present(file) = try lookup_blob(root, key, digest, touch) else { return none }
    var source = take file
    if (try io_result(capture source.metadata())).len() != record.size { try corrupt_lookup(root, key, touch) }
    let present(mapping) = try io_result(capture snapshot(mut source, record.size as usize)) else { try corrupt_lookup(root, key, touch) }
    let actual = blob_digest(mapping.bytes())
    if actual.as_text() != digest { try corrupt_lookup(root, key, touch) }
    if touch { touch_entry(root, key) }
    present(MappedEntry(take record.digest, record.executable, take mapping))
}

pub fn map_entry(read root: Path, read key: Text, maximum_bytes: usize): MappedEntry? throws BlobError {
    try map_local_entry(root, key, maximum_bytes, true)
}

pub fn map_cached_entry(read root: Path, read shipped: PathBuf?, read key: Text, maximum_bytes: usize): MappedEntry? throws BlobError {
    match take (try map_entry(root, key, maximum_bytes)) {
        present(entry) => present(take entry),
        none => {
            if let present(directory) = shipped { return try map_local_entry(directory.as_path(), key, maximum_bytes, false) }
            none
        }
    }
}

fn copy_artifact(mut source: fs.File, mut output: fs.File, maximum: u64): EntryRecord? throws io.Error {
    var hash = Sha256()
    var size = 0u64
    var bytes = [0u8; 65536]
    loop {
        let count = try source.read_some(mut bytes)
        if count == 0 { break }
        if count as u64 > maximum - size { return none }
        let chunk = bytes.split_at(count).0
        hash.update(chunk)
        try output.write_all(chunk)
        size += count as u64
    }
    present(EntryRecord(hash.finish(), size, false))
}

fn stage_blob(mut source: fs.File, take file: fs.File): EntryRecord throws io.Error {
    var output = take file
    let present(record) = try copy_artifact(mut source, mut output, u64.MAX) else {
        throw io.from_kind(ErrorKind.InvalidData)
    }
    try output.set_permissions(fs.permissions_from_mode(292u32))
    try output.sync_all()
    record
}

type StagedArtifact {
    path: PathBuf
    record: EntryRecord
    pending: bool

    drop { if self.pending { let _ = capture fs.remove_file(self.path) } }
}

fn stage_file(read scratch: Path, read source: Path): StagedArtifact throws BlobError {
    var input = try io_result(capture fs.open(source))
    if !(try io_result(capture input.metadata())).is_file() { throw BlobError.Io(io.from_kind(ErrorKind.InvalidInput)) }
    let (temporary, file) = try io_result(capture staging_file(scratch, "artifact"))
    let record = match take capture stage_blob(mut input, take file) {
        success(record) => take record,
        failure(error) => { try discard_staging(temporary.as_path(), take error) }
    }
    StagedArtifact(take temporary, take record, true)
}

fn write_staged(take file: fs.File, read bytes: [u8]): Unit throws io.Error {
    var output = take file
    try output.write_all(bytes)
    try output.set_permissions(fs.permissions_from_mode(292u32))
    try output.sync_all()
}

fn stage_bytes(read scratch: Path, read bytes: [u8]): StagedArtifact throws BlobError {
    let (temporary, file) = try io_result(capture staging_file(scratch, "artifact"))
    match take capture write_staged(take file, bytes) {
        success(_) => (),
        failure(error) => { try discard_staging(temporary.as_path(), take error) }
    }
    StagedArtifact(take temporary, EntryRecord(blob_digest(bytes), bytes.len() as u64, false), true)
}

fn lock_publication(read root: Path): fs.File throws io.Error {
    let guard = try open_lock_file(root.join("native-publish.lock"), true)
    try guard.lock()
    guard
}

fn install_staged(read root: Path, read key: Text, mut staged: StagedArtifact, executable: bool,
        mut index: accounting.State): Unit throws BlobError {
    let digest = staged.record.digest.as_text()
    let directory = blob_directory(root, digest)
    try io_result(capture fs.create_dir_all(directory))
    try io_result(capture fs.rename(staged.path, directory.join(digest)))
    staged.pending = false
    let record = EntryRecord(from_text(digest), staged.record.size, executable)
    try publish_indexed_entry(root, key, record, mut index)
}

pub fn write_artifact(read root: Path, read key: Text, read source: Path, executable: bool): String throws BlobError {
    if !valid_sha256_hex(key) { throw BlobError.InvalidKey }
    let (canonical, _gate) = try io_result(capture lock_for_write(root))
    let directory = canonical.join("tmp")
    try io_result(capture fs.create_dir_all(directory))
    var staged = try stage_file(directory.as_path(), source)
    let path = canonical.as_path()
    let _publish = try io_result(capture lock_publication(path))
    var index = try accounting.begin(path)
    try install_staged(path, key, mut staged, executable, mut index)
    try accounting.finish(path, index)
    from_text(staged.record.digest.as_text())
}

pub fn publish_batch(read root: Path, read artifacts: [CacheArtifact]): List<String> throws BlobError {
    var digests = new<String>()
    if artifacts.is_empty() { return digests }
    for artifact in artifacts {
        if !valid_sha256_hex(artifact.key.as_text()) { throw BlobError.InvalidKey }
    }
    let (canonical, _gate) = try io_result(capture lock_for_write(root))
    let directory = canonical.join("tmp")
    try io_result(capture fs.create_dir_all(directory))
    var staged = with_capacity<StagedArtifact>(artifacts.len())
    for artifact in artifacts {
        match read artifact.input {
            ArtifactInput.File(path) => staged.push(try stage_file(directory.as_path(), path.as_path())),
            ArtifactInput.Bytes(bytes) => staged.push(try stage_bytes(directory.as_path(), bytes.as_slice()))
        }
    }
    let path = canonical.as_path()
    let _publish = try io_result(capture lock_publication(path))
    var state = try accounting.begin(path)
    for index in 0usize..artifacts.len() {
        let artifact = read artifacts[index]
        try install_staged(path, artifact.key.as_text(), mut staged[index], artifact.executable, mut state)
        digests.push(from_text(staged[index].record.digest.as_text()))
    }
    try accounting.finish(path, state)
    digests
}

pub fn commit_project(read root: Path, read project: Text, read source: Path, read keys: [String],
        limits: StoreLimits, read keep: Text): List<String> throws BlobError {
    if project.is_empty() { return new<String>() }
    if !keep.is_empty() && !valid_sha256_hex(keep) { throw BlobError.InvalidKey }
    for key in keys {
        if !valid_sha256_hex(key.as_text()) { throw BlobError.InvalidKey }
    }
    let (canonical, _gate) = try io_result(capture lock_for_write(root))
    let path = canonical.as_path()
    let _publish = try io_result(capture lock_publication(path))
    var index = try accounting.begin(path)
    try accounting.update_project(path, project, source, keys, limits.max_age_days)
    let live = try io_result(capture live_keys(path.join("native-leases").as_path()))
    let notes = try accounting.prune(path, limits, keep, live.as_slice(), false, mut index)
    try accounting.finish(path, index)
    notes
}

pub fn prune_store(read root: Path, limits: StoreLimits, read keep: Text): List<String> throws BlobError {
    if !keep.is_empty() && !valid_sha256_hex(keep) { throw BlobError.InvalidKey }
    let (canonical, gate) = try io_result(capture lock_for_write(root))
    let path = canonical.as_path()
    let notes = {
        let _publish = try io_result(capture lock_publication(path))
        var index = try accounting.begin(path)
        let live = try io_result(capture live_keys(path.join("native-leases").as_path()))
        let notes = try accounting.prune(path, limits, keep, live.as_slice(), true, mut index)
        try accounting.finish(path, index)
        notes
    }
    core.mem.drop(take gate)
    try io_result(capture sweep_staging(path))
    notes
}

fn sweep_staging(read root: Path): Unit throws io.Error {
    let gate = match take capture open_lock_file(root.join("native-store.lock"), false) {
        success(file) => take file,
        failure(error) => {
            if error.kind().is(ErrorKind.NotFound) { return }
            throw take error
        }
    }
    match take capture gate.try_lock() {
        success(_) => (),
        failure(fs.TryLockError.WouldBlock) => { return },
        failure(fs.TryLockError.Error(error)) => throw take error
    }
    if (try gate.metadata()).permissions().readonly() { return }
    let present(iterator) = try open_directory(root.join("tmp").as_path()) else { return }
    var entries = take iterator
    let now = SystemTime.now()
    while let present(entry) = try entries.next_entry() {
        let metadata = try entry.metadata()
        if !metadata.is_file() { continue }
        if let success(age) = capture now.duration_since(metadata.modified()) {
            if age.as_secs() > 3600u64 { try fs.remove_file(entry.path()) }
        }
    }
}

fn stage_verified(mut source: fs.File, take file: fs.File, read record: EntryRecord): bool throws io.Error {
    var output = take file
    let present(copied) = try copy_artifact(mut source, mut output, record.size) else { return false }
    if copied.size != record.size || copied.digest.as_text() != record.digest.as_text() { return false }
    let mode = if record.executable { 493u32 } else { 420u32 }
    try output.set_permissions(fs.permissions_from_mode(mode))
    try output.sync_all()
    true
}

pub fn materialize_entry(read root: Path, read key: Text, read destination: Path): bool throws BlobError {
    try materialize_local_entry(root, key, destination, true)
}

pub fn materialize_cached_entry(read root: Path, read shipped: PathBuf?, read key: Text, read destination: Path): bool throws BlobError {
    if try materialize_entry(root, key, destination) { return true }
    if let present(directory) = shipped { return try materialize_local_entry(directory.as_path(), key, destination, false) }
    false
}

fn materialize_local_entry(read root: Path, read key: Text, read destination: Path, touch: bool): bool throws BlobError {
    let present(record) = try lookup_record(root, key, touch) else { return false }
    let digest = record.digest.as_text()
    let present(input) = try lookup_blob(root, key, digest, touch) else { return false }
    var source = take input
    let metadata = try io_result(capture source.metadata())
    if !metadata.is_file() || metadata.len() != record.size { try corrupt_lookup(root, key, touch) }
    let present(parent) = destination.parent() else { throw BlobError.Io(io.from_kind(ErrorKind.InvalidInput)) }
    let directory = if parent.is_empty() { std.path.path_from_text(".") } else { parent }
    let (temporary, file) = try io_result(capture staging_file(directory, "mettle-cache"))
    match take capture stage_verified(mut source, take file, record) {
        success(true) => match take capture fs.rename(temporary, destination) {
            success(_) => {
                if touch { touch_entry(root, key) }
                true
            },
            failure(error) => { try discard_staging(temporary.as_path(), take error) }
        },
        success(false) => {
            try io_result(capture fs.remove_file(temporary))
            try corrupt_lookup(root, key, touch)
        },
        failure(error) => { try discard_staging(temporary.as_path(), take error) }
    }
}

pub fn open_directory(read directory: Path): fs.ReadDir? throws io.Error {
    match take capture fs.read_dir(directory) {
        success(entries) => present(take entries),
        failure(error) => {
            if error.kind().is(ErrorKind.NotFound) { return none }
            throw error
        }
    }
}

fn usage_under(read root: Path): (usize, u64) throws io.Error {
    let present(first) = try open_directory(root) else { return (0usize, 0u64) }
    var pending = new<fs.ReadDir>()
    pending.push(take first)
    var count = 0usize
    var bytes = 0u64
    while !pending.is_empty() {
        let depth = pending.len() - 1
        let present(entry) = try pending[depth].next_entry() else { let _ = pending.pop(); continue }
        let metadata = match take capture entry.metadata() {
            success(info) => info,
            failure(error) => {
                if error.kind().is(ErrorKind.NotFound) { continue }
                throw error
            }
        }
        if metadata.is_file() {
            count += 1
            bytes += metadata.len()
        } else if metadata.is_dir() {
            let path = entry.path()
            let present(directory) = try open_directory(path.as_path()) else { continue }
            pending.push(take directory)
        }
    }
    (count, bytes)
}

pub fn store_usage(read root: Path): StoreUsage throws io.Error {
    let entries = root.join("entries")
    let blobs = root.join("blobs")
    let (entry_count, entry_bytes) = try usage_under(entries.as_path())
    let (blob_count, blob_bytes) = try usage_under(blobs.as_path())
    StoreUsage(entry_count, blob_count, entry_bytes + blob_bytes)
}

fn clear_result<T>(take result: Outcome<T, io.Error>): T throws ClearError {
    match take result {
        success(value) => take value,
        failure(error) => throw ClearError.Io(error)
    }
}

fn clear_directory(read root: Path, read gate: fs.File): StoreUsage throws ClearError {
    let leases = root.join("native-leases")
    let live = try clear_result(capture live_keys(leases.as_path()))
    if !live.is_empty() { throw ClearError.Busy }
    let removed = try clear_result(capture store_usage(root))
    for name in ["entries", "blobs", "tmp", "native-leases", "roots", "accounting"] {
        let path = root.join(name)
        match take capture fs.remove_dir_all(path) {
            success(_) => (),
            failure(error) => {
                if !error.kind().is(ErrorKind.NotFound) { throw ClearError.Io(take error) }
            }
        }
    }
    var contents = try clear_result(capture fs.read_dir(root))
    var sources = false
    while let present(entry) = try clear_result(capture contents.next_entry()) {
        let name = entry.file_name()
        let basename = name.as_os_str()
        if basename.same(os_str_from_text("sources")) { sources = true }
        else if !basename.same(os_str_from_text("VERSION")) && !basename.same(os_str_from_text("native-store.lock")) &&
                !basename.same(os_str_from_text("native-publish.lock")) {
            throw ClearError.Unexpected(entry.path())
        }
    }
    let publish_lock = root.join("native-publish.lock")
    match take capture fs.remove_file(publish_lock) {
        success(_) => (),
        failure(error) => {
            if !error.kind().is(ErrorKind.NotFound) { throw ClearError.Io(take error) }
        }
    }
    if sources { return removed }
    let version = root.join("VERSION")
    let lock = root.join("native-store.lock")
    try clear_result(capture gate.set_permissions(fs.permissions_from_mode(256u32)))
    match take capture fs.remove_file(version) {
        success(_) => (),
        failure(error) => {
            try clear_result(capture gate.set_permissions(fs.permissions_from_mode(384u32)))
            throw ClearError.Io(take error)
        }
    }
    match take capture fs.remove_file(lock) {
        success(_) => (),
        failure(error) => {
            try clear_result(capture gate.set_permissions(fs.permissions_from_mode(384u32)))
            try clear_result(capture create_marker(root))
            throw ClearError.Io(take error)
        }
    }
    match take capture fs.remove_dir(root) {
        success(_) => (),
        failure(error) => {
            if !error.kind().is(ErrorKind.NotFound) {
                let _ = try clear_result(capture lock_for_write(root))
                throw ClearError.Io(take error)
            }
        }
    }
    removed
}

pub fn clear_store(read root: Path, dry_run: bool): StoreUsage throws ClearError {
    loop {
        match try clear_result(capture marker(root)) {
            Marker.Foreign => throw ClearError.NotStore,
            Marker.Missing => {
                match take (try clear_result(capture open_directory(root))) {
                    present(directory) => {
                        var entries = take directory
                        if (try clear_result(capture entries.next_entry())).is_present() { throw ClearError.NotStore }
                    },
                    none => ()
                }
                return StoreUsage(0, 0, 0)
            },
            Marker.Native => ()
        }
        if dry_run { return try clear_result(capture store_usage(root)) }
        let path = root.join("native-store.lock")
        let gate = match take capture open_lock_file(path.as_path(), true) {
            success(file) => take file,
            failure(error) => {
                if error.kind().is(ErrorKind.NotFound) { continue }
                throw ClearError.Io(take error)
            }
        }
        try clear_result(capture gate.lock())
        if (try clear_result(capture gate.metadata())).permissions().readonly() { continue }
        match try clear_result(capture marker(root)) {
            Marker.Native => { return try clear_directory(root, gate) },
            Marker.Foreign => throw ClearError.NotStore,
            Marker.Missing => { continue }
        }
    }
}
