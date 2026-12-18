// expect-error-count: 1
// expect-error: ownership 9:30 pattern binding 'other' moves a non-copyable payload out of a viewed scrutinee
// expect-help: write `match take <expr>` to consume the payload
type Owned { value: i32 }
enum Value { Fields { item: Owned, other: i32 } }
fn consume(take value: Owned): i32 { value.value }
fn extract(value: Value): i32 {
    match value {
        Value.Fields { item: other, other: _ } => consume(other)
    }
}
fn main(): i32 { 0 }
