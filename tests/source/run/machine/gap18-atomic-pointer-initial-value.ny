const ADDRESS: usize = 40usize + 2usize
static POINTER: core.sync.atomic.AtomicPtr<i32> = core.sync.atomic.AtomicPtr<i32>.new(42usize as ptr<mut i32>)
static FROM_ADDRESS: core.sync.atomic.AtomicPtr<i32> =
    core.sync.atomic.AtomicPtr<i32>.new(core.ptr.without_provenance_mut<i32>(ADDRESS))
fn main(): i32 {
    let value = POINTER.load(core.sync.atomic.Ordering.Relaxed)
    let from_address = FROM_ADDRESS.load(core.sync.atomic.Ordering.Acquire)
    if value.addr() == 42usize && from_address.addr() == ADDRESS { 0 } else { 1 }
}
