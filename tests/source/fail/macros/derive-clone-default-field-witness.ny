// expect-error: type 13:28 unsatisfied interface obligation
// expect-error-count: 1
import core.clone.Clone
import core.default.Default

type Value { number: i32 }
extend Value { static fn default(): Value { Value(-1) } }
extend Value implements Clone {
    fn clone(): Value { Value(self.number + 1) }
}

@derive(Clone, Default)
type Holder<T> { first: T; second: Value }

fn main(): i32 { 0 }
