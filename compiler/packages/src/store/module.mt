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

const ENTRY_DIGEST_END: usize = 65
const ENTRY_BODY_BYTES: usize = ENTRY_DIGEST_END + 8
pub const ENTRY_RECORD_BYTES: usize = ENTRY_BODY_BYTES + 64
const ENTRY_VERSION: u8 = 1
const EXECUTABLE_ENTRY_VERSION: u8 = 2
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
    var record = [0u8; ENTRY_RECORD_BYTES]
    record[0] = if executable { EXECUTABLE_ENTRY_VERSION } else { ENTRY_VERSION }
    {
        var destination = mut record[1..ENTRY_DIGEST_END]
        destination.copy_from_slice(digest.as_bytes())
    }
    {
        let size = size.to_be_bytes()
        var destination = mut record[ENTRY_DIGEST_END..ENTRY_BODY_BYTES]
        destination.copy_from_slice(size)
    }
    let checksum = entry_checksum(key, record[..ENTRY_BODY_BYTES])
    {
        var destination = mut record[ENTRY_BODY_BYTES..]
        destination.copy_from_slice(checksum.as_bytes())
    }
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
    if data.len() != ENTRY_RECORD_BYTES || (data[0] != ENTRY_VERSION && data[0] != EXECUTABLE_ENTRY_VERSION) {
        throw BlobError.Corrupt
    }
    let checksum = entry_checksum(key, data[..ENTRY_BODY_BYTES])
    if checksum.as_bytes() != data[ENTRY_BODY_BYTES..] { throw BlobError.Corrupt }
    let digest = match from_utf8(data[1..ENTRY_DIGEST_END]) {
        success(text) => text,
        failure(_) => throw BlobError.Corrupt
    }
    if !valid_sha256_hex(digest) { throw BlobError.Corrupt }
    var size = 0u64
    for byte in data[ENTRY_DIGEST_END..ENTRY_BODY_BYTES] { size = (size << 8u64) | byte as u64 }
    present(EntryRecord(from_text(digest), size, data[0] == EXECUTABLE_ENTRY_VERSION))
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

@test
fn entry_recovery(): Unit throws BlobError {
    let pid = process.id()
    let root = std.env.temp_dir().join(format(f"mettle-entry-recovery-{pid}"))
    let first = blob_digest([1u8])
    let key = first.as_text()
    assert((try read_entry(root, key, 2usize)).is_none(), "absent entry must be a miss")
    assert(!(try io_result(capture fs.try_exists(root))), "entry miss created the store")
    match take capture read_entry(root, "../entries", 2usize) {
        failure(BlobError.InvalidKey) => (),
        _ => assert(false, "invalid key was not rejected")
    }
    let digest = try write_entry(root, key, [0u8, 255u8])
    let result = (try read_entry(root, key, 2usize)).or_panic()
    assert(result.digest.as_text() == digest.as_text() && result.bytes.as_slice() == [0u8, 255u8],
        "entry did not return its verified blob")
    match take capture read_entry(root, key, 1usize) {
        failure(BlobError.TooLarge) => (),
        _ => assert(false, "entry exceeded the reader's byte limit")
    }
    let path = entry_directory(root, key).join(key)
    let record = try io_result(capture fs.read_bytes(path))
    let other = blob_digest([2u8])
    let other_directory = entry_directory(root, other.as_text())
    try io_result(capture fs.create_dir_all(other_directory))
    try io_result(capture fs.write(other_directory.join(other.as_text()), record.as_slice()))
    match take capture read_entry(root, other.as_text(), 2usize) {
        failure(BlobError.Corrupt) => (),
        _ => assert(false, "a valid record was accepted for the wrong key")
    }
    let blob = blob_directory(root, digest.as_text()).join(digest.as_text())
    try io_result(capture fs.remove_file(blob))
    assert((try read_entry(root, key, 2usize)).is_none(), "evicted blob must produce a miss")
    assert(!(try io_result(capture fs.try_exists(path))), "a missing blob retained its invalid entry")
    let _ = try write_entry(root, key, [0u8, 255u8])
    try io_result(capture fs.remove_file(blob))
    try io_result(capture fs.write(blob, [0u8, 254u8]))
    match take capture read_entry(root, key, 2usize) {
        failure(BlobError.Corrupt) => (),
        _ => assert(false, "entry recovered an unverified blob")
    }
    assert(!(try io_result(capture fs.try_exists(path))), "a corrupt blob retained its invalid entry")
    try io_result(capture fs.write(path, record.as_slice()[..ENTRY_BODY_BYTES]))
    match take capture read_entry(root, key, 2usize) {
        failure(BlobError.Corrupt) => (),
        _ => assert(false, "truncated entry was not rejected")
    }
    try io_result(capture fs.remove_dir_all(root))
}

