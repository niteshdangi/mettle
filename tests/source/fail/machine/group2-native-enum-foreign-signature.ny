// expect-error: feature 3:23 foreign parameter has no specified C-compatible representation
copy enum Native { Empty; Number(i32) }
extern "C" fn consume(value: Native): Unit { }
fn main() { 0 }
