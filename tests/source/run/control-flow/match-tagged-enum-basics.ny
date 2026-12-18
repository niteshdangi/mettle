fn optional(value: i32?): i32 {
    match value { present(number) => number, none => 0 }
}

fn outcome(value: Outcome<i32, i32>): i32 {
    match value { success(number) => number, failure(code) => -code }
}

fn main(): i32 {
    if optional(present(42)) == 42 && optional(none) == 0 &&
        outcome(success(21)) == 21 && outcome(failure(21)) == -21 { 0 } else { 1 }
}
