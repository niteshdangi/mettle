const fn iterate(): i32 {
    var total = 0
    for n in (1u8..4u8) { total += n as i32 }
    for n in ((4u8..=4u8)) { total += n as i32 }
    total
}
const VALUE: i32 = iterate()
fn main(): i32 { if VALUE == 10 { 0 } else { 1 } }
