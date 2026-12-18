// expect-error: ownership 3:46 cannot move out of a viewed place
type Value { number: i32 }
fn earlier(value: Value, take other: Value = value): i32 { other.number }
fn main() { earlier(Value(42), Value(42)) }
