import alloc.string.{ String, from_text }
import alloc.vec.{ List, new, with_capacity }
import core.text.{ Text, from_utf8 }
import std.{ env, fs, io, process }
import std.ffi.os_str_from_text
import std.io.{ ErrorKind, Reader, Writer }
import std.macros.format
import std.path.{ Path, PathBuf, path_buf_from_bytes }
import std.time.SystemTime
import super.super.sha256.Sha256
import super.mapping.{ Mapping, snapshot }
import super.{ ArtifactInput, BlobError, CacheArtifact, ClearError, ENTRY_BODY_BYTES, ENTRY_RECORD_BYTES, StoreLimits, acquire_build_lease, blob_digest, blob_directory, clear_result, clear_store, commit_project, entry_directory, invalidate_entry, io_result, map_cached_entry, map_entry, marker, materialize_entry, prune_store, publish_batch, read_blob, read_entry, try_begin_maintenance, write_artifact, write_blob, write_entry }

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
