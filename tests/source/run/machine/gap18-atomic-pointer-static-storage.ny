static POINTER: core.sync.atomic.AtomicPtr<i32> = core.sync.atomic.AtomicPtr<i32>.new(core.ptr.null_mut<i32>())
fn main(): i32 {
    let relaxed = core.sync.atomic.Ordering.Relaxed
    let acquire = core.sync.atomic.Ordering.Acquire
    let null = core.ptr.null_mut<i32>()
    let changed = match POINTER.compare_exchange(null, null, relaxed, acquire) {
        success(old) => old.is_null(), failure(_) => false
    }
    if changed && POINTER.load(relaxed).is_null() { 0 } else { 1 }
}
