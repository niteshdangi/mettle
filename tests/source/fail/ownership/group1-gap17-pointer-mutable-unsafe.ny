// expect-error: unsafe 4:5 operation requires an unsafe block or unsafe function
type Item { value: i32; mut fn set_item(value: i32) { self.value = value } }
fn write_item(pointer: ptr<mut Item>) {
    pointer.set_item(1)
}
fn main(): i32 { 0 }
