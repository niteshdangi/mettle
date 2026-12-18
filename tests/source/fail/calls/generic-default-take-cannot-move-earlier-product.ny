// expect-error: ownership 3:49 cannot move out of a viewed place
type Value { number: i32 }
fn earlier<T>(value: Value, take other: Value = value): i32 { other.number }
fn main() { earlier<i32>(Value(42), Value(42)) }
