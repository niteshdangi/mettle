// expect-error: type 8:15 unsatisfied interface obligation
// expect-error-count: 1
import core.clone.Clone

type Value { number: i32 }
extend Value { fn clone(): Value { Value(self.number) } }
@derive(Clone)
type Holder { field: Value }

fn main(): i32 { 0 }
