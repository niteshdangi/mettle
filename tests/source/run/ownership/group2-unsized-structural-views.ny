type Tail<T: unsized> { header: i32; values: T }

unsafe fn raw_tail(pointer: ptr<read Tail<[i32]>>): i32 {
    let value = read *pointer
    value.header + value.values[1]
}

unsafe fn set(pointer: ptr<mut [i32]>, index: usize, value: i32) {
    (mut *pointer)[index] = value
}

unsafe fn raw_set_tail(pointer: ptr<mut Tail<[i32]>>, value: i32) {
    (mut *pointer).values[1] = value
}

fn main(): i32 {
    var values = [20, 21]
    let mutable: mut [i32] = mut values
    unsafe { set(mutable as ptr<mut [i32]>, 1usize, 22) }
    var fixed = Tail(20, [0, 21])
    {
        let structural: mut Tail<[i32]> = mut fixed
        unsafe { raw_set_tail(structural as ptr<mut Tail<[i32]>>, 22) }
    }
    let structural: read Tail<[i32]> = read fixed
    if unsafe { raw_tail(structural as ptr<read Tail<[i32]>>) } != 42 { return 1 }
    if values[0] != 20 || values[1] != 22 { return 2 }
    0
}
