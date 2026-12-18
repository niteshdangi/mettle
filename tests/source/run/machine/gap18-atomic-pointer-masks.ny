static POINTER: core.sync.atomic.AtomicPtr<i32> = core.sync.atomic.AtomicPtr<i32>.new(core.ptr.null_mut<i32>())
fn main(): i32 {
    let relaxed = core.sync.atomic.Ordering.Relaxed
    let null = core.ptr.null_mut<i32>()
    if POINTER.fetch_or(3usize, relaxed) != null { return 1 }
    if POINTER.fetch_and(!3usize, relaxed).addr() != 3usize { return 2 }
    if POINTER.fetch_xor(3usize, relaxed) != null { return 3 }
    if POINTER.load(relaxed).addr() != 3usize { return 4 }
    if POINTER.fetch_xor(3usize, relaxed).addr() != 3usize { return 5 }
    if !POINTER.load(relaxed).is_null() { return 6 }
    let changed = match POINTER.compare_exchange_weak(null, null, relaxed, relaxed) {
        success(old) => old.is_null(), failure(old) => old.is_null()
    }
    if !changed { return 7 }
    0
}
