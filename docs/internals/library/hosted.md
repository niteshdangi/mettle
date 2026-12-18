# Hosted services

A successful read or write can transfer fewer bytes than requested. Advance by the reported count before retrying. A zero-byte read into a nonempty buffer can signal end of stream. A failed operation cannot roll back bytes already delivered to another process.

Keep lexical path manipulation independent of filesystem lookup. In particular, simplifying a parent component across a symlink can change which file an operation reaches.

## Hosted prerequisites

| Profiles | Prerequisites and applicability |
| --- | --- |
| `linux-x64`, `linux-arm64` | Recorded installed kernel/libc, C startup, allocator, errno, descriptors, filesystem, clocks, pthread/TLS, process and socket services. A specific distribution or libc version is not inferred. |
| `android-arm64` | API 28/Bionic and NDK r27c; filesystem namespace, permissions, process execution and networking remain subject to the application sandbox. A denied operation is not an absent language capability. |
| `macos-arm64` | macOS 15/Xcode 16.2 baseline; Darwin filesystem, pthread/TLS, Mach clocks and sockets. Optional runtime readiness requires the selected reactor separately. |
| `windows-x64` | Windows 11 24H2/SDK 10.0.26100.0, compatible CRT/startup, wide filesystem/environment/process calls, Win32 threads/TLS, synchronization and Winsock initialization. Console and redirected output need distinct sink adapters. These are delivery prerequisites, not existing Windows std evidence. |
| `wasi32` | Preview 1 imports under wasi-sdk-25/Wasmtime 29.0.1; preopened directory capabilities, supplied arguments/environment, descriptor I/O, clock and random-access file imports. No baseline process spawning, host-environment mutation, general DNS/TCP/UDP, hosted threads or pthread TLS. Unsupported services must be diagnosed or return their declared `Unsupported` result, not be silently simulated. |
| `wasm32-core`, `cortex-m3` | No hosted std by default. Core and optional alloc remain usable. Embedder imports or board services require a separately selected hosted adapter; they do not manufacture a standard filesystem/process/thread environment. |

## Reader, Writer and seeking

| Native operation/signature shape | Required behavior |
| --- | --- |
| `Reader.read(mut self, buf: mut [u8]): usize throws Error` | Return `n` in `0..=buf.len`, initializing the reported prefix with bytes in stream order. The supplied slice is already valid initialized storage; a safe implementation cannot make it uninitialized. Short reads are successful. Zero for a nonempty buffer means no bytes available at this source's end, not a universal promise that a growable source never produces more. An empty buffer may return zero without examining the source. |
| `Writer.write(mut self, buf: read [u8]): usize throws Error` | Accept an ordered prefix of at most `buf.len` bytes, reporting its count. A short write is success. Zero on nonempty input indicates no progress, not successful delivery of the remaining bytes. The view is not retained after return. |
| `read_vectored(mut buffers)`, `write_vectored(read buffers)` | Behave as one read/write over the concatenation in slice order, allowing progress to stop inside a slice. Empty slices contribute no bytes. A default implementation may operate on only the first nonempty slice; no scatter/gather syscall or throughput guarantee is implied. |
| `read_exact(mut buf): Unit throws Error` | Retry interruptions and continue after short reads until the buffer is filled. Early EOF yields `UnexpectedEof`; other errors stop immediately. On failure, contents are still initialized but the filled extent is unspecified to the caller. Earlier input consumption is not restored. |
| `write_all(read bytes): Unit throws Error` | Retry interruptions and short writes, advancing only by confirmed counts. Nonempty zero-progress gives `WriteZero`. Failure may follow an externally visible prefix; retrying the whole original input can duplicate output. |
| `flush(mut self): Unit throws Error` | Submit this writer's buffered bytes through its underlying sink. It does not imply filesystem durability, remote receipt or flushing unrelated writers. An unbuffered sink may have no additional work. |
| `Seek.seek(mut self, from: take SeekFrom): u64 throws Error` | Position relative to start, current position or end with checked signed displacement. Negative or unrepresentable positions fail; positions beyond EOF may succeed without extending a file. Return the resulting absolute position. |
| `rewind`, `stream_position`, `seek_relative` | Rewind selects start zero; position queries do not consume bytes; relative seek changes position by the specified displacement. Buffered implementations account for unread buffered bytes and may satisfy relative seeks within their buffer. |
| `stream_len` | Determine length without intentionally changing final position on success. Intermediate seeks may occur; a failing seek can leave the position changed. Not every stream supports length/seek. |

