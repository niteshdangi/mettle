const fn scalar_patterns(value: i32): i32 {
    match value {
        -3..=-1 => 10,
        0..3 => 20,
        whole @ 3 => whole + 30,
        _ => 40
    }
}
const fn range_iterations(): i32 {
    var result = 0
    for n in -2i8..=2i8 { result += n as i32 }
    for n in 1u8..4u8 { result += n as i32 }
    for n in 4u8..4u8 { result += 100 }
    for n in 255u8..=255u8 { result += n as i32 }
    for n in 0u8..=0u8 { result += 1 }
    for n in b"abc" { result += n as i32 }
    for n in 0u8..3u8 { if n == 1u8 { continue }; result += 1 }
    for _ in 0u128..3 { result += 1 }
    for _ in '\u{d7ff}'..='\u{e000}' { result += 1 }
    for _ in '\u{d7ff}'..'\u{e000}' { result += 1 }
    result
}
const NEGATIVE: i32 = scalar_patterns(-3)
const HALF_OPEN: i32 = scalar_patterns(2)
const AT: i32 = scalar_patterns(3)
const OTHER: i32 = scalar_patterns(4)
const RANGE: i32 = range_iterations()
fn main(): i32 {
    if NEGATIVE == 10 && HALF_OPEN == 20 && AT == 33 && OTHER == 40 && RANGE == 564 { 0 } else { 1 }
}