@test
fn artifact_materialization(): Unit throws BlobError {
    let pid = process.id()
    let directory = env.temp_dir().join(format(f"mettle-artifact-materialization-{pid}"))
    try io_result(capture fs.create_dir(directory))
    let root = directory.join("cache")
    let source = directory.join("source")
    let destination = directory.join("output")
    let identity = blob_digest([1u8])
    let key = identity.as_text()
    var payload = [42u8; 65537]
    payload[65536] = 17u8
    try io_result(capture fs.write(source, payload))
    assert(!(try materialize_entry(root.as_path(), key, destination.as_path())), "uncached artifact was a hit")
    let digest = try write_artifact(root.as_path(), key, source.as_path(), true)
    assert((try materialize_entry(root.as_path(), key, destination.as_path())), "stored artifact was not materialized")
    let mode = (try io_result(capture fs.metadata(destination))).permissions().mode()
    let output = try io_result(capture fs.read_bytes(destination))
    assert(mode == 493u32 && output.as_slice() == payload[..], "artifact contents or executable mode changed")
    try io_result(capture fs.write(destination, [7u8]))
    let blob = blob_directory(root.as_path(), digest.as_text()).join(digest.as_text())
    assert((try io_result(capture fs.metadata(blob))).len() == 65537u64, "materialization exposed the shared blob")
    try io_result(capture fs.remove_file(blob))
    payload[65536] = 18u8
    try io_result(capture fs.write(blob, payload))
    match take capture materialize_entry(root.as_path(), key, destination.as_path()) {
        failure(BlobError.Corrupt) => (),
        _ => assert(false, "same-size corruption was materialized")
    }
    let original = try io_result(capture fs.read_bytes(destination))
    assert(original.as_slice() == [7u8], "a failed cache hit replaced an existing output")
    try io_result(capture fs.remove_dir_all(directory))
}

@test
fn shipped_mapping_and_staged_batch(): Unit throws BlobError {
    let pid = process.id()
    let directory = env.temp_dir().join(format(f"mettle-store-batch-{pid}"))
    let root = directory.join("local")
    let shipped_root = directory.join("shipped")
    let shipped = present(shipped_root.to_path_buf())
    let first = blob_digest([1u8])
    let second = blob_digest([2u8])
    let digest = try write_entry(shipped_root.as_path(), first.as_text(), [42u8, 43u8])
    let entry = entry_directory(shipped_root.as_path(), first.as_text()).join(first.as_text())
    let before = (try io_result(capture fs.metadata(entry))).modified()
    let mapped = (try map_cached_entry(root.as_path(), shipped, first.as_text(), 2usize)).or_panic()
    assert(mapped.bytes() == [42u8, 43u8] && !(try io_result(capture fs.try_exists(root))), "shipped lookup changed the local store")
    assert((try io_result(capture fs.metadata(entry))).modified() == before, "shipped lookup refreshed a read-only entry")
    let blob = blob_directory(shipped_root.as_path(), digest.as_text()).join(digest.as_text())
    let file = try io_result(capture fs.open(blob))
    try io_result(capture file.set_permissions(fs.permissions_from_mode(384u32)))
    let vacant = [0u8; 0]
    try io_result(capture fs.write(blob, vacant))
    assert(mapped.bytes() == [42u8, 43u8], "a mapped snapshot changed after truncating the cached blob")
    try io_result(capture fs.write(blob, [42u8, 43u8]))

    let _ = try write_entry(root.as_path(), first.as_text(), [1u8])
    let failing = [
        CacheArtifact(from_text(first.as_text()), ArtifactInput.Bytes(new<u8>()), true),
        CacheArtifact(from_text(second.as_text()), ArtifactInput.File(directory.join("missing")), false)
    ]
    assert((capture publish_batch(root.as_path(), failing)).is_failure(), "staging a missing file succeeded")
    let original = (try read_entry(root.as_path(), first.as_text(), 1usize)).or_panic()
    assert(original.bytes.as_slice() == [1u8] && !original.executable, "an incomplete batch changed an existing entry")
    let successful = [CacheArtifact(from_text(first.as_text()), ArtifactInput.Bytes(new<u8>()), true)]
    let digests = try publish_batch(root.as_path(), successful)
    let empty = (try map_entry(root.as_path(), first.as_text(), 0usize)).or_panic()
    assert(empty.bytes().is_empty() && empty.executable && empty.digest.as_text() == digests[0].as_text(),
        "mapped empty entry lost its bytes or executable bit")
    let path = entry_directory(root.as_path(), first.as_text()).join(first.as_text())
    try io_result(capture fs.remove_file(path))
    try io_result(capture fs.write(path, [0u8]))
    match take capture map_cached_entry(root.as_path(), shipped, first.as_text(), 2usize) {
        failure(BlobError.Corrupt) => (),
        _ => assert(false, "an invalid local entry consulted the shipped store")
    }
    try io_result(capture fs.remove_dir_all(directory))
}

