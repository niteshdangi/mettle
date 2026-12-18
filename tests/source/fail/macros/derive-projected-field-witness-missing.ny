// expect-error: type 19:26 unsatisfied interface obligation
// expect-error-count: 1
import core.clone.Clone
import core.default.Default

interface Source { type Item; }
type Value { number: i32 }
extend Value implements Clone {
    fn clone(): Value { Value(self.number) }
}
type Missing {}
extend Missing implements Source { type Item = Value }

@derive(Clone, Default)
type Holder<I: Source> where I.(Source).Item: Clone + Default {
    field: I.(Source).Item
}
fn default<T: Default>(): T { T.(Default).default() }
fn main(): i32 { let _ = default<Holder<Missing>>(); 0 }
