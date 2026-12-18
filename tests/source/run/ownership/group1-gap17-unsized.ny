unsafe fn raw_len(pointer: ptr<read [i32]>): usize {
    (read *pointer).len()
}

fn main(): i32 {
    let values = [1, 2]
    let view: read [i32] = read values
    let pointer = view as ptr<read [i32]>
    if unsafe { raw_len(pointer) } != 2usize { return 1 }
    0
}