@test
fn working_set_eviction(): Unit throws BlobError {
    let pid = process.id()
    let directory = env.temp_dir().join(format(f"mettle-store-working-set-{pid}"))
    let root = directory.join("cache")
    let first_source = directory.join("first")
    let second_source = directory.join("second")
    try io_result(capture fs.create_dir_all(first_source))
    try io_result(capture fs.create_dir_all(second_source))
    let shared_key = blob_digest([1u8])
    let retained = blob_digest([2u8])
    let expendable = blob_digest([3u8])
    let shared_keys = [from_text(shared_key.as_text())]
    let retained_keys = [from_text(retained.as_text())]
    let limits = StoreLimits(0, 0)
    let _ = try write_entry(root.as_path(), shared_key.as_text(), [17u8])
    let _ = try write_entry(root.as_path(), retained.as_text(), [17u8])
    let _ = try commit_project(root.as_path(), "first", first_source.as_path(), shared_keys, limits, "")
    let _ = try commit_project(root.as_path(), "second", second_source.as_path(), shared_keys, limits, "")
    let _ = try commit_project(root.as_path(), "first", first_source.as_path(), retained_keys, limits, "")
    assert((try read_entry(root.as_path(), shared_key.as_text(), 1usize)).is_present(), "one release evicted another project's claim")
    {
        let _lease = try io_result(capture acquire_build_lease(root.as_path(), shared_key.as_text()))
        try io_result(capture fs.remove_dir(second_source))
        let _ = try commit_project(root.as_path(), "first", first_source.as_path(), retained_keys, limits, "")
        assert((try read_entry(root.as_path(), shared_key.as_text(), 1usize)).is_present(), "claim release evicted a leased entry")
    }
    let removed = try prune_store(root.as_path(), limits, "")
    assert(removed.len() == 1 && (try read_entry(root.as_path(), shared_key.as_text(), 1usize)).is_none(),
        "the unclaimed entry survived or its shared blob was evicted")
    assert((try read_entry(root.as_path(), retained.as_text(), 1usize)).is_present(), "lease release removed a shared blob")

    let _ = try write_entry(root.as_path(), expendable.as_text(), [99u8])
    try io_result(capture fs.remove_file(root.join("accounting/state")))
    let _ = try prune_store(root.as_path(), StoreLimits(ENTRY_RECORD_BYTES as u64 + 1, 0), retained.as_text())
    assert((try read_entry(root.as_path(), retained.as_text(), 1usize)).is_present() &&
        (try read_entry(root.as_path(), expendable.as_text(), 1usize)).is_none(), "recovered accounting did not retain the budget keep key")
    let old_entry = entry_directory(root.as_path(), retained.as_text()).join(retained.as_text())
    let file = try io_result(capture fs.open(old_entry))
    try io_result(capture file.set_modified(std.time.unix_epoch()))
    let _ = try prune_store(root.as_path(), StoreLimits(0, 1), "")
    assert((try read_entry(root.as_path(), retained.as_text(), 1usize)).is_none(), "age pruning retained an expired entry")
    try io_result(capture fs.remove_dir_all(directory))
}

