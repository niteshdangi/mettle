copy type Parts {
    data: ptr<mut u8>
    count: usize
}

fn modify(mut bytes: [u8]): usize {
    let raw = core.ptr.from_mut(bytes)
    let parts = unsafe { core.mem.transmute<Parts>(raw) }
    unsafe { *parts.data = 42u8 }
    parts.count
}

fn main(): i32 {
    var bytes = [0u8; 2]
    if modify(mut bytes[..]) == 2usize && bytes[0usize] == 42u8 { 0 } else { 1 }
}
