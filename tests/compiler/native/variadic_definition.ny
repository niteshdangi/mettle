// expect: 42
import std.io

unsafe extern "C" fn first(count: i32, args: ...): i32 {
    if count == 0 { return 0 }
    args.arg<i32>()
}

unsafe extern "C" fn pair(count: i32, args: ...): i32 {
    if count == 0 { return 0 }
    let first = args.arg<i32>()
    var copied = args.copy()
    let second = copied.arg<i32>()
    first + second
}

unsafe extern "C" fn finished(count: i32, args: ...): i32 {
    if count == 0 { return 0 }
    let value = args.arg<i32>()
    args.end()
    value
}

fn main(): i32 {
    let value = unsafe { first(1, 21) + pair(2, 10, 11) }
    if unsafe { finished(1, 8) } != 8 { return 1 }
    io.print(f"{value}\n")
    0
}
