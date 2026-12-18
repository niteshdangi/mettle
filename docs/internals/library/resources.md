# Operating system resources

Track the resource kind and the obligation to close it separately from the numeric handle. A borrowed descriptor expires with its owner. A duplicate has its own close obligation even if both descriptors share a file offset.

On Windows the producing API determines whether a null or pseudo-handle is valid. The current-process pseudo-handle can have the same bits as a failure sentinel. Check the producing call before constructing an owner. Use the socket close operation for sockets.

## Descriptors, Windows handles and sockets

| Operation shape | Native ownership contract |
| --- | --- |
| `as_raw_fd`, `as_raw_handle`, `as_raw_socket` | Return a nonowning raw numeric/pointer value. It may be passed only to uses that preserve the owner's invariants. It cannot safely be closed, reconstructed as a second owner or retained beyond the resource lifetime merely because the number is Copy. |
| `as_fd(): BorrowedFd from self`, `as_handle`, `as_socket` | Return a lifetime-bearing resource view; no duplicate OS reference, allocation or transfer. Owner destruction is constrained by this loan. |
| unsafe `Borrowed*.borrow_raw(raw)` | Assert a valid open resource of the correct kind remains usable for the chosen region. No simultaneous close/ownership transfer may invalidate it. Wrapping a reused number does not recover the earlier resource's identity. |
| unsafe `Owned*.from_raw_*(raw)` and resource-specific `from_raw_*` | Transfer the live close obligation into the returned owner, including the correct resource-kind destructor. Caller must have that obligation and relinquish it; an OS failure sentinel cannot masquerade as a successful resource. |
| `into_raw_*(take owner)` | Suppress that owner's close, transfer the close obligation to the caller, and invalidate the source owner. No duplicate remains implicitly owned by the consumed value. |
| `try_clone`, `Borrowed*.try_clone_to_owned` | Fallibly duplicate the OS reference and return a new owner. Failure preserves the original reference/loan. File offsets, socket options and underlying kernel objects may remain shared. |
| owner-to-owner conversion | Move the resource when valid for the destination type; do not duplicate or close it in transit. A checked conversion failure returns its declared error/retained source, not a leaked resource. |

## Unix filesystem extensions

| Family | Argument/result and OS effect |
| --- | --- |
| `OpenOptionsExt.mode(mode)` | Set requested creation mode; it is filtered by process umask/OS rules and does not chmod an existing object. Default creation permissions remain ordinary read/write mode subject to umask. |
| `custom_flags(flags)` | Replace the previous extension flag set; combine with library-required flags, without allowing raw access-mode bits to override the explicit read/write/append contract. Unsupported flag combinations fail at open. |
| `PermissionsExt.from_mode`, `mode`, `set_mode` | Construct/read/change stored target mode bits without an OS call. Actual permission changes occur when that Permissions value is passed to the filesystem operation. |
| `MetadataExt` common fields | Return snapshot device/inode IDs, permission/type mode, link count, uid/gid, special-device ID, byte size, atime/mtime/ctime seconds and nanosecond components, preferred block size and allocated block count. ctime means status change, not creation. Block counts are OS accounting units, not `len / block_size`. |
| `FileTypeExt.is_block_device/is_char_device/is_fifo/is_socket` | Inspect the stored type bits, without opening the object or following a new path. |
| `DirEntryExt.ino` | Return the enumerated entry's inode identity where provided; it is not globally unique across devices or immune to reuse. |
| `symlink(read original, read link)` | Create a link storing the original native spelling, which may be relative or nonexistent. Do not open or canonicalize its target. |
| `chown(read path, uid?, gid?)`, `lchown`, `fchown(read fd, ...)` | Set only present owner/group IDs; absence leaves that ID unchanged. Path chown follows the final link; lchown does not; fchown names the live open resource. Permissions/security side effects follow the OS and can clear privilege bits. |
| `chroot(read path)` | Change the process root under OS privilege/namespace rules; no claim of sandbox completeness or automatic current-directory change. Existing open descriptors and other process state retain their OS effects. |

[Library contracts](../library.md)
