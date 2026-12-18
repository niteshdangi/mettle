type Owned { value: i32; drop {} }

fn scalar(value: i32?): i32 {
    match value {
        present(n) if n > 10 => n,
        present(n) => n + 1,
        none => 0
    }
}

fn owned(take value: Owned?): i32 {
    match take value {
        present(item) if item.value > 10 => item.value,
        present(item) => item.value + 1,
        none => 0
    }
}

fn main(): i32 {
    if scalar(present(11)) != 11 || scalar(present(3)) != 4 || scalar(none) != 0 { return 1 }
    if owned(present(Owned(11))) != 11 || owned(present(Owned(3))) != 4 || owned(none) != 0 { return 2 }
    0
}
