// expect-error: type 4:14 dereference requires a view
fn main() {
    let value = 1i32
    unsafe { *value }
}
