fn assignments(): bool {
    var local = 12i32
    local += 4
    local -= 3
    local *= 2
    local /= 2
    local %= 7
    local <<= 2u32
    local >>= 1u32
    local |= 2
    local &= 7
    local ^= 1
    local = 42
    local == 42
}

fn indexed(mut values: [i32], index: usize): bool {
    values[index + 1usize] += 3
    values[index] = 4
    values[index] <<= 1u32
    values[index] == 8 && values[index + 1usize] == 5
}

fn dereference(mut value: i32): bool {
    let pointer = mut value as ptr<mut i32>
    unsafe { *pointer += 2; *pointer == 7 }
}

fn touch(mut calls: i32): bool { calls += 1; true }

fn short_circuit(): bool {
    var calls = 0
    let first = false && touch(mut calls)
    let second = true || touch(mut calls)
    let third = true && touch(mut calls)
    let fourth = false || touch(mut calls)
    !first && second && third && fourth && calls == 2
}

fn ranges(): bool {
    var exclusive = 0
    for _ in 1..3 { exclusive += 1 }
    var inclusive = 0
    for _ in 1..=3 { inclusive += 1 }
    exclusive == 2 && inclusive == 3
}

fn main(): i32 {
    var values = [1i32, 2i32]
    var value = 5i32
    if assignments() && indexed(mut values[..], 0usize) && dereference(mut value) && value == 7 &&
        short_circuit() && ranges() { 0 } else { 1 }
}