## Buffer access and adapters

| Adapter | Ownership, state and completion |
| --- | --- |
| `BufferedReader.new(take reader)`, `with_capacity(capacity, take reader)` | Own source and bounded read-ahead storage; construction allocates but does not read. Capacity is at least the requested size; the default size is not a contract. `buffer()` lends unread bytes. `get_ref`/`get_mut` lend the inner source; direct inner I/O can bypass buffered bytes and must not be presented as coherent stream sequencing. `into_inner(take self)` discards unread buffered bytes and transfers the source. |
| `BufferedWriter.new(take writer)`, `with_capacity` | Own source and pending-output storage. Large writes may bypass buffering after earlier buffered bytes are drained. `buffer()` lends unwritten bytes; `get_mut` bypasses sequencing and does not secretly flush. `flush` drains buffer and invokes the inner writer's flush. |
| `BufferedWriter.into_inner(take self)` | Drain pending bytes before transferring writer. On failure return an `IntoInnerError` owning the still-live buffered writer plus the error; callers can recover/retry rather than lose ownership. Draining does not itself promise inner durability. |
| `into_parts(take self)` | Transfer writer and buffered byte storage without writing. If an inner write panicked, mark the buffer as `WriterPanicked`: external progress is unknown, although bytes can be recovered. Do not retry unknown-progress output automatically during unwind. |
| `BufferedWriter` destruction | Attempt ordinary buffered completion where allowed, ignore returned errors, and release owned state. It is not a substitute for explicit flush. A panicking writer must not cause blind replay of bytes whose written prefix is unknown. |
| `LineWriter` | Own writer; submit complete LF-terminated lines while allowing a trailing incomplete line to remain buffered. Flushing also submits that suffix. CR alone is not a trigger. The same ownership, recovery and partial-write rules apply. |
| `Cursor<T>` | Own storage/accessor `T` and a u64 position, initially zero regardless of existing length. Reads and seeks operate on that storage; fixed writable slices do not grow, growable byte owners may allocate and zero-fill a gap before a write. Position beyond EOF reads zero. Overflow/out-of-range seek fails; no invalid buffer view is created. |
| `Chain<A,B>` | Own/reborrow both readers; read A until its first nonempty-buffer EOF, then B, without merging resource identities. Empty-buffer calls alone must not switch permanently to B. |
| `Take<R>` | Own/reborrow reader and remaining u64 limit; read no more than that limit, decrement by actual progress and expose EOF when it reaches zero. `set_limit` changes allowance, not source position. |
| `Bytes<R>` | Own/reborrow source and yield per-byte outcomes; no mandatory buffer allocation. Errors are values, not termination disguised as EOF. |
| `empty`, `repeat(byte)`, `sink` | Empty always reads EOF, repeat fills requested bytes without EOF, sink accepts all offered bytes. No OS resource or heap allocation is required. |

## Path components and mutation

