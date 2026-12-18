// expect-error: ownership 5:5 mut view requires a mutable place
unsafe extern "C" fn callback(count: i32, args: ...): i32 {
    if count == 0 { return 0 }
    let copied = args.copy()
    copied.arg<i32>()
}

fn main(): i32 { 0 }
