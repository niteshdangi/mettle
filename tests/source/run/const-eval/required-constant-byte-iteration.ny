const fn iterate(): i32 {
    var total = 0
    for n in b"abc" { total += n as i32 }
    for n in b"" { total += n as i32 }
    total
}
const VALUE: i32 = iterate()
fn main(): i32 { if VALUE == 294 { 0 } else { 1 } }
