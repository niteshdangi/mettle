@cfg(feature = "target_only")
fn leaked(): i32 { 1 }
@cfg(not(feature = "target_only"))
fn leaked(): i32 { 0 }

@cfg(target_arch = "x86_64")
fn host_cfg(): i32 { 0 }
@cfg(not(target_arch = "x86_64"))
fn host_cfg(): i32 { 1 }

fn main(): i32 {
    if leaked() != 0 || host_cfg() != 0 { return 1 }
    std.io.print("nylon:text=fn answer(): i32 { 42 }\\n")
    0
}
