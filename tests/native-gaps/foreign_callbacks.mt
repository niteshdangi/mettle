// expect: 42
import std.io

extern "C" {
    unsafe fn mettle_rt_thread_catch(context: ptr<mut u8>, body: extern "C" fn(ptr<mut u8>): Unit): i32;
}

extern "C" fn increment(value: i8): i8 { value + 1i8 }

extern "C" fn run(context: ptr<mut u8>): Unit {
    let callback: extern "C" fn(i8): i8 = increment
    unsafe { *context = callback(41i8) as u8 }
}

fn main(): i32 {
    var value = 0u8
    if unsafe { mettle_rt_thread_catch(core.ptr.from_mut(value), run) } != 0 { return 1 }
    io.print(f"{value}\n")
    0
}
