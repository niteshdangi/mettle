module contracts { pub interface Replace { mut fn replace(value: u8): Unit; } }

extend [u8] implements contracts.Replace {
    mut fn replace(value: u8): Unit { self[0usize] = value }
}

fn replace(mut target: contracts.Replace, value: u8) { target.replace(value) }
fn forward(mut target: [u8], value: u8) { replace(mut target, value) }

fn main(): i32 {
    var values = [1u8, 2u8]
    forward(mut values, 7u8)
    if values[0usize] == 7u8 { 0 } else { 1 }
}
