@cfg(feature = "ready")
fn configured(): i32 { 0 }
@cfg(not(feature = "ready"))
fn configured(): i32 { 1 }

make!()

fn main(): i32 { configured() + helper.host_value() + helper.target_value() + host_context.value() + answer() - 44 }
