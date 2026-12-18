// expect-error: feature 3:87 atomic static pointer relocation is not implemented
static VALUE: i32 = 42
static POINTER: core.sync.atomic.AtomicPtr<i32> = core.sync.atomic.AtomicPtr<i32>.new(core.ptr.from_ref(VALUE))
fn main() { 0 }