| Operations | Lexical result |
| --- | --- |
| `is_absolute`, `is_relative`, `has_root` | Unix rooted paths are absolute. Windows absolute paths require the appropriate prefix and root; `\name` can have a root without a drive, and `C:name` is drive-relative, not absolute. |
| `parent`, `file_name` | Parent removes the final component; roots/prefix-only paths have no parent. Normal final components are names; paths ending in unresolved `..` do not invent a filename. |
| `file_stem`, `extension` | Split a filename at its last dot; a leading dot alone does not create an extension. No dot means no extension; a final dot gives an empty extension. |
| `file_prefix` | Split before the first nonleading dot, retaining the leading-dot component of a dotfile. This differs from stem for multi-extension names. |
| `starts_with`, `ends_with`, `strip_prefix` | Compare complete normalized components, not arbitrary encoded-byte prefixes or filesystem identities. A failed strip returns its typed mismatch error. Returned suffix borrows the original path. |
| `join(read input)`, `push(read input)` | Join returns an allocated PathBuf; push mutates the owner. Insert a separator where needed. An absolute input replaces the base. Windows rooted-without-prefix input retains the base prefix, and a prefixed input replaces the base; verbatim-base joining applies the platform lexical normalization. |
| `pop` | Remove the last component if a parent exists; return whether removal occurred. It does not remove anything on disk. |
| `set_file_name`, `with_file_name` | Replace final name, or append where no final name exists. Input containing separators is path input, not a validated single component. |
| `set_extension`, `with_extension` | Replace the last extension, remove it for empty input, and fail to change when there is no filename. A separator in an extension is a programmer error and panics. |
| `add_extension`, `with_added_extension` | Append a dot and extension to an existing filename instead of replacing its old extension; empty extension leaves the name unchanged. Apply the same separator check. |

## Windows prefix and verbatim components

