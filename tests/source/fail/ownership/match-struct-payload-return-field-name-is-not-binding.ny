// expect-error-count: 1
// expect-error: ownership 8:30 pattern binding 'other' moves a non-copyable payload out of a viewed scrutinee
// expect-help: write `match take <expr>` to consume the payload
type Owned { value: i32 }
enum Value { Fields { item: Owned, other: i32 } }
fn extract(value: Value): Owned {
    match value {
        Value.Fields { item: other, other: _ } => other
    }
}
fn main(): i32 { 0 }
