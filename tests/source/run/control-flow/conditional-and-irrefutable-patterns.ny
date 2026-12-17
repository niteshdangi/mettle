
fn inspect_presence(value: i32?) { let present(answer) = value else { return 0 }; answer }

copy enum Choice { First(i32), Second(i32), Empty }

fn inspect_choice(enabled: bool, value: Choice): i32 {
    if enabled, let Choice.First(number) | Choice.Second(number) = value { number } else { 0 }
}

fn main() {
    let pair = (20, 22)
    let (a, b) = pair
    let result = if let present(value) = present(a + b) { value } else { 0 }
    if result == 42 && inspect_presence(present(42)) == 42 && inspect_presence(none) == 0 &&
        inspect_choice(true, Choice.First(21)) == 21 && inspect_choice(true, Choice.Second(42)) == 42 &&
        inspect_choice(true, Choice.Empty) == 0 && inspect_choice(false, Choice.Second(42)) == 0 { 0 } else { 1 }
}