@test
fn store_clean_respects_leases_and_sources(): Unit throws ClearError {
    let pid = process.id()
    let directory = env.temp_dir().join(format(f"mettle-store-clear-{pid}"))
    try clear_result(capture fs.create_dir(directory))
    let cache = directory.join("cache")
    let root = cache.as_path()
    let empty = try clear_store(root, false)
    assert(empty.entries == 0 && !(try clear_result(capture fs.try_exists(root))), "clean created an absent store")
    let key = blob_digest([1u8])
    let digest = match take capture write_entry(root, key.as_text(), [9u8]) {
        success(digest) => take digest,
        failure(_) => panic("cannot store the cache fixture")
    }
    let lease = try clear_result(capture acquire_build_lease(root, key.as_text()))
    let usage = try clear_store(root, true)
    assert(usage.entries == 1 && usage.blobs == 1 && usage.bytes == ENTRY_RECORD_BYTES as u64 + 1,
        "dry-run usage did not count the physical entry and blob")
    match take capture clear_store(root, false) {
        failure(ClearError.Busy) => (),
        _ => assert(false, "clean did not reject a live build")
    }
    let blob = blob_directory(root, digest.as_text()).join(digest.as_text())
    assert((try clear_result(capture fs.try_exists(blob))), "dry run or rejected clean removed a live blob")
    core.mem.drop(take lease)
    let sources = root.join("sources/git")
    try clear_result(capture fs.create_dir_all(sources))
    let sentinel = sources.join("keep")
    try clear_result(capture fs.write(sentinel, [3u8]))
    let removed = try clear_store(root, false)
    assert(removed.entries == usage.entries && removed.bytes == usage.bytes, "clean and dry run disagree")
    assert((try clear_store(root, true)).blobs == 0 && (try clear_result(capture fs.try_exists(sentinel))),
        "clean removed its source cache or failed to remove the build artifacts")
    try clear_result(capture fs.remove_dir_all(root.join("sources")))
    let _ = try clear_store(root, false)
    assert(!(try clear_result(capture fs.try_exists(root))), "an empty artifact store was not removed")
    try clear_result(capture fs.create_dir(cache))
    let foreign = root.join("keep")
    try clear_result(capture fs.write(foreign, [4u8]))
    match take capture clear_store(root, false) {
        failure(ClearError.NotStore) => (),
        _ => assert(false, "an unrelated directory passed the store check")
    }
    assert((try clear_result(capture fs.try_exists(foreign))), "clean removed an unrelated file")
    try clear_result(capture fs.remove_dir_all(directory))
}

@test
fn entry_replacement(): Unit throws BlobError {
    let pid = process.id()
    let root = std.env.temp_dir().join(format(f"mettle-entry-replacement-{pid}"))
    let identity = blob_digest([1u8])
    let key = identity.as_text()
    let lease = try io_result(capture acquire_build_lease(root, key))
    let _ = try write_entry(root, key, [42u8])
    let replacement = blob_digest([43u8])
    let blocked = blob_directory(root, replacement.as_text()).join(replacement.as_text())
    try io_result(capture fs.create_dir_all(blocked))
    match take capture write_entry(root, key, [43u8]) {
        failure(BlobError.Io(_)) => (),
        _ => assert(false, "publication through a blocked blob path must fail")
    }
    let original = (try read_entry(root, key, 1usize)).or_panic()
    assert(original.bytes.as_slice() == [42u8], "failed publication changed the prior entry")
    {
        let maintenance = (try io_result(capture try_begin_maintenance(root))).or_panic()
        let live = try io_result(capture maintenance.live_keys())
        assert(live.len() == 1 && live[0].as_text() == key, "entry write interfered with the build lease")
    }
    try io_result(capture fs.remove_dir(blocked))
    let _ = try write_entry(root, key, [43u8])
    let updated = (try read_entry(root, key, 1usize)).or_panic()
    assert(updated.bytes.as_slice() == [43u8], "entry was not replaced")
    assert(!(try invalidate_entry(root.as_path(), key, original.digest.as_text())), "stale invalidation removed a replacement")
    assert((try invalidate_entry(root.as_path(), key, updated.digest.as_text())), "invalidating an observed entry did not remove it")
    assert((try read_entry(root, key, 1usize)).is_none(), "an invalidated entry remained readable")
    core.mem.drop(take lease)
    try io_result(capture fs.remove_dir_all(root))
}

@test
fn blob_read_integrity(): Unit throws BlobError {
    let pid = process.id()
    let root = std.env.temp_dir().join(format(f"mettle-blob-integrity-{pid}"))
    let payload = [0u8, 255u8, 10u8]
    let digest = blob_digest(payload)
    let missing = try read_blob(root, digest.as_text(), 3usize)
    assert(missing.is_none(), "absent blob must be a miss")
    assert(!(try io_result(capture fs.try_exists(root))), "reading a miss created the store")
    match take capture read_blob(root, "../blobs", 3usize) {
        failure(BlobError.InvalidDigest) => (),
        _ => assert(false, "invalid digest was not rejected")
    }
    let stored = try write_blob(root, payload)
    assert(stored.as_text() == digest.as_text(), "wrong content address")
    let result = try read_blob(root, stored.as_text(), 3usize)
    assert(result.or_panic().as_slice() == payload, "blob changed on round trip")
    match take capture read_blob(root, stored.as_text(), 2usize) {
        failure(BlobError.TooLarge) => (),
        _ => assert(false, "oversize blob was not rejected")
    }
    let path = blob_directory(root, digest.as_text()).join(digest.as_text())
    try io_result(capture fs.remove_file(path))
    try io_result(capture fs.write(path, [0u8, 254u8, 10u8]))
    match take capture read_blob(root, stored.as_text(), 3usize) {
        failure(BlobError.Corrupt) => (),
        _ => assert(false, "same-length corruption was not detected")
    }
    let _ = try write_blob(root, payload)
    let repaired = try read_blob(root, stored.as_text(), 3usize)
    assert(repaired.or_panic().as_slice() == payload, "republishing did not repair the blob")
    try io_result(capture fs.remove_dir_all(root))
}

