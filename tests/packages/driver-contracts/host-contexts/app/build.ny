@cfg(target_arch = "x86_64")
fn host_cfg(): i32 { 0 }
@cfg(not(target_arch = "x86_64"))
fn host_cfg(): i32 { 1 }

fn main(): i32 {
    if host_cfg() != 0 || helper.host_value() != 99 || host_context.value() != 99 { return 1 }
    std.io.print("nylon:feature=ready\n")
    0
}
