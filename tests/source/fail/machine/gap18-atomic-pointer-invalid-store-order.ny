// expect-error: type 4:45 invalid ordering for atomic store
static POINTER: core.sync.atomic.AtomicPtr<i32> = core.sync.atomic.AtomicPtr<i32>.new(core.ptr.null_mut<i32>())
fn main(): i32 {
    POINTER.store(core.ptr.null_mut<i32>(), core.sync.atomic.Ordering.Acquire)
    0
}
