@layout(C)
copy type Pair { first: i32; second: i32 }

@layout(C)
copy type Wide { first: i64; second: i64; third: i64 }

extern "C" fn add(value: Pair): Pair { Pair(value.first + 1, value.second + 1) }

unsafe extern "C-unwind" fn wide(value: Wide): Wide {
    Wide(value.first + 1, value.second + 2, value.third + 3)
}

fn main(): i32 {
    let value = add(Pair(19, 21))
    let callback: unsafe extern "C-unwind" fn(Wide): Wide = wide
    let value_wide = unsafe { callback(Wide(10, 20, 30)) }
    if value.first == 20 && value.second == 22 &&
        value_wide.first == 11 && value_wide.second == 22 && value_wide.third == 33 { 0 } else { 1 }
}
