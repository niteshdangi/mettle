// expect-error: unsafe 4:5 operation requires an unsafe block or unsafe function
type Item { value: i32; fn peek_item(): i32 { self.value } }
fn read_item(pointer: ptr<read Item>): i32 {
    pointer.peek_item()
}
fn main(): i32 { 0 }