| Prefix kind | Recognition and payload |
| --- | --- |
| `Disk(letter)` | An ASCII letter followed by `:` at the beginning. It consumes those two units, even if a relative name immediately follows. |
| `UNC(server, share)` | Two leading separators, a nonempty server component, a separator and a nonempty share component. Either slash spelling is a separator. Incomplete ordinary UNC spelling does not manufacture a prefix. |
| `DeviceNS(device)` | Two leading separators, `.`, another separator, then one component as the device name. Either slash spelling is accepted in the introducer and component splitting. |
| `VerbatimDisk(letter)` | Literal `\\?\`, followed by an ASCII drive letter and `:`, with end-of-input or a slash/backslash immediately after the colon. The prefix ends at the colon. |
| `VerbatimUNC(server, share)` | Literal `\\?\UNC\`, with uppercase `UNC`, then server and share components split only at backslashes. This is lexical recognition; empty verbatim server/share components are not rejected here as they are for ordinary UNC. |
| `Verbatim(name)` | Literal `\\?\` followed by its first backslash-delimited component when the preceding two verbatim forms do not match. Thus `\\?\C:relative` has a generic verbatim prefix, not a VerbatimDisk prefix. |

## Filesystem names

| Operation | Results, failure and externally visible effects |
| --- | --- |
| `metadata`, `symlink_metadata` | Follow the final symlink versus inspect it. Return owned snapshots. Intermediate components are resolved by the OS. |
| `exists`, `Path.try_exists` | Follow the path; return false for a missing object/dangling symlink, propagate other errors. `Path.exists`, `is_file`, `is_dir`, `is_symlink` are convenience booleans that return false on failed inspection; they are not permission/existence proofs. |
| `canonicalize` | Resolve an existing path and symlinks to an absolute native PathBuf, failing if resolution fails. Windows can return an extended-length spelling; do not strip its prefix or feed it to a different parser as ordinary text. |
| `read_link` | Return owned stored link target, possibly relative and possibly nonexistent. It does not canonicalize against the link's parent. |
| `read`, `read_to_string`, `write` | Read a whole file into new owned bytes/validated UTF-8, or create/truncate and completely write supplied bytes. Retry interrupted byte transfer. Read allocation scales with actual bytes, not a trusted metadata size. Failed write can leave a created/truncated/partial file. |
| `copy(from,to): u64 throws Error` | Copy file contents and permission bits, replacing destination contents; return copied byte count. No atomic replacement, sparse-layout preservation, metadata completeness or source snapshot is implied. Aliased source/destination can truncate the source; check identity separately if required. Failure can leave a partial destination. |
| `rename(from,to)` | Rename/move according to the filesystem's namespace rules; an existing destination may be replaced where the OS permits. Cross-filesystem moves can fail; there is no hidden copy/delete fallback. Atomic namespace replacement on success does not make it durable or preserve handles by pathname. |
| `hard_link(from,to)` | Create another name for an existing object where allowed. It does not clone bytes or permit cross-filesystem linking automatically. Existing destination and unsupported object/filesystem cases fail. |
| `create_dir`, `create_dir_all` | Create one directory, or missing ancestor directories. The recursive form is not transactional, tolerates concurrently created needed directories, and can leave ancestors behind on failure. Empty recursive input is a no-op. |
| `remove_file`, `remove_dir` | Remove a name or an empty directory; reject incompatible cases according to the platform. Removing a name need not destroy an object still held open. |
| `remove_dir_all` | Recursively remove children without traversing symlink targets; removing a symlink removes the link, not its target. Partial deletion remains on failure. Concurrent mutation can cause failure, including a nonempty directory. The adapter must prevent symlink-replacement races from escaping the tree where the profile supplies the needed relative-handle operations; WASI Preview 1 does not establish that protection automatically. |
| `set_permissions`, `set_times`, `set_times_nofollow` | Change the named object, following the final symlink except for the explicit nofollow timestamp form. They are subject to permission/range/support errors and do not provide a multi-field transaction across separate calls. |

## Commands, children and termination

| Child operation | Ownership and progress |
| --- | --- |
| `id`, `try_wait` | Observe identifier or optional completion. A completed status can be returned repeatedly. IDs can be reused after OS lifetime ends and are not a permanent capability. |
| `wait(mut self)` | Close the Child's still-owned stdin endpoint before waiting, reap/obtain completion, and cache status. It does not close pipe ends moved out by the caller or prevent output-pipe deadlock if nobody drains them. |
| `kill(mut self)` | Request forced termination using the target mechanism; return an OS error if that request fails. It is not join/reap, does not kill a whole process tree and does not ensure graceful cleanup. |
| `wait_with_output(take self)` | Close owned stdin, drain owned stdout and stderr concurrently enough to avoid mutual pipe-capacity deadlock, wait and return owned bytes plus status. Capture can grow without bound. Failure need not return already captured output. |
| Child/stream destruction | Close owned handles, not implicitly kill and wait for the process. A child may outlive its handle; Unix reaping remains the caller's responsibility. Moving a pipe endpoint out transfers its close obligation. |

## Locks, conditions and barriers

| Facility and signature family | Required contract |
| --- | --- |
| `Mutex.new(take T)`, `lock(read self)` | Own T; lock returns an exclusive guard tied to self. Contended lock blocks. Unlock on guard drop publishes writes to a later successful acquisition. Guard is not Transferable where OS unlock affinity forbids it; Shareable access to a guard never grants mutation. |
| `try_lock` | Return guard, `WouldBlock`, or poison containing an acquired guard. It does not wait for availability. Poison is not loss of the payload. |
| `RwLock.read`/`write`, `try_read`/`try_write` | Multiple shared guards or one exclusive guard; same publication rules as lock acquisition/release. Scheduling priority between readers/writers is unspecified. Reentrant acquisition can deadlock. |
| `RwLockWriteGuard.downgrade(take guard)` | Atomically replace exclusive ownership by a read guard, without an intervening writer acquiring the lock. The old guard is consumed and must not unlock again. |
| `is_poisoned`, `clear_poison`, `PoisonError.get_ref/get_mut/into_inner` | Query advisory state, explicitly clear it, or inspect/recover the stored acquired guard/value. Clearing does not repair T. A false query is not a guarantee against later poison. |
| `get_mut(mut lock)`, `into_inner(take lock)` | Obtain exclusive T access or transfer T without locking, using the existing exclusive/owned authority. Poison remains an explicit result carrying the obtainable access/value. |
| `Condition.wait(take MutexGuard)` | Atomically release the associated mutex and wait; reacquire it before returning a guard or poison containing that guard. Spurious wakeups are allowed. Concurrent waits must use the same mutex; reject a conflicting live association before entering the OS wait. Sequential reuse with another mutex is allowed after all waits finish. |
| `wait_while`, timeout variants | Recheck predicate while holding the reacquired guard. Timeout status is a clock/wait observation, not proof the predicate is false. Repeated wakeups do not reset the total wait budget of a timeout-while call. |
| `notify_one`, `notify_all` | Wake eligible current waiters, without accumulating a future notification token and without transferring the mutex. Publish shared data through the mutex, not the notification alone. |
| `Barrier.new(n)`, `wait` | Reusable generations release participating threads once the generation's count is met; prior participant effects are visible after successful passage. One result per completed generation is designated leader. No cancellation removes a missing participant. |

## IP address classification

| Receiver and member | True exactly for |
| --- | --- |
| `Ipv4Addr.is_unspecified` | `0.0.0.0` |
| `Ipv4Addr.is_loopback` | `127.0.0.0/8` |
| `Ipv4Addr.is_private` | `10.0.0.0/8`, `172.16.0.0/12`, or `192.168.0.0/16` |
| `Ipv4Addr.is_link_local` | `169.254.0.0/16` |
| `Ipv4Addr.is_broadcast` | `255.255.255.255`; this is not a subnet-directed-broadcast calculation |
| `Ipv4Addr.is_multicast` | `224.0.0.0/4` |
| `Ipv4Addr.is_documentation` | `192.0.2.0/24`, `198.51.100.0/24`, or `203.0.113.0/24` |
| `Ipv6Addr.is_unspecified` | `::` |
| `Ipv6Addr.is_loopback` | `::1` |
| `Ipv6Addr.is_multicast` | `ff00::/8` |
| `Ipv6Addr.is_unique_local` | `fc00::/7` |
| `Ipv6Addr.is_unicast_link_local` | `fe80::/10`, including all values of the remaining 118 bits |
| `IpAddr.is_ipv4`, `IpAddr.is_ipv6` | The corresponding stored variant |

## TCP and UDP

| Operation family | Required effects |
| --- | --- |
| `TcpStream.connect(read addresses)` | Resolve and try candidates in order until one connects; return the first success or the final connection error. An empty candidate sequence is `InvalidInput`. Close unsuccessful attempt resources. No overall timeout is implicit. |
| `connect_timeout(read SocketAddr, timeout)` | Operate on one numeric endpoint; zero duration is `InvalidInput`. Bound the connection wait using a nonblocking connection and completion check or equivalent. Report actual connection failure, not success based on writability alone. |
| `TcpListener.bind(read addresses)` | Try candidate local endpoints until one binds; return first success or final error. Port zero requests OS port assignment; use `local_addr` to discover it. |
| `accept`, `incoming` | Accept into a new owned stream plus peer address; the listener remains usable. Incoming iteration yields owned stream outcomes and does not become permanently exhausted merely because one accept failed. |
| stream Reader/Writer, `peek(mut bytes)` | Ordered byte-stream semantics, partial transfer and EOF as for a reader. Peek copies available bytes without consuming them; repeated peeks can observe the same bytes. Flush does not acknowledge remote receipt. |
| `UdpSocket.bind`, `connect` | Bind a local datagram endpoint; connect selects a default peer and receive filtering, not a TCP handshake or delivery guarantee. Reconnecting need not discard all OS queued state. |
| `send_to`, `send`, `recv_from`, `recv` | Send one datagram or receive at most one. A receive buffer shorter than a datagram may discard its tail; zero length can be a valid empty datagram, not EOF. send_to resolves input and uses the selected endpoint rather than broadcasting to every resolved candidate. Failure may occur after a peer has observed data. |
| `peek_from`, `peek` | Observe one queued datagram and its source where applicable without removing it; truncation rules still apply to the supplied buffer. |
| `local_addr`, `peer_addr`, `take_error` | Observe endpoint state; unconnected peer queries fail. take_error retrieves and clears the pending socket error state, not an error history. |
| `try_clone` | Duplicate an owned reference to the same socket; options and traffic queues are shared. It does not create a new TCP connection or UDP port. |
| `shutdown(Read/Write/Both)` | Disable the requested connection half; write shutdown follows already accepted bytes with end-of-stream where supported. Repeated shutdown can succeed or report a platform error. Dropping one cloned handle need not close the connection while others own it. |

[Library contracts](../library.md)
