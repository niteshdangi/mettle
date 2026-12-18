// expect-error: type 15:26 unsatisfied interface obligation
// expect-error-count: 1
import core.clone.Clone

interface Source { type Item; }
type Owner {}
type Value { number: i32 }
extend Value { fn clone(): Value { Value(self.number) } }
extend Owner implements Source { type Item = Value }

@derive(Clone)
type Holder<I: Source> where I.(Source).Item: Clone { field: I.Item? }

fn duplicate<T: Clone>(read value: T): T { value.clone() }
fn main(): i32 { let _ = duplicate(read Holder<Owner>(none)); 0 }
