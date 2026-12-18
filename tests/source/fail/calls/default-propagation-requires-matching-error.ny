// expect-error: effects 4:21 propagated error must match the declared throws type
enum Error { Missing }
fn get(): i32 throws Error { 42 }
fn bad(value: i32 = try get()): i32 { value }
