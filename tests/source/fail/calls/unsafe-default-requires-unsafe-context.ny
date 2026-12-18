// expect-error: unsafe 3:21 operation requires an unsafe block or unsafe function
unsafe fn unsafe_value(): i32 { 42 }
fn bad(value: i32 = unsafe_value()): i32 { value }
