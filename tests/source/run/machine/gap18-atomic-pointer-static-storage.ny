static POINTER: core.sync.atomic.AtomicPtr<i32> = core.sync.atomic.AtomicPtr<i32>.new(core.ptr.null_mut<i32>())
static VALUE: i32 = 42
static mut TARGET: i32 = 43
static RELOCATED: core.sync.atomic.AtomicPtr<i32> = core.sync.atomic.AtomicPtr<i32>.new(core.ptr.from_ref(VALUE))
static MUT_RELOCATED: core.sync.atomic.AtomicPtr<i32> = core.sync.atomic.AtomicPtr<i32>.new(core.ptr.from_mut(TARGET))
fn main(): i32 {
    let relaxed = core.sync.atomic.Ordering.Relaxed
    let acquire = core.sync.atomic.Ordering.Acquire
    let null = core.ptr.null_mut<i32>()
    let target = unsafe { core.ptr.from_mut(TARGET) }
    let changed = match POINTER.compare_exchange(null, null, relaxed, acquire) {
        success(old) => old.is_null(), failure(_) => false
    }
    if !changed || !POINTER.load(relaxed).is_null() { return 1 }
    POINTER.store(target, core.sync.atomic.Ordering.Release)
    if POINTER.swap(null, relaxed) != target { return 2 }
    if !POINTER.load(acquire).is_null() { return 3 }
    if RELOCATED.load(acquire).addr() != core.ptr.from_ref(VALUE).addr() { return 4 }
    if unsafe { *RELOCATED.load(acquire) } != 42 { return 5 }
    if MUT_RELOCATED.load(acquire) != target { return 6 }
    if unsafe { *MUT_RELOCATED.load(acquire) } != 43 { return 7 }
    0
}
