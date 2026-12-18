// expect-error: type 12:5 unsatisfied interface obligation
// expect-error-count: 1
import core.clone.Clone
import core.default.Default

interface Source { type Item; }
type Owner {}
extend Owner implements Source { type Item = i32 }

@derive(Clone, Default)
type Holder<I: Source> where I.(Source).Item: Clone {
    field: I.(Source).Item
}

fn main(): i32 { 0 }
