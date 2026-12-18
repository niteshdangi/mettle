// expect-error: ownership 5:9 cannot borrow immutable static storage as mutable
static VALUE: i32 = 42
static POINTER: core.sync.atomic.AtomicPtr<i32> =
    core.sync.atomic.AtomicPtr<i32>.new(core.ptr.from_mut(
        VALUE
    ))
fn main() { 0 }
