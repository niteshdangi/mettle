copy type Pair { first: i32; second: i32 }
static mut PAIR: Pair = Pair(20, 22)
fn main(): i32 {
    unsafe {
        if PAIR.first + PAIR.second == 42 { 0 } else { 1 }
    }
}
