type Cursor<region r> {
    bytes: read [u8] from r
    offset: usize?
}

extend<region r> Cursor<region r> {
    fn current(): u8 {
        let offset = self.offset
        self.bytes[offset.or(0usize)]
    }
}

fn at(read bytes: [u8], offset: usize?): u8 {
    let cursor = Cursor(read bytes, offset)
    cursor.current()
}

fn main(): i32 {
    if at(b"ba", present(1usize)) == b'a' && at(b"ba", none) == b'b' { 0 } else { 1 }
}
