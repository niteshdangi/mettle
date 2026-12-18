copy type Pair { first: i32; second: i32 }
copy type Nested { pair: Pair; flag: bool }
copy type Empty {}
copy type Flag { tag: Empty; completed: Unit; enabled: bool }
static mut PAIR: Pair = Pair(20, 22)
static mut NESTED: Nested = Nested(Pair(second: 22, first: 20), true)
static mut FLAG: Flag = Flag(Empty(), (), true)
fn replace(): Unit { unsafe { PAIR = Pair(40, 2) } }
fn main(): i32 {
    unsafe {
        if PAIR.first + PAIR.second != 42 { return 1 }
        PAIR.first = 10
        if PAIR.first + PAIR.second != 32 { return 2 }
        replace()
        if PAIR.first + PAIR.second != 42 { return 3 }
        NESTED.pair.second = 32
        if NESTED.pair.first + NESTED.pair.second != 52 || !NESTED.flag { return 4 }
        if !FLAG.enabled || FLAG.completed != () { return 5 }
        FLAG.enabled = false
        if FLAG.enabled { return 6 }
        FLAG = Flag(Empty(), (), true)
        if !FLAG.enabled { return 7 }
    }
    0
}
