// expect-error: feature 3:87 atomic static pointer relocation requires a named scalar static
static VALUE: i32 = 42
static POINTER: core.sync.atomic.AtomicPtr<i32> = core.sync.atomic.AtomicPtr<i32>.new(core.ptr.from_ref(42))
fn main() { 0 }