@test
fn blob_publication_failure(): Unit throws BlobError {
    let pid = process.id()
    let root = std.env.temp_dir().join(format(f"mettle-blob-publication-{pid}"))
    try io_result(capture fs.create_dir(root))
    let payload = "artifact".as_bytes()
    let digest = blob_digest(payload)
    let directory = blob_directory(root, digest.as_text())
    let destination = directory.join(digest.as_text())
    try io_result(capture fs.create_dir_all(destination))
    let marker = destination.join("keep")
    try io_result(capture fs.write(marker, [42u8]))
    let occupied = directory.join(format(f".{digest}.{pid}.0.tmp"))
    try io_result(capture fs.write(occupied, [17u8]))
    match take capture write_blob(root, payload) {
        failure(BlobError.Io(_)) => (),
        _ => assert(false, "blocked rename must fail")
    }
    let preserved = try io_result(capture fs.read_bytes(marker))
    assert(preserved.as_slice() == [42u8], "failed publication changed the destination")
    let untouched = try io_result(capture fs.read_bytes(occupied))
    assert(untouched.as_slice() == [17u8], "writer touched another staging file")
    let leaked = try io_result(capture fs.try_exists(directory.join(format(f".{digest}.{pid}.1.tmp"))))
    assert(!leaked, "failed publication left its staging file")
    try io_result(capture fs.remove_dir_all(root))
}

fn fail_with_build_lease(read root: Path, read key: Text): Unit throws io.Error {
    let _lease = try acquire_build_lease(root, key)
    throw io.from_kind(ErrorKind.InvalidData)
}

@test
fn lease_lifecycle(): Unit throws io.Error {
    let pid = process.id()
    let root = std.env.temp_dir().join(format(f"mettle-blob-leases-{pid}"))
    try fs.create_dir(root)
    let a = blob_digest([1u8])
    let b = blob_digest([2u8])
    let first = try acquire_build_lease(root, a.as_text())
    let second = try acquire_build_lease(root, a.as_text())
    match take capture fail_with_build_lease(root, b.as_text()) {
        success(_) => assert(false, "expected a failed build"),
        failure(error) => assert(error.kind().is(ErrorKind.InvalidData), "failed to acquire B")
    }
    core.mem.drop(take first)
    {
        let maintenance = (try try_begin_maintenance(root)).or_panic()
        assert((try try_begin_maintenance(root)).is_none(), "two maintenance guards overlapped")
        let live = try maintenance.live_keys()
        assert(live.len() == 1 && live[0].as_text() == a.as_text(),
            "maintenance must protect A but not failed build B")
    }
    let third = try acquire_build_lease(root, b.as_text())
    core.mem.drop(take second)
    {
        let maintenance = (try try_begin_maintenance(root)).or_panic()
        let live = try maintenance.live_keys()
        assert(live.len() == 1 && live[0].as_text() == b.as_text(), "reacquired B was not protected")
    }
    core.mem.drop(take third)
    {
        let maintenance = (try try_begin_maintenance(root)).or_panic()
        let live = try maintenance.live_keys()
        assert(live.is_empty(), "released build leases still prevent clean")
    }
    try fs.remove_dir_all(root)
}

@test
fn known_sha256_vectors(): Unit {
    let empty = blob_digest("".as_bytes())
    assert(empty.as_text() == "e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855",
        "wrong empty digest")
    let two_padding_blocks = blob_digest("abcdbcdecdefdefgefghfghighijhijkijkljklmklmnlmnomnopnopq".as_bytes())
    assert(two_padding_blocks.as_text() == "248d6a61d20638b8e5c026930c3e6039a33ce45964ff2167f6ecedd419db06c1",
        "wrong 56-byte digest")
    let bytes = [0u8; 64]
    let aligned = blob_digest(bytes)
    assert(aligned.as_text() == "f5a5fd42d16a20302798ef6ed309979b43003d2320d9f0e8ea9831a92759fb4b",
        "wrong 64-byte digest")
    var stream = Sha256()
    stream.update(bytes[..1])
    stream.update(bytes[1..])
    let split = stream.finish()
    assert(split.as_text() == aligned.as_text(), "splitting an update changed the digest")
}
