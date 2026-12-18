// expect-error: ownership 4:5 consuming method requires an owned receiver
type Item { value: i32; take fn consume(): i32 { self.value } }
unsafe fn consume(pointer: ptr<mut Item>): i32 {
    pointer.consume()
}
fn main(): i32 { 0 }
