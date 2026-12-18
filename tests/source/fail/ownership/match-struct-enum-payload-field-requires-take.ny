// expect-error-count: 1
// expect-error: ownership 8:24 cannot move out of a viewed place
enum Inner { Ready }
enum Value { Fields { inner: Inner } }
fn extract(value: Value): i32 {
    match value {
        Value.Fields { inner: bound } => {
            match take bound { Inner.Ready => 42 }
        }
    }
}
fn main(): i32 { 0 }
