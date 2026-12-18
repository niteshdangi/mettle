@layout(C)
copy type Pair { first: i32; second: i32 }

@layout(C)
copy type AtLimit { first: i64; second: i64 }

@layout(C)
copy type Wide { first: i64; second: i64; third: i64 }

extern "C" fn add(value: Pair): Pair { Pair(value.first + 1, value.second + 1) }

extern "C" fn boundary(value: AtLimit): AtLimit { AtLimit(value.first + 1, value.second + 2) }

extern "C" fn ordinary(value: Wide): Wide {
    Wide(value.first + 2, value.second + 3, value.third + 4)
}

unsafe extern "C-unwind" fn wide(value: Wide): Wide {
    Wide(value.first + 1, value.second + 2, value.third + 3)
}

unsafe extern "C-unwind" fn sum(value: Wide): i64 { value.first + value.second + value.third }

type Guard { value: i32; drop {} }

fn logical(value: Wide): i32 {
    let guard = Guard(value.first as i32)
    guard.value
}

fn main(): i32 {
    let value = add(Pair(19, 21))
    let boundary_value = boundary(AtLimit(19, 20))
    let boundary_callback: extern "C" fn(AtLimit): AtLimit = boundary
    let boundary_indirect = boundary_callback(AtLimit(1, 2))
    let ordinary_value = ordinary(Wide(10, 20, 30))
    let ordinary_callback: extern "C" fn(Wide): Wide = ordinary
    let ordinary_indirect = ordinary_callback(Wide(1, 2, 3))
    let callback: unsafe extern "C-unwind" fn(Wide): Wide = wide
    let value_wide = unsafe { callback(Wide(10, 20, 30)) }
    let sum_callback: unsafe extern "C-unwind" fn(Wide): i64 = sum
    if value.first == 20 && value.second == 22 &&
        boundary_value.first == 20 && boundary_value.second == 22 &&
        boundary_indirect.first == 2 && boundary_indirect.second == 4 &&
        value_wide.first == 11 && value_wide.second == 22 && value_wide.third == 33 &&
        ordinary_value.first == 12 && ordinary_value.second == 23 && ordinary_value.third == 34 &&
        ordinary_indirect.first == 3 && ordinary_indirect.second == 5 && ordinary_indirect.third == 7 &&
        unsafe { sum(Wide(10, 20, 30)) } == 60 && unsafe { sum_callback(Wide(1, 2, 3)) } == 6 &&
        logical(Wide(42, 0, 0)) == 42 { 0 } else { 1 }
}
