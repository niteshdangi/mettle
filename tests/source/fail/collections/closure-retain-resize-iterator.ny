// expect-error: ownership 5:5 mutable place

fn main(): i32 {
    let values = alloc.vec.new<i32>()
    values.retain(fn(read value: i32): bool { true })
    0
}
