// expect-error: type 4:38 expected i32, found bool
copy type Pair { first: i32; second: i32 }
static mut PAIR: Pair = Pair(20, 22)
fn main() { unsafe { PAIR = Pair(40, true) }; 0 }
