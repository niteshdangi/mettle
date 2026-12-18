// expect-error: type 3:67 function item does not match the callable contract
extern "C" fn ordinary(value: i32): i32 { value }
fn main() { let callback: unsafe extern "C-unwind" fn(i32): i32 = ordinary; 0 }
