# Library contracts

Use these rules when implementing a library operation or lowering it to a compiler intrinsic. [API documentation](../api/README.md) describes the declarations available to callers. The tables here describe observable behavior for selected operation families.

| If the operation involves | Check |
| --- | --- |
| [Optional values and outcomes](library/values.md) | Which branch calls the callback and who owns the other payload? |
| [Scalars, slices and iterators](library/core.md) | Which inputs are valid and how far does evaluation advance? |
| [Allocation and collections](library/collections.md) | What survives a failed allocation or a move? |
| [Hosted services](library/hosted.md) | Can progress, partial output or an OS effect survive an error? |
| [Operating system resources](library/resources.md) | Who must close the resource? |
| [Machine operations](library/machine.md) | Which target features and operand widths are required? |

## Boundaries

`core` works without a host or heap. `alloc` adds operations that require an allocator. Hosted `std` services need the relevant operating system or runtime facilities. Check the [target profile](../reference/platforms.md) before assuming a service exists.

A native call and a foreign call may use different representations for the same logical value. At an [FFI boundary](../reference/ffi.md), check the calling convention, [layout](../reference/memory.md), lifetime and cleanup obligations independently. A pointer to an allocation does not identify the allocator that must release it.

[Compiler internals](README.md)
