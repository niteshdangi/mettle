type Owned { value: i32; drop {} }

fn deep(take input: (Owned?)??): i32 {
    match take input {
        none => 1,
        present(none) => 2,
        present(present(none)) => 3,
        present(present(present(value))) => value.value
    }
}

fn fallback(take input: (Owned?)??): i32 {
    match take input {
        present(present(present(value))) => value.value,
        _ => 9
    }
}

fn alternatives(take input: (Owned?)??): i32 {
    match take input {
        present(present(none | present(_))) => 4,
        none | present(none) => 5
    }
}

fn guarded(take input: (Owned?)??): i32 {
    match take input {
        present(present(none)) if false => 6,
        present(present(_)) => 7,
        present(none) => 8,
        none => 9
    }
}

fn boolean(value: bool?): i32 {
    match value {
        none | present(false) => 1,
        present(true) => 2
    }
}

fn main(): i32 {
    if deep(none) != 1 || deep(present(none)) != 2 || deep(present(present(none))) != 3 ||
        deep(present(present(present(Owned(42))))) != 42 { return 1 }
    if fallback(present(present(none))) != 9 || fallback(present(present(present(Owned(7))))) != 7 { return 2 }
    if alternatives(present(present(none))) != 4 || alternatives(present(present(present(Owned(8))))) != 4 ||
        alternatives(present(none)) != 5 || alternatives(none) != 5 { return 3 }
    if guarded(present(present(none))) != 7 || guarded(present(present(present(Owned(10))))) != 7 ||
        guarded(present(none)) != 8 || guarded(none) != 9 { return 4 }
    if boolean(none) != 1 || boolean(present(false)) != 1 || boolean(present(true)) != 2 { return 5 }
    0
}
