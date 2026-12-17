fn radix(byte: u8): usize {
    match byte {
        b'x' | b'X' => 16usize,
        b'o' => 8usize,
        b'b' => 2usize,
        _ => 10usize,
    }
}

fn classify(number: i32): i32 {
    match number {
        -3 => 1,
        0x10 => 2,
        _ => 0,
    }
}

fn truth(value: bool): i32 {
    match value { false => 0, true => 1 }
}

copy enum Flag { Value(bool), Other(bool), Missing }

fn nested(flag: Flag): i32 {
    match flag {
        Flag.Value(true) => 1,
        Flag.Value(false) => 0,
        Flag.Other(_) | Flag.Missing => -1,
    }
}

fn tagged(flag: Flag?): bool {
    match flag {
        present(Flag.Value(true)) | present(Flag.Other(true)) => true,
        _ => false,
    }
}

fn main(): i32 {
    if radix(b'x') != 16usize || radix(b'X') != 16usize ||
        radix(b'o') != 8usize || radix(b'b') != 2usize || radix(b'u') != 10usize { return 1 }
    if classify(-3) != 1 || classify(16) != 2 || classify(0) != 0 { return 2 }
    if truth(false) != 0 || truth(true) != 1 { return 3 }
    if nested(Flag.Value(false)) != 0 || nested(Flag.Value(true)) != 1 || nested(Flag.Missing) != -1 { return 4 }
    if !tagged(present(Flag.Value(false))) && !tagged(present(Flag.Other(false))) &&
        tagged(present(Flag.Value(true))) && tagged(present(Flag.Other(true))) && !tagged(none) { 0 } else { 5 }
}
