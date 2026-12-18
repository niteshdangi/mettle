unsafe fn unsafe_value(): i32 { 42 }

unsafe fn unsafe_default(value: i32 = unsafe_value()): i32 { value }

unsafe fn generic_default<T>(value: i32 = unsafe_value()): i32 { value }

fn explicit_default(value: i32 = unsafe { unsafe_value() }): i32 { value }

@track_caller
fn tracked(value: i32 = 42): i32 { value }

@track_caller
fn generic_tracked<T>(value: i32 = 42): i32 { value }

fn calls_tracked(value: i32 = tracked()): i32 { value }

copy type CallerLocation<region r> {
    file: read [u8] from r
    line: u64
    column: u64
}

fn default_location(value: CallerLocation<region static> =
    core.intrinsics.caller_location<CallerLocation<region static>>()): u64 { value.line }

fn main(): i32 {
    if unsafe { unsafe_default() } == 42 && unsafe { generic_default<i32>() } == 42 &&
        explicit_default() == 42 && tracked() == 42 && generic_tracked<i32>() == 42 &&
        calls_tracked() == 42 && default_location() == 24u64 { 0 } else { 1 }
}
