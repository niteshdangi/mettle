// expect: 7 detail=[] 8 detail=[d] 9 detail=[] defaults=-3 true true
import std.io

fn report<T: core.fmt.Display>(read value: T, read detail: Text = ""): i32 {
    io.print(f"{value} detail=[{detail}] ")
    0
}

fn forward<T: core.fmt.Display>(read value: T): i32 {
    report<T>(value)
}

fn print_defaults(number: i32, flag: bool, missing: i32?): i32 {
    io.print(f"defaults={number} {flag} {missing.is_none()}")
    0
}

fn defaults<T>(read value: T, number: i32 = -3, flag: bool = true, missing: i32? = none): i32 {
    print_defaults(number, flag, missing)
}

fn main(): i32 {
    let _ = report(7u32)
    let _ = report(8u32, "d")
    let _ = forward(9u64)
    let _ = defaults(10u32)
    io.print("\n")
    0
}
