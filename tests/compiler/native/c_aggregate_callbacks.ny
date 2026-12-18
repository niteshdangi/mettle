// expect: 42
import std.io

@layout(C)
copy type Wide { first: i64; second: i64; third: i64 }

unsafe extern "C-unwind" fn transform(value: Wide): Wide {
    Wide(value.first + 1, value.second + 2, value.third + 3)
}

fn main(): i32 {
    let direct = unsafe { transform(Wide(10, 20, 30)) }
    let callback: unsafe extern "C-unwind" fn(Wide): Wide = transform
    let indirect = unsafe { callback(Wide(1, 2, 3)) }
    if direct.first != 11 || direct.second != 22 || direct.third != 33 ||
        indirect.first != 2 || indirect.second != 4 || indirect.third != 6 { return 1 }
    io.print("42\n")
    0
}
