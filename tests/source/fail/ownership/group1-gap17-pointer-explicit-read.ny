// expect-error: ownership 4:5 mutable place required for mutable borrow or receiver
type Item { value: i32; mut fn set_item(value: i32) { self.value = value } }
unsafe fn write_item(pointer: ptr<mut Item>) {
    (read pointer).set_item(1)
}
fn main(): i32 { 0 }
