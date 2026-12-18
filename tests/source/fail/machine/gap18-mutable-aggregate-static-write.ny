// expect-error: type 4:22 expected i32, found bool
copy type Pair { first: i32; second: i32 }
static mut PAIR: Pair = Pair(20, 22)
fn main() { unsafe { PAIR.first = true }; 0 }
