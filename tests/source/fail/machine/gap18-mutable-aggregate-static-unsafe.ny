// expect-error: unsafe 4:13 operation requires an unsafe block or unsafe function
copy type Pair { first: i32; second: i32 }
static mut PAIR: Pair = Pair(20, 22)
fn main() { PAIR.first = 40; 0 }
