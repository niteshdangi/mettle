fn main(): i32 {
    var owner: heap i32 = heap 4
    *owner.get_mut() = 9
    if *owner.get() == 9 { 0 } else { 1 }
}
