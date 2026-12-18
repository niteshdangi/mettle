// expect-error: ownership 4:13 cannot write to immutable static storage
copy type Pair { first: i32; second: i32 }
static PAIR: Pair = Pair(20, 22)
fn main() { PAIR.first = 40; 0 }
