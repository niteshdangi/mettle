unsafe fn raw_len(pointer: ptr<read [i32]>): usize {
    (read *pointer).len()
}

unsafe fn raw_index(pointer: ptr<read [i32]>, index: usize): i32 {
    (read *pointer)[index]
}

unsafe fn raw_set(pointer: ptr<mut [i32]>, index: usize, value: i32) {
    (mut *pointer)[index] = value
}

fn main(): i32 {
    var values = [1, 2]
    let view: read [i32] = read values
    let pointer = view as ptr<read [i32]>
    if unsafe { raw_len(pointer) } != 2usize { return 1 }
    if unsafe { raw_index(pointer, 1usize) } != 2 { return 2 }
    let mutable: mut [i32] = mut values
    unsafe { raw_set(mutable as ptr<mut [i32]>, 1usize, 5) }
    if values[1] != 5 { return 3 }
    0
}
