// expect-error: type 19:26 unsatisfied interface obligation
// expect-error-count: 1
import core.clone.Clone

interface Source { type Item; }
type Owner {}
type Value { number: i32 }
extend Value { fn clone(): Value { Value(self.number) } }
extend Owner implements Source { type Item = Value }

@derive(Clone)
enum Choice<I: Source> where I.(Source).Item: Clone {
    Empty,
    Named { field: I.(Source).Item },
    Positional(I.Item)
}

fn duplicate<T: Clone>(read value: T): T { value.clone() }
fn main(): i32 { let _ = duplicate(read Choice<Owner>.Empty); 0 }
