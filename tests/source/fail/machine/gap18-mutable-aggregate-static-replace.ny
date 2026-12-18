// expect-error: feature 4:22 mutable aggregate static writes are not implemented
copy type Pair { first: i32; second: i32 }
static mut PAIR: Pair = Pair(20, 22)
fn main() { unsafe { PAIR = Pair(40, 2) }; 0 }
