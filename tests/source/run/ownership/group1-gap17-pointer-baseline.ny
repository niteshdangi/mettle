type Item {
    value: i32
    fn peek_item(): i32 { self.value }
    mut fn set_item(value: i32) { self.value = value }
}

unsafe fn read_item(pointer: ptr<read Item>): i32 {
    if unsafe { read *pointer }.peek_item() != pointer.peek_item() { return -1 }
    pointer.peek_item()
}

unsafe fn write_item(pointer: ptr<mut Item>, value: i32) {
    pointer.set_item(value)
}

unsafe fn read_bytes(pointer: ptr<read [u8]>): usize {
    (read *pointer).len()
}

fn main(): i32 {
    let item = Item(7)
    if item.peek_item() != 7 { return 5 }
    let pointer = read item as ptr<read Item>
    let cast = unsafe { pointer.cast<u8>() }
    let bytes = [1u8, 2u8]
    let slice: read [u8] = read bytes
    let raw = slice as ptr<read [u8]>
    let recast = raw as ptr<mut [u8]>
    let raw_byte = raw as ptr<read u8>
    if unsafe { read_item(pointer) } != 7 || unsafe { read_bytes(raw) } != 2usize {
        return 1
    }
    if unsafe { (read *pointer).peek_item() } != 7 { return 3 }
    if unsafe { (read *recast).len() } != 2usize { return 2 }
    if unsafe { *raw_byte } != 1u8 { return 4 }
    if unsafe { *cast.cast<i32>() } != 7 { return 2 }
    var mutable = Item(3)
    unsafe { write_item(mut mutable as ptr<mut Item>, 9) }
    if mutable.value != 9 { return 6 }
    0
}
