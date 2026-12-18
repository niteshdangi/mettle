// expect-error-count: 2
// expect-error: type 4:5 non-exhaustive match
fn incomplete(value: (i32?)?): i32 {
    match value {
        none => 1,
        present(none) => 2
    }
}

// expect-error: type 12:5 non-exhaustive match
fn scalar_incomplete(value: (i32?)??): i32 {
    match value {
        none => 1,
        present(none) => 2,
        present(present(none)) => 3,
        present(present(present(1))) => 4,
        present(present(present(2))) => 5
    }
}

fn main(): i32 { incomplete(present(present(3))) }
